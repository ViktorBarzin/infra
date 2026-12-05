#!/usr/bin/env python3
"""Record and read Viktor's Day steps (infra GLOSSARY.md, "Viktor's London day").

Called from packages/day_timeline.yaml:
  day_step.py record <step> --at <iso> [--source <text>]   one row per Day step
  day_step.py week                                          JSON for sensor.day_timeline

Rows live in the table day_step of the ha_london Postgres database (the
recorder's database, reached with recorder_db_url from secrets.yaml), so they
outlive the recorder's 10-day history. A day runs from 04:00 to 04:00 London
time, so falling asleep after midnight belongs to the evening before.
Tests: test_day_step.py (pytest on the devvm; the HA container has no pytest).
"""
import argparse
import json
import re
import sys
from datetime import date, datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

LONDON = ZoneInfo("Europe/London")
DAY_START = timedelta(hours=4)
SECRETS = Path("/config/secrets.yaml")
STEPS = {
    "wake": "Wake",
    "kitchen": "Morning kitchen visit",
    "left_home": "Left home",
    "ride_start": "Ride start",
    "ride_end": "Ride end",
    "office_in": "Arrived at office",
    "office_out": "Left office",
    "home": "Arrived home",
    "bedtime": "Bedtime",
    "asleep": "Asleep",
}
SCHEMA = """
CREATE TABLE IF NOT EXISTS day_step (
  id bigserial PRIMARY KEY,
  day date NOT NULL,
  step text NOT NULL,
  at timestamptz NOT NULL,
  source text,
  UNIQUE (step, at)
);
CREATE INDEX IF NOT EXISTS day_step_day ON day_step (day);
"""


def day_of(at):
    return (at.astimezone(LONDON) - DAY_START).date()


def parse_at(text):
    at = datetime.fromisoformat(text)
    if at.tzinfo is None:
        raise ValueError("--at needs a timezone: %s" % text)
    return at


def check_step(step):
    if step not in STEPS:
        raise ValueError("unknown step %r; known: %s" % (step, ", ".join(STEPS)))
    return step


def db_url(secrets_text):
    m = re.search(r"^recorder_db_url:\s*['\"]?([^'\"\s]+)", secrets_text, re.M)
    if not m:
        raise KeyError("recorder_db_url not in secrets.yaml")
    return m.group(1)


def build_week(rows, today, days=7):
    """rows: (day, step, at) tuples. One cell per step per day, times in London."""
    span = [today - timedelta(days=n) for n in range(days - 1, -1, -1)]
    index = {d: i for i, d in enumerate(span)}
    cells = {step: [[] for _ in span] for step in STEPS}
    for day, step, at in sorted(rows, key=lambda r: r[2]):
        if day in index and step in cells:
            cells[step][index[day]].append(at.astimezone(LONDON).strftime("%H:%M"))
    return {
        "days": [d.isoformat() for d in span],
        "steps": [
            {"key": step, "label": label, "cells": [", ".join(c) for c in cells[step]]}
            for step, label in STEPS.items()
        ],
        "today_count": sum(1 for day, _, _ in rows if day == today),
    }


def connect():
    import psycopg2  # in the HA container, used by the recorder

    conn = psycopg2.connect(db_url(SECRETS.read_text()), connect_timeout=10)
    with conn, conn.cursor() as cur:
        cur.execute(SCHEMA)
    return conn


def record(step, at, source):
    conn = connect()
    with conn, conn.cursor() as cur:
        cur.execute(
            "INSERT INTO day_step (day, step, at, source) VALUES (%s, %s, %s, %s)"
            " ON CONFLICT (step, at) DO NOTHING",
            (day_of(at), step, at, source),
        )
        inserted = cur.rowcount
    conn.close()
    return {"ok": True, "step": step, "day": day_of(at).isoformat(), "inserted": inserted}


def week(today):
    conn = connect()
    with conn, conn.cursor() as cur:
        cur.execute(
            "SELECT day, step, at FROM day_step WHERE day > %s AND day <= %s",
            (today - timedelta(days=7), today),
        )
        rows = cur.fetchall()
    conn.close()
    return build_week(rows, today)


def main(argv=None):
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("record")
    r.add_argument("step")
    r.add_argument("--at")
    r.add_argument("--source", default="")
    sub.add_parser("week")
    a = p.parse_args(argv)
    try:
        if a.cmd == "record":
            at = parse_at(a.at) if a.at else datetime.now(LONDON)
            out = record(check_step(a.step), at, a.source[:200])
        else:
            out = week(day_of(datetime.now(LONDON)))
    except Exception as e:  # one JSON line either way, so HA can show the error
        out = {"ok": False, "error": "%s: %s" % (type(e).__name__, e)}
        print(json.dumps(out))
        return 1
    print(json.dumps(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
