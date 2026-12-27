#!/bin/bash
# Tests for scripts/nightly-chain.sh. kubectl, systemctl and curl are stubs
# that log every call to $CALLS; the kured lock helper is replaced by
# functions driven by $LOCK_RC. No cluster or host access.
# Run: bash scripts/nightly-chain.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }

CALLS=$WORK/calls
WORK_METRICS=$WORK/metrics
CRONJOBS_FILE=$WORK/cronjobs.json
cat >"$CRONJOBS_FILE" <<'JSON'
{"items":[
 {"metadata":{"namespace":"dbaas","name":"postgresql-backup","annotations":{"backup.viktorbarzin.me/nightly-chain":"daily"}}},
 {"metadata":{"namespace":"vault","name":"vault-raft-backup","annotations":{"backup.viktorbarzin.me/nightly-chain":"sunday"}}},
 {"metadata":{"namespace":"headscale","name":"headscale-backup","annotations":{}}},
 {"metadata":{"namespace":"default","name":"backup-etcd","annotations":{"backup.viktorbarzin.me/nightly-chain":"daily"}}}]}
JSON

cat >"$WORK/kubectl" <<'STUB'
#!/bin/bash
echo "kubectl $*" >>"$CALLS"
case "$*" in
  "get --raw /readyz")
    # API_DOWN=1: never ready. API_SLOW=<n>: the first n checks fail, as
    # etcd timing out on the shared HDD did at 00:00 on 2026-12-27.
    [ "${API_DOWN:-0}" = 1 ] && exit 1
    n=$(($(cat "$WORK_DIR/readyz" 2>/dev/null || echo 0) + 1)); echo "$n" >"$WORK_DIR/readyz"
    [ "$n" -le "${API_SLOW:-0}" ] && exit 1
    echo ok ;;
  "get cronjobs -A -o json") cat "$CRONJOBS_FILE" ;;
  create\ job*)
    # create job -n <ns> <job> --from=...; CREATE_FAIL=<cronjob>:<n> fails the
    # first n creates of that CronJob's Job (API unreachable, as 2026-11-12).
    # GHOST=1 makes a failed create still leave the Job behind, as an etcd
    # timeout can after the write landed.
    job=$5
    if [ -n "${CREATE_FAIL:-}" ] && [[ "$job" == "${CREATE_FAIL%%:*}-chain-"* ]]; then
      n=$(($(cat "$WORK_DIR/fails" 2>/dev/null || echo 0) + 1)); echo "$n" >"$WORK_DIR/fails"
      if [ "$n" -le "${CREATE_FAIL##*:}" ]; then
        [ "${GHOST:-0}" = 1 ] && echo "$job" >>"$WORK_DIR/created"
        echo 'Unable to connect to the server: dial tcp 10.0.20.100:6443: i/o timeout' >&2; exit 1
      fi
    fi
    grep -qx "$job" "$WORK_DIR/created" 2>/dev/null && { echo "jobs.batch \"$job\" already exists" >&2; exit 1; }
    echo "$job" >>"$WORK_DIR/created"; exit 0 ;;
  get\ cronjob\ -n*)
    # CJ_ERR=<n>: the first n reads time out, as on the saturated host disk
    # of 2026-12-27.
    n=$(($(cat "$WORK_DIR/cj_errs" 2>/dev/null || echo 0) + 1)); echo "$n" >"$WORK_DIR/cj_errs"
    [ "$n" -le "${CJ_ERR:-0}" ] && { echo 'Unable to connect to the server: net/http: TLS handshake timeout' >&2; exit 1; }
    # lastSuccessfulTime after (GONE_OK=1) or before the dump started
    if [ "${GONE_OK:-0}" = 1 ]; then t=2099-01-01T00:00:00Z; else t=2000-01-01T00:00:00Z; fi
    echo "{\"status\":{\"lastSuccessfulTime\":\"$t\"}}" ;;
  get\ job*)
    # GET_ERR=<cronjob>:<n>: the first n reads of that CronJob's Job time out
    # (2026-12-27 13:44: the API answered slowly while the postgresql dump
    # still ran, and the chain took the error for a Job that was gone).
    if [ -n "${GET_ERR:-}" ] && [[ "$5" == "${GET_ERR%%:*}-chain-"* ]]; then
      n=$(($(cat "$WORK_DIR/get_errs" 2>/dev/null || echo 0) + 1)); echo "$n" >"$WORK_DIR/get_errs"
      [ "$n" -le "${GET_ERR##*:}" ] && { echo 'Unable to connect to the server: dial tcp 10.0.20.100:6443: i/o timeout' >&2; exit 1; }
    fi
    # A missing Job: NotFound, or exit 0 with no output under --ignore-not-found,
    # as kubectl does.
    gone() { [[ "$*" == *--ignore-not-found* ]] && exit 0; echo 'Error from server (NotFound): jobs.batch not found' >&2; exit 1; }
    case "$*" in
      *"${GONE_JOB:-none}"*) gone "$@" ;;
      *) grep -qx "$5" "$WORK_DIR/created" 2>/dev/null || gone "$@" ;;&
      *"${FAIL_JOB:-none}"*) echo '{"status":{"conditions":[{"type":"Failed","status":"True"}]}}' ;;
      *) echo '{"status":{"conditions":[{"type":"Complete","status":"True"}]}}' ;;
    esac ;;
  *) exit 1 ;;
