#!/usr/bin/env bash
# Pure-bash tests for the forced migration of a t3-serve@ that has stayed
# deferred too long, and for the helpers it uses: the deferral marker, the
# active-thread query, the resume message and the page-cache warm-up.
# No root, no bats. runuser, t3, systemctl and logger are stubs on PATH.
# Run: bash tests/t3-forced-migrate.test.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/stubs"
CALLS="$TMP/calls"; : >"$CALLS"; export CALLS
# runuser -u <user> -- <cmd...>: record, then run the command as ourselves.
printf '#!/bin/bash\necho "runuser $*" >>"$CALLS"\nshift 3\nexec "$@"\n' >"$TMP/stubs/runuser"
# t3 thread send ...: record; T3_SEND_FAIL=<id> makes the send to that thread fail.
printf '#!/bin/bash\necho "t3 $*" >>"$CALLS"\nfor a in "$@"; do [ "$a" = "${T3_SEND_FAIL:-none}" ] && exit 1; done\nexit 0\n' >"$TMP/stubs/t3"
# systemctl show -p ActiveEnterTimestamp: $UNIT_STARTED (a date string).
printf '#!/bin/bash\n[ "$1" = show ] && { echo "${UNIT_STARTED:-}"; exit 0; }\nexit 0\n' >"$TMP/stubs/systemctl"
printf '#!/bin/bash\nexit 0\n' >"$TMP/stubs/logger"
chmod +x "$TMP/stubs/"*
export PATH="$TMP/stubs:$PATH"

export T3_SAFE_RESTART_LIB="$HERE/scripts/t3-safe-restart.sh"
export T3_LINK="$TMP/stubs/t3"
export T3_HOME_BASE="$TMP/home"
export T3_STATE_DIR="$TMP/state"
# shellcheck source=/dev/null
. "$HERE/scripts/t3-migrate-idle.sh"   # main-guarded: defines functions only

