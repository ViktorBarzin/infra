#!/usr/bin/env python3
"""Repair double-counted sleep stages in Home Assistant's recorder database.

Runs on ha-london inside the Home Assistant container, hourly, as the command of
the `command_line` sensor `sensor.sleep_stage_cleanup` (see
docs/architecture/london-site.md, "Sleep stage cleanup"). The recorder database
is Postgres in Sofia since 2026-11-28 (`--db-secret recorder_db_url` reads its
URL from secrets.yaml); a SQLite file path works too.

Why: the iOS companion app (2026.10.3) builds each sleep stage sensor by merging
that stage's samples across every source. When the Apple Watch and Sleep Cycle
both stage a night, a minute one calls core and the other deep counts in both,
so core + deep + REM exceeds Sleep Duration (662 vs 488 min on 2026-11-12).
Sleep Duration merges every asleep stage together and stays right.

What it does, per phone update in the lookback window:
- clean: core + deep + REM is at most Sleep Duration + 2 min (each sensor is rounded).
  Stages below the total are clean too: a later sync can add asleep time that has
  no stage (2026-12-15 and 12-18: +92 and +99 min, stages unchanged).
- inflated, and the same values as the update before: the same answer as before.
- inflated: the stages of the last clean update of the same night, meaning at
  most 12 h earlier with Sleep Duration grown by 0 to 90 min; otherwise the
  stages are set to `unknown`, because HA never held the right values.
It rewrites the stage sensors' state rows and recomputes their hourly and
5-minute statistics from the corrected states.

Safety:
- The schema is checked first; a missing column stops the run (`schema_changed`).
- Before writing, it recomputes every statistics row it does not touch and
  compares it with HA's. Any difference stops the run (`self_check_failed`),
  since the model of HA's statistics compiler no longer holds.
- Each run that writes saves the original rows to an undo file first.
- It always prints one JSON line and exits 0, so the sensor shows the status.

Standard library only, plus psycopg2 for Postgres: the HA container has Python
and the driver the recorder itself uses, nothing else we control.
"""
import argparse
import contextlib
import datetime as dt
import io
import json
import os
import re
import sqlite3
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path

TOTAL = "sleep_duration"
STAGES = ("core_sleep", "deep_sleep", "rem_sleep", "awake")
ASLEEP = ("core_sleep", "deep_sleep", "rem_sleep")
TOLERANCE_MIN = 2.0
SAME_NIGHT_S = 12 * 3600
SAME_NIGHT_GROWTH_MIN = 90.0
UPDATE_GAP_S = 10.0
BLANK = "unknown"
STAT_TABLES = (("statistics", 3600), ("statistics_short_term", 300))
UNDO_KEEP_DAYS = 30

REQUIRED_COLUMNS = {
    "states": {"state_id", "state", "last_updated_ts", "last_changed_ts", "metadata_id"},
    "states_meta": {"metadata_id", "entity_id"},
    "statistics_meta": {"id", "statistic_id"},
    "statistics": {"id", "metadata_id", "start_ts", "mean", "min", "max"},
    "statistics_short_term": {"id", "metadata_id", "start_ts", "mean", "min", "max"},
}


def is_postgres(target):
    return target.startswith(("postgresql://", "postgres://", "postgresql+psycopg2://"))


class Db:
    """One connection to the recorder database, a SQLite file or a Postgres URL.

    Queries are written with ? marks; on Postgres they become psycopg2's %s.
    """

    def __init__(self, target):
        self.postgres = is_postgres(target)
        if self.postgres:
            import psycopg2  # in the HA container: the recorder uses it for Postgres

            self.conn = psycopg2.connect(target.replace("postgresql+psycopg2://", "postgresql://", 1))
        else:
            # mode=rw: a missing file is an error, never a new empty database.
            self.conn = sqlite3.connect(f"file:{target}?mode=rw", uri=True, timeout=30)

    def execute(self, sql, params=()):
        if not self.postgres:
            return self.conn.execute(sql, params)
        cur = self.conn.cursor()
        cur.execute(sql.replace("?", "%s"), params)
        return cur

    def executescript(self, script):
        if self.postgres:
            self.conn.cursor().execute(script)
        else:
            self.conn.executescript(script)

    def columns(self, table):
        if self.postgres:
            sql = """SELECT column_name FROM information_schema.columns
                WHERE table_schema = current_schema() AND table_name = ? ORDER BY ordinal_position"""
            return [r[0] for r in self.execute(sql, (table,))]
        return [r[1] for r in self.execute(f"PRAGMA table_info({table})")]

    def begin(self):
        """Start the write transaction. psycopg2 is already in one since the first query."""
        if not self.postgres:
            self.execute("BEGIN IMMEDIATE")

    def commit(self):
        self.conn.commit()

    def rollback(self):
        self.conn.rollback()

    def close(self):
        self.conn.close()


