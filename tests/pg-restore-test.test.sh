#!/usr/bin/env bash
# Checks the pure helpers of stacks/dbaas/modules/dbaas/files/pg-restore-test.sh
# (CronJob pg-restore-test): the recovery target taken from the Pushgateway's
# garage-backup group, the marker verdict after a restore, and the marker
# step's wait for the archiver (against a fake psql). The restore
# itself runs only against the cluster (docs/runbooks/restore-postgresql.md).
# Needs bash and jq.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source-path=SCRIPTDIR/..
# shellcheck source=stacks/dbaas/modules/dbaas/files/pg-restore-test.sh
. "$HERE/stacks/dbaas/modules/dbaas/files/pg-restore-test.sh"
FAILS=0
expect() { # name want got
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: want '$2', got '$3'"; FAILS=$((FAILS + 1)); fi
}

# The shape the Pushgateway answers on /api/v1/metrics (sampled 2026-12-26).
pgw='{"status":"success","data":[
 {"labels":{"job":"mysql-backup"},"backup_last_success_timestamp":{"metrics":[{"labels":{"job":"mysql-backup"},"value":"1.7e+09"}]}},
 {"labels":{"job":"garage-backup"},
  "backup_last_success_timestamp":{"time_stamp":"2026-12-26T10:48:05Z","type":"UNTYPED","metrics":[{"labels":{"instance":"","job":"garage-backup"},"value":"1.798282085e+09"}]},
  "garage_backup_duration_seconds":{"metrics":[{"labels":{"instance":"","job":"garage-backup"},"value":"3545"}]}}]}'
expect "target is 30 min before the run started" "$((1798282085 - 3545 - 1800))" "$(target_from_pushgateway "$pgw")"
expect "no garage-backup group: no target" "" "$(target_from_pushgateway '{"data":[{"labels":{"job":"x"}}]}')"
expect "no success pushed yet: no target" "" "$(target_from_pushgateway '{"data":[{"labels":{"job":"garage-backup"},"garage_backup_duration_seconds":{"metrics":[{"value":"5"}]}}]}')"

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
export PUSHED PGW="$pgw"
PUSHED=$(mktemp)
set +e # sourcing the script turned errexit on in this shell
run_main() {
  PATH="$HERE/tests/pg-restore-test:$PATH" RCLONE_IMAGE=rclone READY_TIMEOUT=0 \
    bash "$HERE/stacks/dbaas/modules/dbaas/files/pg-restore-test.sh" 2>&1
}
echo 0 >"$MARKER_DIR/rc"
run_main >/dev/null
expect "failed run exits non-zero" 1 "$?"
expect "failed run pushes success 0" "pg_restore_test_success 0" "$(grep success "$PUSHED" 2>/dev/null)"
expect "failed run pushes its target" "pg_restore_test_target_timestamp $((1798282085 - 3545 - 1800))" "$(grep target "$PUSHED" 2>/dev/null)"
: >"$PUSHED"
echo 1 >"$MARKER_DIR/rc"
expect "failed marker step fails the run before any restore" 1 "$(run_main | grep -c 'marker step failed')"
expect "failed marker step pushes success 0" "pg_restore_test_success 0" "$(grep success "$PUSHED" 2>/dev/null)"
rm -rf "$PUSHED" "$MARKER_DIR"

if [ "$FAILS" -ne 0 ]; then echo "$FAILS failed"; exit 1; fi
echo "PASS: pg-restore-test helpers"