esac
STUB
cat >"$WORK/systemctl" <<'STUB'
#!/bin/bash
echo "systemctl $*" >>"$CALLS"
[ "$3" = "${FAIL_UNIT:-none}.service" ] && exit 1
exit 0
STUB
cat >"$WORK/curl" <<'STUB'
#!/bin/bash
cat >>"$WORK_METRICS"
exit 0
STUB
chmod +x "$WORK/kubectl" "$WORK/systemctl" "$WORK/curl"

run_chain() { # [args...] -> prints the log; leaves $CALLS and $WORK_METRICS
  : >"$CALLS"
  : >"$WORK_METRICS"
  rm -f "$WORK/fails" "$WORK/created" "$WORK/readyz" "$WORK/get_errs" "$WORK/cj_errs"
  (
    export PATH="$WORK:$PATH" CALLS WORK_METRICS CRONJOBS_FILE WORK_DIR=$WORK
    export NIGHTLY_CHAIN_POLL=0 NIGHTLY_CHAIN_RETRY_DELAY=0 NIGHTLY_CHAIN_LOCK_LIB=/dev/null NIGHTLY_CHAIN_SOURCE_ONLY=1
    # shellcheck source=nightly-chain.sh
    . "$HERE/nightly-chain.sh"
    kured_lock_acquire() { echo "lock acquire $1" >>"$CALLS"; return "${LOCK_RC:-0}"; }
    kured_lock_release() { echo "lock release $1" >>"$CALLS"; }
    main "$@"
    echo "rc=$?"
  )
}
order() { grep -n -E "$1" "$CALLS" | head -1 | cut -d: -f1; }

out=$(NIGHTLY_CHAIN_DOW=3 run_chain)
grep -q "create job.*postgresql-backup-chain" "$CALLS" && grep -q "create job.*backup-etcd-chain" "$CALLS" \
  && ok "weekday: the daily dumps run" || bad "weekday dumps: $(cat "$CALLS")"
grep -q "vault-raft-backup" "$CALLS" && bad "weekday ran a Sunday dump" || ok "weekday: the Sunday dump does not run"
grep -q "headscale-backup" "$CALLS" && bad "ran a CronJob without the annotation" || ok "CronJobs without the annotation are left alone"
grep -q "create job -n dbaas postgresql-backup-chain-[0-9]* --from=cronjob/postgresql-backup" "$CALLS" \
  && ok "dump Jobs are created from their CronJob" || bad "create form: $(grep create "$CALLS")"
eq_last=$(tail -1 <<<"$out")
[ "$eq_last" = "rc=0" ] && ok "a clean night exits 0" || bad "clean night: $out"