def read_secret(path, name):
    """The value of `name: value` in HA's secrets.yaml, None when absent."""
    pattern = re.compile(rf"^{re.escape(name)}:\s*(.+?)\s*$")
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        m = pattern.match(line)
        if m:
            return m.group(1).strip("'\"")
    return None


def as_number(state):
    try:
        return float(state)
    except (TypeError, ValueError):
        return None


def time_weighted(points, start, length):
    """Mean, min and max of a step function over [start, start+length), numeric time only.

    `points` is [(ts, value or None)] sorted by ts; each value lasts until the next point.
    Returns None when no numeric value covers any of the period.
    """
    end = start + length
    carry = None
    inside = []
    for ts, value in points:
        if ts <= start:
            carry = value
        elif ts < end:
            inside.append((ts, value))
    steps = [(start, carry)] + inside
    covered = weighted = 0.0
    values = []
    for i, (ts, value) in enumerate(steps):
        nxt = steps[i + 1][0] if i + 1 < len(steps) else end
        if value is None or nxt <= ts:
            continue
        covered += nxt - ts
        weighted += value * (nxt - ts)
        values.append(value)
    if not covered:
        return None
    return weighted / covered, min(values), max(values)


def carried(points):
    """HA's compiler drops non-numeric states, so the last number carries across them."""
    out, last = [], None
    for ts, value in points:
        if value is not None:
            last = value
        out.append((ts, last))
    return out


def compiled(points, start, length):
    """The row HA's statistics compiler writes for [start, start+length).

    HA reads the state in effect at the start and the states inside the period, and drops
    the non-numeric ones. A number carries across an `unknown` inside the period, but an
    `unknown` in effect at the start hides any older number: the period starts at its
    first number. Seen on ha-london on 2026-12-16 and 2026-12-18, the mornings after a
    blanked night.
    """
    end = start + length
    window = [p for p in points if p[0] <= start][-1:] + [p for p in points if start < p[0] < end]
    return time_weighted(carried(window), start, length)


@dataclass
class Row:
    state_id: int
    state: str
    ts: float
    changed_ts: float | None


@dataclass
class Plan:
    states: dict = field(default_factory=dict)       # state_id -> (state, last_changed_ts)
    stat_updates: list = field(default_factory=list)  # (table, id, mean, min, max)
    stat_deletes: list = field(default_factory=list)  # (table, id)
    checked: int = 0
    mismatches: list = field(default_factory=list)


def check_schema(conn):
    for table, wanted in REQUIRED_COLUMNS.items():
        have = set(conn.columns(table))
        missing = wanted - have
        if missing:
            return f"{table} lacks {sorted(missing)}"
    return None


def load_rows(conn, entity_id, since):
    """State rows from `since`, plus the one in effect at `since`."""
    sql_before = """SELECT s.state_id, s.state, s.last_updated_ts, s.last_changed_ts
        FROM states s JOIN states_meta m USING (metadata_id)
        WHERE m.entity_id = ? AND s.last_updated_ts < ? ORDER BY s.last_updated_ts DESC LIMIT 1"""
    sql_after = """SELECT s.state_id, s.state, s.last_updated_ts, s.last_changed_ts
        FROM states s JOIN states_meta m USING (metadata_id)
        WHERE m.entity_id = ? AND s.last_updated_ts >= ? ORDER BY s.last_updated_ts"""
    rows = list(conn.execute(sql_before, (entity_id, since))) + list(conn.execute(sql_after, (entity_id, since)))
    return [Row(*r) for r in rows]


def updates(rows_by_entity):
    """Group state rows into phone updates: rows less than UPDATE_GAP_S apart."""
    stamps = sorted({r.ts for rows in rows_by_entity.values() for r in rows})
    groups = []
    for ts in stamps:
        if groups and ts - groups[-1][-1] < UPDATE_GAP_S:
            groups[-1].append(ts)
        else:
            groups.append([ts])
    return [(g[0], g[-1]) for g in groups]


def in_effect(rows, ts):
    current = None
    for r in rows:
        if r.ts <= ts:
            current = r
        else:
            break
    return current