pass=0; fail=0
ok()   { if "$@"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $*"; fi; }
notok(){ if "$@"; then fail=$((fail+1)); echo "FAIL (expected non-zero): $*"; else pass=$((pass+1)); fi; }

# --- defer_overdue <seconds deferred> ---
MAX_DEFER_SECONDS=86400
ok    defer_overdue 90000     # deferred 25h -> force
ok    defer_overdue 86400     # exactly at the limit -> force
notok defer_overdue 3600      # deferred 1h -> wait for idle
notok defer_overdue ""        # unknown age -> never force
notok defer_overdue abc
MAX_DEFER_SECONDS=0
notok defer_overdue 999999    # 0 switches forcing off
MAX_DEFER_SECONDS=86400

# --- write_defer_marker / defer_target / defer_since ---
DEFER_DIR="$TMP/state/deferred"
now=$(date +%s)
UNIT_STARTED="$(date -d "@$((now - 7200))")"          # serve started 2h ago
write_defer_marker alice 0.1.12 t3-serve@alice.service
ok test "$(defer_target "$DEFER_DIR/alice")" = 0.1.12
first=$(defer_since "$DEFER_DIR/alice")
ok test "$first" -ge "$now"
# a later bump while the same serve still runs keeps the first deferral time
printf '0.1.12\nsince=%s\n' "$((now - 3600))" >"$DEFER_DIR/alice"
write_defer_marker alice 0.1.13 t3-serve@alice.service
ok test "$(defer_target "$DEFER_DIR/alice")" = 0.1.13
ok test "$(defer_since "$DEFER_DIR/alice")" = "$((now - 3600))"
# a serve restarted after the old deferral starts the clock again
printf '0.1.12\nsince=%s\n' "$((now - 90000))" >"$DEFER_DIR/alice"
write_defer_marker alice 0.1.13 t3-serve@alice.service
ok test "$(defer_since "$DEFER_DIR/alice")" -ge "$now"
# a marker from before this change (version only) falls back to its mtime
printf '0.1.11\n' >"$DEFER_DIR/bob"; touch -d "@$((now - 5000))" "$DEFER_DIR/bob"
ok test "$(defer_target "$DEFER_DIR/bob")" = 0.1.11
ok test "$(defer_since "$DEFER_DIR/bob")" = "$((now - 5000))"

# --- active_threads_query <db>: top-level threads with a live run ---
db="$TMP/runs.db"
sqlite3 "$db" "CREATE TABLE orchestration_v2_projection_runs(run_id TEXT, thread_id TEXT, status TEXT);
INSERT INTO orchestration_v2_projection_runs VALUES
 ('r1','top-running','running'), ('r2','top-running','queued'),
 ('r3','top-waiting','waiting'), ('r4','top-done','completed'),
 ('r5','thread:subagent:abc','running'), ('r6','mcp:launch:xyz','starting'),
 ('r7','top-failed','failed');"
res="$(active_threads_query "$db" | tr '\n' ' ')"
ok test "$res" = "mcp:launch:xyz top-running top-waiting "
sqlite3 "$TMP/v1only.db" "CREATE TABLE projection_thread_sessions(active_turn_id TEXT, updated_at TEXT);"
ok test -z "$(active_threads_query "$TMP/v1only.db")"   # no v2 table -> nothing, no error

# --- gate_query counts v2 runs as activity ---
sqlite3 "$db" "CREATE TABLE projection_thread_sessions(active_turn_id TEXT, updated_at TEXT NOT NULL);
INSERT INTO projection_thread_sessions VALUES (NULL, '2026-01-01T00:00:00.000Z');"
res="$(gate_query "$db")"; ok test "${res%%|*}" = 3          # three live top-level threads, v1 idle
notok gate_is_safe "${res%%|*}" "${res##*|}"

# --- send_resume <user> <version> <thread...> ---
: >"$CALLS"
send_resume alice 0.1.14 top-running top-waiting >/dev/null
ok grep -q "runuser -u alice -- $T3_LINK thread send --base-dir $T3_HOME_BASE/alice/.t3 top-running" "$CALLS"
ok grep -q "thread send --base-dir $T3_HOME_BASE/alice/.t3 top-waiting" "$CALLS"
ok grep -q "update to 0.1.14" "$CALLS"
: >"$CALLS"
out="$(T3_SEND_FAIL=top-waiting send_resume alice 0.1.14 top-running top-waiting)"
ok grep -q "sent the resume message to 1 of 2" <<<"$out"   # one failure does not stop the rest
: >"$CALLS"
send_resume alice 0.1.14 >/dev/null                          # no threads -> no sends
ok test ! -s "$CALLS"

# --- warm_db <user> reads the DB and its WAL, and tolerates a missing user ---
mkdir -p "$T3_HOME_BASE/alice/.t3/userdata"
head -c 4096 /dev/urandom >"$T3_HOME_BASE/alice/.t3/userdata/statev2.sqlite"
head -c 4096 /dev/urandom >"$T3_HOME_BASE/alice/.t3/userdata/statev2.sqlite-wal"
ok warm_db alice
ok warm_db nobody

# --- backup_user: a consistent copy that includes rows still in the WAL ---
# It copies pages in file order (one sequential read). VACUUM INTO walked the
# b-tree in random order: on the HDD-backed devvm it read about 1.2 MB/s and hit
# its 3600s timeout twice on a 6.5 GB DB (2026-12-06).
db="$T3_HOME_BASE/alice/.t3/userdata/statev2.sqlite"
rm -f "$db" "$db-wal" "$db-shm"
python3 - "$db" <<'PY' &
import sqlite3, sys, time
c = sqlite3.connect(sys.argv[1], isolation_level=None)
c.execute("PRAGMA journal_mode=WAL"); c.execute("PRAGMA wal_autocheckpoint=0")
c.execute("CREATE TABLE t(x)"); c.executemany("INSERT INTO t VALUES (?)", [(i,) for i in range(1000)])
open(sys.argv[1] + ".ready", "w").close()
time.sleep(5)   # stay open so the rows stay in the WAL, not the main file
PY
holder=$!
until [ -e "$db.ready" ]; do sleep 0.1; done
BACKUP_DIR="$TMP/backups"; export BACKUP_DIR; target=0.1.14
out="$(backup_user alice)"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
ok test -s "$out"
ok test "$out" = "$BACKUP_DIR/alice/state-prebump-0.1.14-${out##*-0.1.14-}"
ok test "$(sqlite3 "$out" 'SELECT count(*) FROM t')" = 1000
ok test "$(sqlite3 "$out" 'PRAGMA integrity_check')" = ok
ok test "$(sqlite3 "$out" 'PRAGMA journal_mode')" = delete   # one self-contained file
ok test -z "$(ls -A "$BACKUP_DIR/alice" | grep partial)"   # no temp file left behind

# --- backup_user keeps the newest $T3_PREBUMP_KEEP (2) pre-bump copies ---
# The nightly update takes a 4-6.5 GB copy each run, but t3-backup-state's
# retention runs weekly, so seven copies piled up and filled / (2026-12-10).
a="$BACKUP_DIR/alice"
touch -d "3 days ago" "$a/state-prebump-0.1.12-20261207-040000.sqlite"
touch -d "2 days ago" "$a/state-prebump-vacuum-20261208-030000.sqlite"
touch -d "1 day ago"  "$a/state-prebump-0.1.13-20261209-040000.sqlite"
touch -d "5 days ago" "$a/state-20261205-033751.sqlite.gz"
touch -d "2 days ago" "$a/statev2-manual-0.1.0-20261020-021736.sqlite.gz"
new="$(backup_user alice)"
ok test -s "$new"
ok test -e "$a/state-prebump-0.1.13-20261209-040000.sqlite"     # previous copy kept
notok test -e "$a/state-prebump-vacuum-20261208-030000.sqlite"  # older ones pruned
notok test -e "$a/state-prebump-0.1.12-20261207-040000.sqlite"
ok test -e "$a/state-20261205-033751.sqlite.gz"                  # daily copies untouched
ok test -e "$a/statev2-manual-0.1.0-20261020-021736.sqlite.gz"   # manual copies untouched

echo "PASS=$pass FAIL=$fail"; [ "$fail" -eq 0 ]
