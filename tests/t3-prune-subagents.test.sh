#!/usr/bin/env bash
# Tests for scripts/t3-prune-subagents.py against a fake T3 server and a small
# state database. No root, no real T3, no network beyond 127.0.0.1.
#
# The job deletes subagent threads 7 days after their last update, so the T3
# database stops growing by about 250 MB a day (2026-12-06). These tests pin
# what it may delete: only subagent threads, only old ones, never top-level
# threads, and nothing while the update lock is held or in a dry run.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
server=""
trap '[ -n "$server" ] && kill "$server" 2>/dev/null; rm -rf "$TMP"' EXIT
SCRIPT="$HERE/scripts/t3-prune-subagents.py"

pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want [$3], got [$2])"; fi; }

# A state database with the columns the job reads.
DB="$TMP/statev2.sqlite"
old=$(date -u -d '-10 days' +%Y-%m-%dT%H:%M:%S.000Z)
new=$(date -u -d '-2 days' +%Y-%m-%dT%H:%M:%S.000Z)
sqlite3 "$DB" >/dev/null <<SQL
PRAGMA journal_mode=WAL;
CREATE TABLE orchestration_v2_projection_threads (
  thread_id TEXT PRIMARY KEY, updated_at TEXT NOT NULL, archived_at TEXT,
  deleted_at TEXT, payload_json TEXT NOT NULL);
INSERT INTO orchestration_v2_projection_threads VALUES
  ('thread:subagent:old1', '$old', NULL, NULL, '{}'),
  ('thread:provider:old2', '$old', NULL, NULL, '{"lineage":{"relationshipToParent":"subagent"}}'),
  ('thread:subagent:archived', '$old', '$old', NULL, '{}'),
  ('thread:subagent:recent', '$new', NULL, NULL, '{}'),
  ('thread:subagent:gone', '$old', NULL, '$old', '{}'),
  ('top-old', '$old', NULL, NULL, '{"lineage":{}}'),
  ('top-bad-json', '$old', NULL, NULL, 'not json');
SQL

# Fake T3: answers each Request with Success, records the payloads, and fails
# deletes for ids listed in $TMP/fail-ids. Rejects a wrong bearer token.
cat >"$TMP/fake_t3.py" <<'PY'
import asyncio, json, sys, websockets
port_file, log_file, fail_file = sys.argv[1], sys.argv[2], sys.argv[3]
async def handler(ws, path):
    if ws.request_headers.get("authorization") != "Bearer test-token" or "orchestrationProtocol=2" not in path:
        await ws.close(4001, "unauthorized"); return
    await ws.send(json.dumps({"_tag": "Ping"}))
    async for raw in ws:
        msg = json.loads(raw)
        if msg.get("_tag") != "Request": continue
        with open(log_file, "a") as f: f.write(json.dumps(msg) + "\n")
        try: fails = open(fail_file).read().split()
        except FileNotFoundError: fails = []
        if msg["payload"].get("threadId") in fails:
            exit = {"_tag": "Failure", "cause": {"_tag": "Fail", "error": "boom"}}
        else:
            exit = {"_tag": "Success", "value": {"sequence": 1}}
        await ws.send(json.dumps({"_tag": "Exit", "requestId": msg["id"], "exit": exit}))
async def main():
    async with websockets.serve(handler, "127.0.0.1", 0) as srv:
        open(port_file, "w").write(str(srv.sockets[0].getsockname()[1]))
        await asyncio.Future()
asyncio.run(main())
PY
python3 -I "$TMP/fake_t3.py" "$TMP/port" "$TMP/requests" "$TMP/fail-ids" &
server=$!
for _ in $(seq 50); do [ -s "$TMP/port" ] && break; sleep 0.1; done
PORT=$(cat "$TMP/port")

printf '{"someone":{"host":"t3","os_user":"%s","port":%s}}\n' "$(id -un)" "$PORT" >"$TMP/dispatch.json"
: >"$TMP/update.lock"
export T3_TOKEN=test-token T3_DISPATCH_JSON="$TMP/dispatch.json" T3_UPDATE_LOCK="$TMP/update.lock"
run() { : >"$TMP/requests"; python3 -I "$SCRIPT" --db "$DB" "$@" >"$TMP/out" 2>&1; echo $? >"$TMP/rc"; }
deleted() { python3 -c 'import json,sys; print(" ".join(sorted(json.loads(l)["payload"]["threadId"] for l in open(sys.argv[1]) if json.loads(l)["tag"]=="orchestration.dispatchCommand")))' "$TMP/requests"; }