out=$(NIGHTLY_CHAIN_DOW=7 run_chain)
grep -q "create job -n vault vault-raft-backup-chain" "$CALLS" && ok "Sunday: the Sunday dump runs too" || bad "sunday: $(cat "$CALLS")"

out=$(NIGHTLY_CHAIN_DOW=3 run_chain)
steps=$(grep -o 'systemctl start --wait [a-z0-9.-]*' "$CALLS" | awk '{print $4}' | tr '\n' ' ')
[ "$steps" = "nfs-mirror.service lvm-pvc-snapshot.service daily-backup.service t3-state-pull.service offsite-sync-backup.service " ] \
  && ok "host steps run in dependency order" || bad "host order: [$steps]"
# t3-state-pull writes /mnt/backup/t3-state, so it must finish before
# offsite-sync-backup copies /mnt/backup to the Synology.
[ "$(order 'systemctl start --wait t3-state-pull')" -lt "$(order 'systemctl start --wait offsite-sync-backup')" ] \
  && ok "the T3 snapshot pull runs before the offsite copy" || bad "t3 vs offsite: $(cat "$CALLS")"
last_dump=$(grep -n 'get job' "$CALLS" | tail -1 | cut -d: -f1)
[ "$last_dump" -lt "$(order 'systemctl start --wait nfs-mirror')" ] && ok "host steps start only after every dump finished" || bad "dumps vs host: $(cat "$CALLS")"
[ "$(order 'lock acquire')" -lt "$(order 'create job')" ] && [ "$(order 'lock release')" -gt "$(order 'offsite-sync-backup')" ] \
  && ok "the kured lock covers the whole night" || bad "lock span: $(cat "$CALLS")"
grep -q 'nightly_chain_last_success_timestamp' "$WORK_METRICS" && ok "a clean night records last success" || bad "success metric: $(cat "$WORK_METRICS")"

out=$(NIGHTLY_CHAIN_DOW=3 FAIL_UNIT=lvm-pvc-snapshot run_chain)
grep -q 'systemctl start --wait offsite-sync-backup' "$CALLS" && ok "a failed step does not stop the later ones" || bad "continue after fail: $(cat "$CALLS")"
[ "$(tail -1 <<<"$out")" = "rc=1" ] && ok "a failed step makes the night exit 1" || bad "fail rc: $out"
grep -q 'nightly_chain_step_ok{step="lvm-pvc-snapshot"} 0' "$WORK_METRICS" && ok "the failed step is reported" || bad "step metric: $(cat "$WORK_METRICS")"
grep -q 'nightly_chain_last_success_timestamp' "$WORK_METRICS" && bad "failed night recorded success" || ok "a failed night does not record success"

out=$(NIGHTLY_CHAIN_DOW=3 FAIL_JOB=backup-etcd run_chain)
grep -q 'nightly_chain_step_ok{step="default/backup-etcd"} 0' "$WORK_METRICS" && ok "a failed dump is reported" || bad "dump metric: $(cat "$WORK_METRICS")"
grep -q 'systemctl start --wait nfs-mirror' "$CALLS" && ok "host steps still run after a failed dump" || bad "after dump fail: $(cat "$CALLS")"

out=$(NIGHTLY_CHAIN_DOW=3 LOCK_RC=75 run_chain)
grep -q 'create job' "$CALLS" && grep -q 'systemctl start --wait offsite' "$CALLS" \
  && ok "lock still held after the wait: the night runs anyway" || bad "lock timeout: $(cat "$CALLS")"
grep -q 'nightly_chain_lock_acquired 0' "$WORK_METRICS" && ok "running without the lock is reported" || bad "lock metric: $(cat "$WORK_METRICS")"
grep -q 'lock release' "$CALLS" && bad "released a lock it never took" || ok "no release without the lock"

