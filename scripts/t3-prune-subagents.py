#!/usr/bin/env python3
"""Delete a T3 user's subagent threads some days after their last update.

Runs AS the T3 user, from t3-prune-subagents@<user>.timer. Reads candidates from
the user's statev2.sqlite read-only, then sends `thread.delete` for each one to
the user's own t3 serve over its WebSocket API, the same command the T3 web app
sends. T3 then purges the rows in its compaction pass.

Why: subagent threads were about half of the T3 database and grew it by about
250 MB a day (2026-12-06), which slowed thread opens on the HDD-backed devvm.
Nobody reopens a subagent thread after a week. The parent thread keeps the
subagent's result and resumes normally, and the full transcript stays in
~/.claude/projects and in ClickHouse (`homelab claude-sessions`). Top-level
threads are never touched.
"""
import argparse
import asyncio
import fcntl
import json
import os
import pwd
import sqlite3
import subprocess
import sys
import time
import uuid

import websockets
import websockets.exceptions  # not loaded by `import websockets` on 10.x

LOCK = os.environ.get("T3_UPDATE_LOCK", "/run/t3-autoupdate.lock")
DISPATCH = os.environ.get("T3_DISPATCH_JSON", "/etc/t3-serve/dispatch.json")
MAX_FAILURES_IN_A_ROW = 5

# Subagent threads (by id or by lineage) that are not deleted yet and have not
# changed since the cut-off. updated_at is ISO-8601 UTC with milliseconds and a
# trailing Z, so a string compare against the same format orders correctly.
CANDIDATES = """
SELECT thread_id FROM orchestration_v2_projection_threads
WHERE deleted_at IS NULL
  AND updated_at < strftime('%Y-%m-%dT%H:%M:%fZ', 'now', ?)
  AND (thread_id LIKE 'thread:subagent:%'
       OR (json_valid(payload_json)
           AND json_extract(payload_json, '$.lineage.relationshipToParent') = 'subagent'))
ORDER BY updated_at
LIMIT ?
"""


def log(msg):
    print(f"t3-prune-subagents: {msg}", flush=True)


def update_lock_busy(wait_s):
    """True if the maintenance lock stays held for wait_s seconds. A person
    holds it while a user's T3 is stopped or moved (docs/runbooks/
    devvm-t3-data.md). t3-watchdog holds it for a few seconds every minute,
    so wait rather than skip. Only checked at the start: the lock is not held
    during the deletes, so the watchdog is never blocked by this job."""
    try:
        fd = os.open(LOCK, os.O_RDONLY)
    except FileNotFoundError:
        return False
    deadline = time.monotonic() + wait_s
    try:
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
                fcntl.flock(fd, fcntl.LOCK_UN)
                return False
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    return True
                time.sleep(min(5, max(0.1, deadline - time.monotonic())))
    finally:
        os.close(fd)


def own_port():
    me = pwd.getpwuid(os.getuid()).pw_name
    with open(DISPATCH) as f:
        for entry in json.load(f).values():
            if entry.get("os_user") == me:
                return int(entry["port"])
    raise SystemExit(f"no t3 port for {me} in {DISPATCH}")


def candidates(db_path, days, limit):
    db = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=60)
    try:
        return [row[0] for row in db.execute(CANDIDATES, (f"-{days} days", limit))]
    finally:
        db.close()


def issue_token(base_dir):
    token = os.environ.get("T3_TOKEN")
    if token:
        return token
    out = subprocess.run(
        ["t3", "auth", "session", "issue", "--base-dir", base_dir, "--token-only",
         "--ttl", "3h", "--label", "t3-prune-subagents",
         "--scope", "orchestration:read", "--scope", "orchestration:operate"],
        check=True, capture_output=True, text=True, timeout=120)
    return out.stdout.strip()


async def delete_all(port, token, ids, budget_s):
    """Send thread.delete for each id, one at a time. Returns (deleted, failed)."""
    deleted = failed = in_a_row = 0
    deadline = time.monotonic() + budget_s
    uri = f"ws://127.0.0.1:{port}/ws?orchestrationProtocol=2"
    async with websockets.connect(uri, extra_headers={"authorization": f"Bearer {token}"},
                                  max_size=None, open_timeout=30) as ws:
        for n, thread_id in enumerate(ids, 1):
            if time.monotonic() > deadline:
                log(f"time budget of {budget_s}s used; the rest waits for the next run")
                break
            request_id = str(n)
            await ws.send(json.dumps({
                "_tag": "Request", "id": request_id, "tag": "orchestration.dispatchCommand",
                "payload": {"type": "thread.delete", "commandId": str(uuid.uuid4()),
                            "threadId": thread_id},
                "headers": []}))
            while True:
                msg = json.loads(await asyncio.wait_for(ws.recv(), timeout=300))
                if msg.get("_tag") == "Ping":
                    await ws.send(json.dumps({"_tag": "Pong"}))
                elif msg.get("_tag") == "Exit" and msg.get("requestId") == request_id:
                    break
            if msg["exit"].get("_tag") == "Success":
                deleted += 1
                in_a_row = 0
            else:
                failed += 1
                in_a_row += 1
                log(f"delete failed for {thread_id}: {json.dumps(msg['exit'])[:300]}")
                if in_a_row >= MAX_FAILURES_IN_A_ROW:
                    log(f"{in_a_row} failures in a row; stopping")
                    break
            if n % 100 == 0:
                log(f"progress: {deleted} deleted, {failed} failed of {len(ids)}")
    return deleted, failed


def main():
    home = pwd.getpwuid(os.getuid()).pw_dir
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--db", default=f"{home}/.t3/userdata/statev2.sqlite")
    p.add_argument("--base-dir", default=f"{home}/.t3")
    p.add_argument("--days", type=int, default=7)
    p.add_argument("--limit", type=int, default=2000)
    p.add_argument("--budget-seconds", type=int, default=3 * 3600)
    p.add_argument("--lock-wait-seconds", type=int, default=900)
    p.add_argument("--dry-run", action="store_true")
    args = p.parse_args()

    if update_lock_busy(args.lock_wait_seconds):
        log("update lock held (t3 update, drain or maintenance running); skipping this run")
        return 0
    ids = candidates(args.db, args.days, args.limit)
    log(f"{len(ids)} subagent threads unchanged for {args.days}+ days")
    if args.dry_run or not ids:
        return 0
    try:
        deleted, failed = asyncio.run(delete_all(own_port(), issue_token(args.base_dir),
                                                 ids, args.budget_seconds))
    except (OSError, asyncio.TimeoutError, subprocess.SubprocessError,
            websockets.exceptions.WebSocketException) as e:
        log(f"could not talk to t3: {type(e).__name__}: {e}")
        return 1
    log(f"done: deleted {deleted} of {len(ids)}, {failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