# 1. A normal run deletes the three old subagent threads and nothing else.
run
check "normal run exits 0" "$(cat "$TMP/rc")" "0"
check "deletes only old subagent threads" "$(deleted)" "thread:provider:old2 thread:subagent:archived thread:subagent:old1"
check "sends thread.delete commands" "$(python3 -c 'import json,sys; print(sorted({json.loads(l)["payload"]["type"] for l in open(sys.argv[1])}))' "$TMP/requests")" "['thread.delete']"
check "each command has its own id" "$(python3 -c 'import json,sys; ids=[json.loads(l)["payload"]["commandId"] for l in open(sys.argv[1])]; print(len(ids)==len(set(ids)))' "$TMP/requests")" "True"
grep -q 'deleted 3 of 3' "$TMP/out" && ok "reports the count" || bad "reports the count: $(cat "$TMP/out")"

# 2. A dry run lists the candidates and sends nothing.
run --dry-run
check "dry run exits 0" "$(cat "$TMP/rc")" "0"
check "dry run sends nothing" "$(wc -l <"$TMP/requests")" "0"
grep -q '3 subagent threads' "$TMP/out" && ok "dry run reports candidates" || bad "dry run reports candidates: $(cat "$TMP/out")"

# 3. --limit caps one run, oldest first.
run --limit 1
check "limit caps deletes" "$(wc -l <"$TMP/requests" | tr -d ' ')" "1"

# 4. --days moves the cut-off: with 1 day the recent thread qualifies too.
run --days 1 --dry-run
grep -q '4 subagent threads' "$TMP/out" && ok "days sets the cut-off" || bad "days sets the cut-off: $(cat "$TMP/out")"

# 5. While another script holds the update lock past the wait, the job stands aside.
python3 -c 'import fcntl,sys,time; f=open(sys.argv[1]); fcntl.flock(f, fcntl.LOCK_EX); time.sleep(30)' "$TMP/update.lock" &
holder=$!; sleep 0.3
run --lock-wait-seconds 1
check "lock held exits 0" "$(cat "$TMP/rc")" "0"
check "lock held sends nothing" "$(wc -l <"$TMP/requests" | tr -d ' ')" "0"
grep -q 'update lock' "$TMP/out" && ok "lock held is logged" || bad "lock held is logged: $(cat "$TMP/out")"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null

# 5b. A short hold, like t3-watchdog's sweep, is waited out and the run goes ahead.
python3 -c 'import fcntl,sys,time; f=open(sys.argv[1]); fcntl.flock(f, fcntl.LOCK_EX); time.sleep(2)' "$TMP/update.lock" &
holder=$!; sleep 0.3
run --lock-wait-seconds 10
check "short hold is waited out" "$(wc -l <"$TMP/requests" | tr -d ' ')" "3"
wait "$holder" 2>/dev/null

# 6. A failed delete is reported and the run exits non-zero; others still go.
echo "thread:subagent:old1" >"$TMP/fail-ids"
run
check "failure exits 1" "$(cat "$TMP/rc")" "1"
grep -q 'deleted 2 of 3' "$TMP/out" && ok "failure keeps going" || bad "failure keeps going: $(cat "$TMP/out")"
rm -f "$TMP/fail-ids"

# 7. Five failures in a row stop the run early.
python3 - "$DB" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.executemany("INSERT INTO orchestration_v2_projection_threads VALUES (?, '2020-01-01T00:00:00.000Z', NULL, NULL, '{}')",
               [(f"thread:subagent:f{i}",) for i in range(8)])
db.commit()
PY
printf 'thread:subagent:f%s\n' 0 1 2 3 4 5 6 7 >"$TMP/fail-ids"
run
check "stops after 5 failures" "$(wc -l <"$TMP/requests" | tr -d ' ')" "5"
check "stopped run exits 1" "$(cat "$TMP/rc")" "1"
rm -f "$TMP/fail-ids"

# 8. A wrong token fails cleanly instead of hanging.
T3_TOKEN=wrong run
check "wrong token exits 1" "$(cat "$TMP/rc")" "1"

echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
