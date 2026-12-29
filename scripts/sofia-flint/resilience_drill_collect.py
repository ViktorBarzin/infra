"""Turn one resilience drill run into one table per case.

Reads drill.log (the router), household.log (the Proxmox host probe) and
breakglass.log (the break-glass VM probe) from the run directory that
resilience-drill-ctl.sh collect fills, and prints, per case: how long the
switch took on the router and as a client saw it, how long recovery took,
how many lookups and requests failed and for how long, and whether the
revert verified. docs/runbooks/home-resilience-drill.md explains each row.

    python3 resilience_drill_collect.py RUN_DIR
"""

from __future__ import annotations

import sys
from datetime import datetime, timezone
from dataclasses import dataclass, field
from pathlib import Path

BACKUP_EGRESS = "2.56.52.209"
CHECKS = ("dns-inet", "dns-me", "dns-lan", "http", "ssh-router", "ssh-pve")
# How long after a case ends its client-side effects still count.
TAIL = 15.0
REBOOT_WINDOW = 600.0


@dataclass
class Event:
    t: float
    case: str
    name: str
    kv: dict[str, str]


@dataclass
class Sample:
    t: float
    check: str
    ok: bool
    ms: int
    detail: str


@dataclass
class Case:
    name: str
    apply: float
    revert: float | None = None
    end: float | None = None
    events: list[Event] = field(default_factory=list)


def parse_drill(text: str) -> list[Event]:
    events = []
    for line in text.splitlines():
        parts = line.split()
        if len(parts) < 4 or not parts[0].isdigit():
            continue
        kv = dict(p.split("=", 1) for p in parts[4:] if "=" in p)
        events.append(Event(float(parts[0]), parts[2], parts[3], kv))
    return events


def parse_probe(text: str) -> list[Sample]:
    samples = []
    for line in text.splitlines():
        parts = line.split(maxsplit=4)
        if len(parts) < 4 or parts[1] not in CHECKS or not parts[0].isdigit():
            continue
        samples.append(
            Sample(int(parts[0]) / 1000, parts[1], parts[2] == "ok", int(parts[3]), parts[4] if len(parts) > 4 else "")
        )
    return samples


def cases_from(events: list[Event]) -> list[Case]:
    cases: list[Case] = []
    for e in events:
        if e.name == "apply":
            cases.append(Case(e.case, e.t))
        if not cases or e.case != cases[-1].name:
            continue
        c = cases[-1]
        c.events.append(e)
        if e.name in ("revert", "timer-fired") and c.revert is None and "what" not in e.kv:
            c.revert = e.t
        if e.name in ("end", "abort") or (e.name == "verify" and c.end is None):
            c.end = e.t
    for c in cases:
        if c.end is None:
            c.end = c.apply + REBOOT_WINDOW if c.name == "router-reboot" else max(ev.t for ev in c.events)
    return cases


def outage(samples: list[Sample]) -> float:
    """Longest span from a failed try to the next good one, in seconds."""
    longest = 0.0
    first_fail = None
    for s in samples:
        if not s.ok and first_fail is None:
            first_fail = s.t
        elif s.ok and first_fail is not None:
            longest = max(longest, s.t - first_fail)
            first_fail = None
    if first_fail is not None and samples:
        longest = max(longest, samples[-1].t - first_fail)
    return longest


def kv(c: Case, name: str, key: str = "secs") -> str | None:
    for e in c.events:
        if e.name == name and key in e.kv:
            return e.kv[key]
    return None