out=$(NIGHTLY_CHAIN_DOW=3 API_DOWN=1 run_chain)
grep -q 'create job' "$CALLS" && bad "created Jobs with the API down" || ok "API down: no dumps"
grep -q 'systemctl start --wait daily-backup' "$CALLS" && ok "API down: host backups still run" || bad "api down host: $(cat "$CALLS")"
[ "$(tail -1 <<<"$out")" = "rc=1" ] && ok "API down counts as a failed night" || bad "api down rc: $out"

out=$(NIGHTLY_CHAIN_DOW=3 API_SLOW=2 run_chain)
grep -q 'create job -n dbaas postgresql-backup' "$CALLS" && ok "API slow at start: dumps run once it answers" || bad "api slow: no dumps: $out"
[ "$(grep -c 'get --raw /readyz' "$CALLS")" = 3 ] && ok "API slow: checked until ready" || bad "api slow probes: $(grep -c readyz "$CALLS")"
[ "$(tail -1 <<<"$out")" = "rc=0" ] && ok "API slow at start is not a failed night" || bad "api slow rc: $out"

out=$(NIGHTLY_CHAIN_DOW=3 run_chain --only backup-etcd,daily-backup)
grep -q 'postgresql-backup' "$CALLS" && bad "--only ran another dump" || ok "--only limits the dumps"
steps=$(grep -o 'systemctl start --wait [a-z0-9.-]*' "$CALLS" | awk '{print $4}' | tr '\n' ' ')
[ "$steps" = "daily-backup.service " ] && ok "--only limits the host steps" || bad "--only steps: [$steps]"
grep -q 'nightly_chain_last_success_timestamp' "$WORK_METRICS" && bad "--only recorded a full-night success" || ok "--only does not record a full-night success"

# Many backup CronJobs set ttlSecondsAfterFinished: 10, so the Job is deleted
# before the next 30 s poll sees it finish (2026-11-11: mysql, drone-logbook
# and mailserver succeeded and the first live run waited on them for an hour).
# A Job that is gone counts as done when its CronJob's lastSuccessfulTime is
# after the dump started, and as failed otherwise.
out=$(NIGHTLY_CHAIN_DOW=3 GONE_JOB=backup-etcd GONE_OK=1 run_chain)
grep -q 'nightly_chain_step_ok{step="default/backup-etcd"} 1' "$WORK_METRICS" && ok "a Job deleted by its TTL after succeeding counts as done" || bad "gone ok: $(cat "$WORK_METRICS") $out"
out=$(NIGHTLY_CHAIN_DOW=3 GONE_JOB=backup-etcd GONE_OK=0 run_chain)
grep -q 'nightly_chain_step_ok{step="default/backup-etcd"} 0' "$WORK_METRICS" && ok "a Job that vanished without a success counts as failed" || bad "gone failed: $(cat "$WORK_METRICS") $out"

# 2026-11-12: the host lost its route to the API from 00:01:56 to ~00:06 and
# eight dumps were skipped for good, because a failed start was final. A start
# that fails is now retried, NIGHTLY_CHAIN_START_TRIES times in all.
out=$(NIGHTLY_CHAIN_DOW=3 CREATE_FAIL=postgresql-backup:2 run_chain)
[ "$(grep -c 'create job -n dbaas postgresql-backup-chain' "$CALLS")" = 3 ] \
  && ok "a dump that fails to start is tried again until it starts" || bad "retry count: $(grep create "$CALLS")"
grep -q 'nightly_chain_step_ok{step="dbaas/postgresql-backup"} 1' "$WORK_METRICS" \
  && ok "a dump started on a retry is reported done" || bad "retry metric: $(cat "$WORK_METRICS") $out"
[ "$(tail -1 <<<"$out")" = "rc=0" ] && ok "a night saved by a retry exits 0" || bad "retry rc: $out"
grep -q 'dump start failed, retrying' <<<"$out" && ok "a failed start that will be retried is logged" || bad "retry log: $out"

