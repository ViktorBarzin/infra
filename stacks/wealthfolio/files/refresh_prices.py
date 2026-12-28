#!/usr/bin/env python3
"""Fetch current prices into Wealthfolio and wait until today's values use them.

First step of the wealthfolio chain (files/chain.sh) on weekdays in market
hours. It does what the UI's refresh button does: log in, then
POST /api/v1/market-data/sync, which queues an incremental quote sync and a
valuation recalculation and answers 204 at once. The job finishes about a
second later; this script waits for it on the server's event stream
(/api/v1/events/stream), so the copy to Postgres that follows sees the new
prices. Design: docs/adr/0034-net-worth-reaches-the-watch-through-ha.md.

Exit 1 when the quote sync or the recalculation reports an error, or when
no completion arrives within TIMEOUT_S. The recalculation runs on cached
quotes after a failed quote sync, so the chain still copies after a failure.

Runs on the job-runtime image; stdlib only.
Env:
  WF_URL      - Wealthfolio, e.g. http://localhost:8080 from the same pod
  WF_PASSWORD - Wealthfolio's web password
"""
import json
import os
import socket
import sys
import time
import urllib.request

TIMEOUT_S = 120


def wait_for_recalc(lines):
    """Read SSE lines until the recalculation after our quote sync completes.

    Wealthfolio runs one portfolio job at a time, and a job that syncs quotes
    sends market:sync-start before it recalculates. So the first
    portfolio:update-complete after a market:sync-start belongs to our sync;
    one that arrives earlier is a job that was already running.
    Returns the errors reported on the way, [] when there were none.
    """
    synced = False
    errors = []
    name, data = None, []
    for raw in lines:
        line = raw.rstrip("\r\n")
        if line.startswith("event:"):
            name = line[len("event:"):].strip()
        elif line.startswith("data:"):
            data.append(line[len("data:"):].strip())
        elif line == "":
            if name == "market:sync-start":
                synced = True
            elif synced and name in ("market:sync-error", "portfolio:update-error"):
                errors.append("%s %s" % (name, "\n".join(data)))
            elif synced and name == "portfolio:update-complete":
                return errors
            name, data = None, []
    raise RuntimeError("event stream ended before the recalculation completed")


def _request(path, body=None, cookie=None):
    headers = {"Content-Type": "application/json"}
    if cookie:
        headers["Cookie"] = cookie
    return urllib.request.Request(
        os.environ["WF_URL"].rstrip("/") + path,
        data=None if body is None else json.dumps(body).encode(),
        headers=headers,
        method="GET" if body is None else "POST",
    )


def login():
    """The session cookie, as `name=value` pairs for a Cookie header."""
    req = _request("/api/v1/auth/login", {"password": os.environ["WF_PASSWORD"]})
    with urllib.request.urlopen(req, timeout=15) as resp:
        cookies = [c.split(";", 1)[0] for c in resp.headers.get_all("Set-Cookie") or []]
    if not cookies:
        raise RuntimeError("login returned no session cookie")
    return "; ".join(cookies)


def _lines_until(resp, deadline):
    """Lines from the open stream, stopping at the deadline.

    The server sends a keep-alive every 15 s, so a read blocks at most that long.
    """
    while time.monotonic() < deadline:
        line = resp.readline()
        if not line:
            return
        yield line.decode()
    raise TimeoutError("no recalculation completed within %d s" % TIMEOUT_S)


def main():
    started = time.monotonic()
    cookie = login()
    # Subscribe before asking for the sync: once the stream's headers are
    # back the server is subscribed, so no event of our job can be missed.
    with urllib.request.urlopen(_request("/api/v1/events/stream", cookie=cookie), timeout=30) as events:
        sync = _request("/api/v1/market-data/sync", {"refetchAll": False}, cookie=cookie)
        with urllib.request.urlopen(sync, timeout=30) as resp:
            if resp.status != 204:
                raise RuntimeError("market-data/sync answered HTTP %s" % resp.status)
        try:
            errors = wait_for_recalc(_lines_until(events, started + TIMEOUT_S))
        except socket.timeout as err:
            raise TimeoutError("event stream went quiet: %s" % err) from err
    took = time.monotonic() - started
    if errors:
        for error in errors:
            print("prices: %s" % error)
        print("prices: recalculated with errors in %.1f s" % took)
        return 1
    print("prices: synced and recalculated in %.1f s" % took)
    return 0


if __name__ == "__main__":
    sys.exit(main())
