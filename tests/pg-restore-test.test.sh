#!/usr/bin/env bash
# Checks the pure helpers of stacks/dbaas/modules/dbaas/files/pg-restore-test.sh
# (CronJob pg-restore-test): the weekly/monthly mode, the marker verdict after
# a restore, the marker step's wait for the archiver (against a fake psql),
# and how a failed step or a passing check is pushed. The copy check is
# tests/pg-backup-check.test.py; the restore itself runs only against the
# cluster (docs/runbooks/restore-postgresql.md). Needs bash.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source-path=SCRIPTDIR/..
# shellcheck source=stacks/dbaas/modules/dbaas/files/pg-restore-test.sh
. "$HERE/stacks/dbaas/modules/dbaas/files/pg-restore-test.sh"
FAILS=0
expect() { # name want got
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: want '$2', got '$3'"; FAILS=$((FAILS + 1)); fi
}

expect "day 1: full restore" full "$(mode_for 1)"
expect "day 7: full restore" full "$(mode_for 7)"
expect "day 8: check" check "$(mode_for 8)"
expect "day 31: check" check "$(mode_for 31)"

t=1798270000
verdict() { check_markers "$@" >/dev/null && echo pass || echo fail; }
expect "marker 20 min before, none after" pass "$(verdict $t $((t - 1200)) 0)"
expect "last week's marker, none after" pass "$(verdict $t $((t - 6 * 86400)) 0)"
expect "a marker after the target: overshot" fail "$(verdict $t $((t - 1200)) 1)"
expect "no marker at all" fail "$(verdict $t "" 0)"

# The marker step: the archiver reaches the marker's segment, or it does not
# within ARCHIVE_WAIT and the step records a failure the main container sees.
export MARKER_DIR ARCHIVED FAIL_INSERT
MARKER_DIR=$(mktemp -d)
marker_rc() { # archived-answer
  ARCHIVED=$1 PATH="$HERE/tests/pg-restore-test:$PATH" ARCHIVE_WAIT=5 \
    bash "$HERE/stacks/dbaas/modules/dbaas/files/pg-restore-test.sh" marker 2>/dev/null
  cat "$MARKER_DIR/rc"
}
expect "segment archived: step passes" 0 "$(marker_rc t)"
expect "segment archived: marker and segment recorded" "1798270000|00000001000000000000002A" "$(cat "$MARKER_DIR/marker")"
expect "insert refused: step fails" 1 "$(FAIL_INSERT=1 marker_rc t)"
expect "segment never archived: step fails" 1 "$(marker_rc f)"
expect "segment never archived: the log names it" 1 "$(grep -c 'segment 00000001000000000000002A not archived after 5s' "$MARKER_DIR/log")"

# A run that fails half-way (2026-12-27: the CNPG webhook refused the
# Cluster) must still push pg_restore_test_success 0, or PGRestoreTestFailed
# never fires.
# Run the file as the CronJob does (bash <file>): a trap that reads main's
# locals passes when main runs in a subshell of this one, and failed live.
export PUSHED PUSH_URL MODE
PUSHED=$(mktemp)
PUSH_URL=$(mktemp)
set +e # sourcing the script turned errexit on in this shell
run_main() {
  PATH="$HERE/tests/pg-restore-test:$PATH" RCLONE_IMAGE=rclone READY_TIMEOUT=0 \
    bash "$HERE/stacks/dbaas/modules/dbaas/files/pg-restore-test.sh" 2>&1
}
echo 0 >"$MARKER_DIR/rc"
echo 0 >"$MARKER_DIR/check.rc"
echo 1798276740 >"$MARKER_DIR/target"
echo "12:00:00 copy PASS" >"$MARKER_DIR/check.log"
MODE=full run_main >/dev/null
expect "failed restore exits non-zero" 1 "$?"
expect "failed restore pushes success 0" "pg_restore_test_success 0" "$(grep "^pg_restore_test_success " "$PUSHED" 2>/dev/null)"
expect "failed restore pushes its target" "pg_restore_test_target_timestamp 1798276740" "$(grep target "$PUSHED" 2>/dev/null)"
expect "failed restore pushes to the full group" 1 "$(grep -c '/metrics/job/pg-restore-test/mode/full$' "$PUSH_URL")"

: >"$PUSHED"
MODE=check run_main >/dev/null
expect "passing check exits 0" 0 "$?"
expect "passing check pushes success 1" "pg_restore_test_success 1" "$(grep "^pg_restore_test_success " "$PUSHED")"
expect "passing check pushes its success time" 1 "$(grep -c last_success_timestamp "$PUSHED")"
expect "passing check pushes to the check group" 1 "$(grep -c '/metrics/job/pg-restore-test/mode/check$' "$PUSH_URL")"

: >"$PUSHED"
echo 1 >"$MARKER_DIR/check.rc"
echo "12:00:00 FAIL: WAL segment 0000001B0000006400000090 is missing" >"$MARKER_DIR/check.log"
out=$(MODE=full run_main)
expect "failed check fails the run before any restore" 1 "$(grep -c 'copy check failed: .*0000001B0000006400000090' <<<"$out")"
expect "failed check pushes success 0" "pg_restore_test_success 0" "$(grep "^pg_restore_test_success " "$PUSHED")"

: >"$PUSHED"
echo 0 >"$MARKER_DIR/check.rc"
echo 1 >"$MARKER_DIR/rc"
expect "failed marker step fails the run" 1 "$(MODE=check run_main | grep -c 'marker step failed')"
expect "failed marker step pushes success 0" "pg_restore_test_success 0" "$(grep "^pg_restore_test_success " "$PUSHED" 2>/dev/null)"
rm -rf "$PUSHED" "$PUSH_URL" "$MARKER_DIR"

if [ "$FAILS" -ne 0 ]; then echo "$FAILS failed"; exit 1; fi
echo "PASS: pg-restore-test helpers"