out=$(NIGHTLY_CHAIN_DOW=3 NIGHTLY_CHAIN_START_TRIES=3 CREATE_FAIL=postgresql-backup:99 run_chain)
[ "$(grep -c 'create job -n dbaas postgresql-backup-chain' "$CALLS")" = 3 ] \
  && ok "a start is given up after NIGHTLY_CHAIN_START_TRIES tries" || bad "give up: $(grep create "$CALLS")"
grep -q 'nightly_chain_step_ok{step="dbaas/postgresql-backup"} 0' "$WORK_METRICS" \
  && ok "a dump that never started is reported failed" || bad "never started metric: $(cat "$WORK_METRICS")"
grep -q 'create job -n default backup-etcd-chain' "$CALLS" && grep -q 'systemctl start --wait nfs-mirror' "$CALLS" \
  && ok "the other dumps and the host steps still run" || bad "others after give-up: $(cat "$CALLS")"
[ "$(tail -1 <<<"$out")" = "rc=1" ] && ok "a dump that never started fails the night" || bad "give-up rc: $out"

out=$(NIGHTLY_CHAIN_DOW=3 GHOST=1 CREATE_FAIL=postgresql-backup:1 run_chain)
[ "$(grep -c 'create job -n dbaas postgresql-backup-chain' "$CALLS")" = 1 ] \
  && ok "a create that errored but made the Job is not repeated" || bad "ghost creates: $(grep create "$CALLS")"
grep -q 'nightly_chain_step_ok{step="dbaas/postgresql-backup"} 1' "$WORK_METRICS" \
  && ok "that Job is followed to completion" || bad "ghost metric: $(cat "$WORK_METRICS") $out"

# 2026-12-27 13:44: with the host disk at 100% the API answered slowly, one
# `get job` for the running postgresql dump failed, and the chain took the
# error for a Job that was gone. The CronJob's lastSuccessfulTime was older
# than the dump, so the dump read as failed and nfs-mirror started copying
# /srv/nfs while pg_dump still wrote to it; the dump succeeded 2 min later.
# Only NotFound means gone; any other error means look again next poll.
out=$(NIGHTLY_CHAIN_DOW=3 GET_ERR=postgresql-backup:3 run_chain)
grep -q 'nightly_chain_step_ok{step="dbaas/postgresql-backup"} 1' "$WORK_METRICS" \
  && ok "an API error while reading a running Job is not a failed dump" || bad "get error metric: $(cat "$WORK_METRICS") $out"
# three failed reads and the one that sees Complete, all before nfs-mirror
pg_reads=$(head -n "$(order 'systemctl start --wait nfs-mirror')" "$CALLS" | grep -c 'get job -n dbaas postgresql-backup-chain')
[ "$pg_reads" -ge 4 ] && ok "host steps wait for a dump whose reads failed" || bad "get error vs host: $(cat "$CALLS")"
[ "$(tail -1 <<<"$out")" = "rc=0" ] && ok "API errors while following a dump do not fail the night" || bad "get error rc: $out"

# The same rule for the CronJob read that judges a Job deleted by its TTL.
out=$(NIGHTLY_CHAIN_DOW=3 GONE_JOB=backup-etcd GONE_OK=1 CJ_ERR=2 run_chain)
grep -q 'nightly_chain_step_ok{step="default/backup-etcd"} 1' "$WORK_METRICS" \
  && ok "an API error while reading the CronJob is not a failed dump" || bad "cj error metric: $(cat "$WORK_METRICS") $out"

# And for the check after a failed create: on the last try an error there
# cannot tell whether the Job exists, so the chain follows it instead of
# reporting a start that may have happened as never started.
out=$(NIGHTLY_CHAIN_DOW=3 NIGHTLY_CHAIN_START_TRIES=1 GHOST=1 CREATE_FAIL=postgresql-backup:1 GET_ERR=postgresql-backup:1 run_chain)
grep -q 'nightly_chain_step_ok{step="dbaas/postgresql-backup"} 1' "$WORK_METRICS" \
  && ok "an API error after a failed create on the last try follows the Job" || bad "start check error: $(cat "$WORK_METRICS") $out"

echo
if [ "$fails" -eq 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
