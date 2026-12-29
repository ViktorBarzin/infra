#!/usr/bin/env bash
# Checks the pure helpers of stacks/dbaas/modules/dbaas/files/pg-restore-test.sh
# (CronJob pg-restore-test): the recovery target taken from the Pushgateway's
# garage-backup group, and the marker verdict after a restore. The restore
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
expect "marker 64 min before" pass "$(verdict $t $((t - 3840)) 0)"
expect "marker 2 h before: stopped early" fail "$(verdict $t $((t - 7200)) 0)"
expect "a marker after the target: overshot" fail "$(verdict $t $((t - 1200)) 1)"
expect "no marker at all" fail "$(verdict $t "" 0)"

# A run that fails half-way (2026-12-27: the CNPG webhook refused the
# Cluster) must still push pg_restore_test_success 0, or PGRestoreTestFailed
# never fires.
# Run the file as the CronJob does (bash <file>): a trap that reads main's
# locals passes when main runs in a subshell of this one, and failed live.
export PUSHED PGW="$pgw"
PUSHED=$(mktemp)
set +e # sourcing the script turned errexit on in this shell
PATH="$HERE/tests/pg-restore-test:$PATH" RCLONE_IMAGE=rclone READY_TIMEOUT=0 \
  bash "$HERE/stacks/dbaas/modules/dbaas/files/pg-restore-test.sh" >/dev/null 2>&1
expect "failed run exits non-zero" 1 "$?"
expect "failed run pushes success 0" "pg_restore_test_success 0" "$(grep success "$PUSHED" 2>/dev/null)"
expect "failed run pushes its target" "pg_restore_test_target_timestamp $((1798282085 - 3545 - 1800))" "$(grep target "$PUSHED" 2>/dev/null)"
rm -f "$PUSHED"

if [ "$FAILS" -ne 0 ]; then echo "$FAILS failed"; exit 1; fi
echo "PASS: pg-restore-test helpers"
