#!/usr/bin/env python3
"""Restart ha-london's Core when its history stops reaching Postgres.

Runs every 5 minutes in the Sofia cluster as the `recorder-watchdog` task of
the ha-london-jobs Loop (stacks/health/ha_london_jobs.tf; docs/architecture/
london-site.md, "History (recorder)").

Why: ha-london's recorder writes to Postgres in Sofia through the tunnel. If
the tunnel is down when Core starts, the recorder gives up and records
nothing until the next restart. While Core runs, a lost connection can also
stop it. Either way the newest state row grows old.

Rule: restart Core when the newest state row is over 15 minutes old and Core
has been up for over an hour. The hour keeps Core's start from being judged
and allows at most one restart an hour, because a restart is the heaviest
thing the Pi does.

Until 2027-01-01 this ran on the Pi as a command_line sensor that started a
Python process every 2 minutes, which the Pi's memory could not spare.

Exit codes: 0 when the check ran (restart or not), 1 when Postgres did not
answer, so LoopTaskFailing fires. An unreachable Home Assistant exits 0:
ExternalBackendDown already reports it, and there is nothing to restart.
"""
import datetime as dt
import json
import os
import sys
import time
import urllib.error
import urllib.request

STALE_S = 15 * 60
MIN_UPTIME_S = 60 * 60


def should_restart(newest_row_ts, core_started_ts, now):
    """True when history is stale and Core has run long enough to judge."""
    if newest_row_ts is None or core_started_ts is None:
        return False
    return now - newest_row_ts > STALE_S and now - core_started_ts > MIN_UPTIME_S


def newest_row(db_url):
    import psycopg2

    with psycopg2.connect(db_url, connect_timeout=10) as conn, conn.cursor() as cur:
        cur.execute("SELECT max(last_updated_ts) FROM states")
        return cur.fetchone()[0]


def ha(method, path, token, base):
    req = urllib.request.Request(f"{base}{path}", method=method,
                                 headers={"Authorization": f"Bearer {token}",
                                          "Content-Type": "application/json"},
                                 data=b"{}" if method == "POST" else None)
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.load(resp)


def core_started(token, base):
    """Core's start time from sensor.uptime (an ISO timestamp), None if unknown."""
    state = ha("GET", "/api/states/sensor.uptime", token, base)["state"]
    try:
        return dt.datetime.fromisoformat(state).timestamp()
    except ValueError:
        return None


def main():
    now = time.time()
    try:
        newest = newest_row(os.environ["HA_LONDON_DB_URL"])
    except Exception as exc:
        print(f"Postgres did not answer: {type(exc).__name__}: {exc}")
        return 1
    age = None if newest is None else round(now - newest)
    if newest is not None and now - newest <= STALE_S:
        print(f"history fresh: newest row {age} s old")
        return 0
    token, base = os.environ["HA_TOKEN"], os.environ["HA_URL"]
    try:
        started = core_started(token, base)
    except (urllib.error.URLError, OSError, KeyError, ValueError) as exc:
        print(f"history stale ({age} s) but Home Assistant did not answer: {exc}; nothing to restart")
        return 0
    if not should_restart(newest, started, now):
        up = None if started is None else round(now - started)
        print(f"history stale ({age} s); Core up {up} s, under {MIN_UPTIME_S} s, so no restart yet")
        return 0
    print(f"history stale ({age} s) and Core up {round(now - started)} s: restarting Core")
    try:
        ha("POST", "/api/services/homeassistant/restart", token, base)
    except (urllib.error.URLError, OSError) as exc:
        # Core drops the connection as it stops; the restart still happens.
        print(f"restart call ended with {exc}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