def report(case: Case, samples: list[Sample]) -> list[tuple[str, str]]:
    assert case.end is not None
    lo, hi = case.apply, case.end + TAIL
    win = [s for s in samples if lo <= s.t <= hi]
    rows: list[tuple[str, str]] = []

    def secs(v: str | None) -> str:
        return f"{v} s" if v is not None else "-"

    if case.name in ("a1-cut", "both"):
        http = [s for s in win if s.check == "http"]
        on_backup = next((s for s in http if s.ok and s.detail == f"egress={BACKUP_EGRESS}"), None)
        back = (
            next((s for s in http if s.ok and s.t >= case.revert and s.detail != f"egress={BACKUP_EGRESS}"), None)
            if case.revert
            else None
        )
        rows.append(("failover, router (kmwan A1 offline)", secs(kv(case, "failover"))))
        rows.append(("failover, client (first HTTPS via backup)", f"{on_backup.t - case.apply:.1f} s" if on_backup else "never"))
        rows.append(("recovery, router (kmwan A1 online)", secs(kv(case, "recovered"))))
        rows.append(
            ("recovery, client (first HTTPS via A1)", f"{back.t - case.revert:.1f} s" if back and case.revert else "never")
        )
    elif case.name == "agh-crashloop":
        rows.append(("AGH kills until procd gave up", kv(case, "procd-gave-up", "kills") or "-"))
        rows.append(("failover, watchdog marker after first kill", secs(kv(case, "failover"))))
        rows.append(("failover, after AGH stayed dead", secs(kv(case, "failover", "after_dead"))))
        rows.append(("failback after failover", secs(kv(case, "failback"))))
    elif case.name == "router-reboot":
        rows.append(("router answered ssh again, after it went down", secs(kv(case, "back"))))
    elif case.name == "homelab-gone":
        rows.append(("firewall reloads that removed the rules", str(sum(e.name == "reasserted" for e in case.events))))
    for check in CHECKS:
        got = [s for s in win if s.check == check]
        if not got:
            continue
        fails = sum(not s.ok for s in got)
        slow = sum(s.ok and s.ms > 1000 for s in got)
        oks = sorted(s.ms for s in got if s.ok)
        p50 = f"{oks[len(oks) // 2]} ms" if oks else "-"
        rows.append(
            (
                f"{check}: failed / tries, longest outage",
                f"{fails} / {len(got)}, {outage(got):.0f} s (ok p50 {p50}, max {oks[-1] if oks else '-'} ms, {slow} over 1 s)",
            )
        )
        if check == "dns-me":
            answers = sorted({s.detail for s in got if s.ok})
            rows.append(("dns-me answers seen", ", ".join(answers) or "-"))
    verify = [e for e in case.events if e.name == "verify"]
    rows.append(
        (
            "revert verified",
            ("yes" if verify[-1].kv.get("result") == "ok" else f"NO ({verify[-1].kv.get('problems', '')})")
            if verify
            else ("n/a (run verify-boot)" if case.name in ("router-reboot", "whole-run") else "NO (no verify logged)"),
        )
    )
    for e in case.events:
        if e.name in ("timer-fired", "abort", "skip", "no-failover", "no-failback"):
            rows.append((f"note: {e.name}", " ".join(f"{k}={v}" for k, v in e.kv.items()) or "-"))
    return rows


def main(run: Path) -> int:
    def read(name: str) -> str:
        p = run / name
        return p.read_text() if p.exists() else ""

    events = parse_drill(read("drill.log"))
    samples = sorted(parse_probe(read("household.log")) + parse_probe(read("breakglass.log")), key=lambda s: s.t)
    for e in events:
        if e.case == "-" and e.name in ("abort", "deadman", "finished", "stop"):
            print(f"run: {e.name} {' '.join(f'{k}={v}' for k, v in e.kv.items())}")
    cases = cases_from(events)
    if not cases:
        # After router-reboot the router's log is gone with its /tmp; the
        # probes still show what the house saw over the whole run.
        if not samples:
            print("no case was applied and no probe data")
            return 1
        print("no router log; the whole probe run as one window")
        cases = [Case("whole-run", samples[0].t, end=samples[-1].t)]
    for c in cases:
        rows = report(c, samples)
        width = max(len(k) for k, _ in rows)
        start = datetime.fromtimestamp(c.apply, timezone.utc).strftime("%H:%M:%SZ")
        print(f"\n## {c.name}  (from {start}, {(c.end or c.apply) - c.apply:.0f} s)")
        for k, v in rows:
            print(f"  {k.ljust(width)}  {v}")
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    sys.exit(main(Path(sys.argv[1])))