def decide(rows_by_entity):
    """New state per stage row: {state_id: new_state}."""
    out = {}
    baseline = None          # (ts, total, {stage: value})
    previous = None          # (raw stage tuple, decision)
    for first, last in updates(rows_by_entity):
        snap = {}
        for name, rows in rows_by_entity.items():
            row = in_effect(rows, last)
            snap[name] = as_number(row.state) if row else None
        total = snap[TOTAL]
        if total is None or any(snap[s] is None for s in ASLEEP):
            previous = None
            continue
        raw = tuple(snap[s] for s in STAGES)
        if sum(snap[s] for s in ASLEEP) - total <= TOLERANCE_MIN:
            baseline = (last, total, dict(zip(STAGES, raw)))
            previous = (raw, None)
            continue
        if previous and previous[0] == raw and previous[1] is not None:
            decision = previous[1]
        elif (
            baseline
            and last - baseline[0] <= SAME_NIGHT_S
            and 0 <= total - baseline[1] <= SAME_NIGHT_GROWTH_MIN
        ):
            decision = baseline[2]
        else:
            decision = {s: None for s in STAGES}
        previous = (raw, decision)
        for name in STAGES:
            for r in rows_by_entity[name]:
                if first <= r.ts <= last:
                    value = decision[name]
                    out[r.state_id] = BLANK if value is None else format_number(value)
    return out


def format_number(value):
    return str(int(value)) if float(value).is_integer() else repr(float(value))


def plan_entity(conn, entity_id, rows, new_states, since, now, plan):
    """Fill `plan` with the state and statistics changes for one stage entity."""
    old_points = [(r.ts, as_number(r.state)) for r in rows]
    new_rows = [(r, new_states.get(r.state_id, r.state) if r.ts >= since else r.state) for r in rows]
    new_points = [(r.ts, as_number(s)) for r, s in new_rows]

    # last_changed is rewritten only where a value changed, or right after one: null when the
    # value differs from the row before, else the time the row before last changed.
    prev_state = prev_changed = None
    prev_rewritten = False
    changed_spans = []
    for i, (r, state) in enumerate(new_rows):
        rewritten = state != r.state
        changed = r.changed_ts
        if rewritten or prev_rewritten:
            changed = prev_changed if state == prev_state else None
            if changed != r.changed_ts or rewritten:
                plan.states[r.state_id] = (state, changed)
        if rewritten:
            nxt = rows[i + 1].ts if i + 1 < len(rows) else now
            changed_spans.append((r.ts, nxt))
        prev_state, prev_rewritten = state, rewritten
        prev_changed = changed if changed is not None else r.ts

    meta = conn.execute("SELECT id FROM statistics_meta WHERE statistic_id = ?", (entity_id,)).fetchone()
    if not meta:
        return
    blank_stamps = [ts for ts, v in old_points if v is None]
    for table, length in STAT_TABLES:
        for sid, start, mean, lo, hi in conn.execute(
            f"SELECT id, start_ts, mean, min, max FROM {table} WHERE metadata_id = ? AND start_ts >= ?",
            (meta[0], since),
        ):
            end = start + length
            touched = any(a < end and b > start for a, b in changed_spans)
            if not touched:
                near_blank = any(start - length <= ts < end + length for ts in blank_stamps)
                if near_blank:
                    continue
                expect = compiled(old_points, start, length)
                plan.checked += 1
                if expect is None or any(not close(a, b) for a, b in zip(expect, (mean, lo, hi))):
                    plan.mismatches.append({"table": table, "entity": entity_id, "start": start,
                                            "have": [mean, lo, hi], "model": expect})
                continue
            new = time_weighted(new_points, start, length)
            if new is None:
                plan.stat_deletes.append((table, sid))
            elif any(not close(a, b) for a, b in zip(new, (mean, lo, hi))):
                plan.stat_updates.append((table, sid, *new))


def close(a, b):
    return b is not None and abs(a - b) <= 1e-6 * max(1.0, abs(a))


def write_undo(conn, plan, undo_dir, now):
    """Save every row the plan changes as upserts (INSERT ... ON CONFLICT), which
    both SQLite and Postgres replay."""
    path = Path(undo_dir)
    path.mkdir(parents=True, exist_ok=True)
    for old in path.glob("undo-*.sql"):
        if now - old.stat().st_mtime > UNDO_KEEP_DAYS * 86400:
            old.unlink()
    lines = []

    def dump(table, key, ids):
        if not ids:
            return
        cols = conn.columns(table)
        marks = ",".join("?" * len(ids))
        sets = ", ".join(f"{c} = excluded.{c}" for c in cols if c != key)
        for row in conn.execute(f"SELECT {','.join(cols)} FROM {table} WHERE {key} IN ({marks})", list(ids)):
            values = ",".join(sql_literal(v, conn.postgres) for v in row)
            lines.append(f"INSERT INTO {table} ({','.join(cols)}) VALUES ({values}) "
                         f"ON CONFLICT ({key}) DO UPDATE SET {sets};")

    dump("states", "state_id", list(plan.states))
    for table, _ in STAT_TABLES:
        ids = [u[1] for u in plan.stat_updates if u[0] == table] + [d[1] for d in plan.stat_deletes if d[0] == table]
        dump(table, "id", ids)
    stamp = dt.datetime.fromtimestamp(now, dt.UTC).strftime("%Y%m%dT%H%M%SZ")
    target = path / f"undo-{stamp}.sql"
    target.write_text("BEGIN;\n" + "\n".join(lines) + "\nCOMMIT;\n")
    return str(target)


def sql_literal(value, postgres):
    if value is None:
        return "NULL"
    if isinstance(value, (bytes, bytearray, memoryview)):
        hexed = bytes(value).hex()
        return f"'\\x{hexed}'::bytea" if postgres else f"X'{hexed}'"
    if isinstance(value, (int, float)):
        return repr(value)
    return "'" + str(value).replace("'", "''") + "'"


def run(db_path, prefix, now=None, undo_dir="/config/sleep_stage_cleanup", lookback_hours=72, dry_run=False):
    now = time.time() if now is None else now
    since = now - lookback_hours * 3600
    try:
        conn = Db(db_path)
    except sqlite3.OperationalError as exc:
        return {"status": "schema_changed", "detail": f"cannot open {db_path}: {exc}"}
    try:
        problem = check_schema(conn)
        if problem:
            return {"status": "schema_changed", "detail": problem}
        rows = {name: load_rows(conn, f"{prefix}_{name}", since - 24 * 3600) for name in (TOTAL, *STAGES)}
        new_states = decide(rows)
        plan = Plan()
        for name in STAGES:
            plan_entity(conn, f"{prefix}_{name}", rows[name], new_states, since, now, plan)
        summary = {
            "changed_states": len(plan.states),
            "changed_stats": len(plan.stat_updates) + len(plan.stat_deletes),
            "checked": plan.checked,
        }
        if plan.mismatches:
            return {"status": "self_check_failed", **summary, "mismatches": plan.mismatches[:5]}
        if not plan.states and not plan.stat_updates and not plan.stat_deletes:
            return {"status": "ok", **summary}
        if dry_run:
            planned = {sid: state for sid, (state, _) in plan.states.items()}
            return {"status": "dry_run", **summary, "states": planned}
        conn.begin()
        undo = write_undo(conn, plan, undo_dir, now)
        for state_id, (state, changed) in plan.states.items():
            conn.execute("UPDATE states SET state = ?, last_changed_ts = ? WHERE state_id = ?",
                         (state, changed, state_id))
        for table, sid, mean, lo, hi in plan.stat_updates:
            conn.execute(f"UPDATE {table} SET mean = ?, min = ?, max = ? WHERE id = ?", (mean, lo, hi, sid))
        for table, sid in plan.stat_deletes:
            conn.execute(f"DELETE FROM {table} WHERE id = ?", (sid,))
        conn.commit()
        return {"status": "ok", **summary, "undo": undo}
    finally:
        conn.close()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--db", default="/config/home-assistant_v2.db", help="SQLite file or Postgres URL")
    parser.add_argument("--db-secret", help="take the database URL from this secrets.yaml key instead")
    parser.add_argument("--secrets", default="/config/secrets.yaml")
    parser.add_argument("--prefix", required=True, help="entity id prefix, e.g. sensor.viktor_barzins_iphone_17")
    parser.add_argument("--undo-dir", default="/config/sleep_stage_cleanup")
    parser.add_argument("--lookback-hours", type=float, default=72)
    parser.add_argument("--dry-run", action="store_true", help="report the changes, write nothing")
    args = parser.parse_args(argv)
    started = time.time()
    try:
        db = args.db
        if args.db_secret:
            db = read_secret(args.secrets, args.db_secret)
            if not db:
                raise ValueError(f"{args.db_secret} not found in {args.secrets}")
        out = run(db, args.prefix, undo_dir=args.undo_dir, lookback_hours=args.lookback_hours,
                  dry_run=args.dry_run)
    except Exception as exc:  # the sensor must always get a status line
        out = {"status": "error", "detail": f"{type(exc).__name__}: {exc}"}
    out["run_at"] = dt.datetime.fromtimestamp(started, dt.UTC).isoformat(timespec="seconds")
    out["seconds"] = round(time.time() - started, 2)
    print(json.dumps(out))
    return 0


def main_for_test(argv):
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        code = main(argv)
    return code, buf.getvalue().strip()


if __name__ == "__main__":
    sys.exit(main())
