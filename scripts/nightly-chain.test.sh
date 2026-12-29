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
  "get cronjobs -A -o json")
    # LIST_FAIL=<n>: the first n lists time out. LIST_BAD=1: kubectl exits 0
    # with a cut-off answer; LIST_BAD=empty: with no answer at all.
    n=$(($(cat "$WORK_DIR/list_errs" 2>/dev/null || echo 0) + 1)); echo "$n" >"$WORK_DIR/list_errs"
    [ "$n" -le "${LIST_FAIL:-0}" ] && { echo 'Unable to connect to the server: net/http: TLS handshake timeout' >&2; exit 1; }
    case "${LIST_BAD:-}" in
      1) head -c 120 "$CRONJOBS_FILE"; exit 0 ;;
      empty) exit 0 ;;
    esac
    cat "$CRONJOBS_FILE" ;;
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
    echo "$job" >>"$WORK_DIR/created"
    echo "$job $(cat "$WORK_DIR/clock" 2>/dev/null || echo 0)" >>"$WORK_DIR/created_at"
    # how many dumps run at once, as the cluster sees it
    a=$(($(cat "$WORK_DIR/active" 2>/dev/null || echo 0) + 1)); echo "$a" >"$WORK_DIR/active"
    [ "$a" -gt "$(cat "$WORK_DIR/max_active" 2>/dev/null || echo 0)" ] && echo "$a" >"$WORK_DIR/max_active"
    exit 0 ;;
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
    # HOLD_FOR=<unit>: every dump runs until that host step has started.
    if [ -n "${HOLD_FOR:-}" ] && [ ! -e "$WORK_DIR/started-$HOLD_FOR" ] && grep -qx "$5" "$WORK_DIR/created" 2>/dev/null; then
      echo '{"status":{}}'; exit 0
    fi
    # A missing Job: NotFound, or exit 0 with no output under --ignore-not-found,
    # as kubectl does.
    gone() { [[ "$*" == *--ignore-not-found* ]] && exit 0; echo 'Error from server (NotFound): jobs.batch not found' >&2; exit 1; }
    # JOB_SECONDS="<cronjob>:<s> ...": on the fake clock that Job runs s seconds
    # after its create; unlisted Jobs finish at once.
    running() {
      local cj=${1%-chain-*} need at
      need=$(tr ' ' '\n' <<<"${JOB_SECONDS:-}" | awk -F: -v c="$cj" '$1 == c { print $2 }')
      [ -n "$need" ] || return 1
      at=$(awk -v j="$1" '$1 == j { print $2 }' "$WORK_DIR/created_at")
      [ "$(cat "$WORK_DIR/clock")" -lt $((at + need)) ]
    }
    finished() { # the first answer that a Job ended frees its slot
      grep -qx "$1" "$WORK_DIR/finished" 2>/dev/null && return 0
      echo "$1" >>"$WORK_DIR/finished"
      echo $(($(cat "$WORK_DIR/active") - 1)) >"$WORK_DIR/active"
    }
    case "$*" in
      *"${GONE_JOB:-none}"*) gone "$@" ;;
      *) grep -qx "$5" "$WORK_DIR/created" 2>/dev/null || gone "$@" ;;&
      *) running "$5" && { echo '{"status":{}}'; exit 0; } ;;&
      *"${FAIL_JOB:-none}"*) finished "$5"; echo '{"status":{"conditions":[{"type":"Failed","status":"True"}]}}' ;;
      *) finished "$5"; echo '{"status":{"conditions":[{"type":"Complete","status":"True"}]}}' ;;
    esac ;;
  *) exit 1 ;;
esac
STUB
cat >"$WORK/systemctl" <<'STUB'
#!/bin/bash
echo "systemctl $*" >>"$CALLS"
touch "$WORK_DIR/started-${3%.service}"
# SLOW_UNIT=<unit>: that step takes a moment, so a step that does not wait
# for it starts first.
[ "$3" = "${SLOW_UNIT:-none}.service" ] && /bin/sleep 1
echo "systemctl done $3" >>"$CALLS"
[ "$3" = "${FAIL_UNIT:-none}.service" ] && exit 1
exit 0
STUB
cat >"$WORK/curl" <<'STUB'
#!/bin/bash
cat >>"$WORK_METRICS"
exit 0
STUB
# A fake clock, used when $WORK_DIR/clock exists (FAKE_START): date reads it
# and sleep moves it on, so a night of 30 s polls replays in milliseconds.
REAL_DATE=$(command -v date)
cat >"$WORK/date" <<STUB
#!/bin/bash
[ -f "\$WORK_DIR/clock" ] || exec $REAL_DATE "\$@"
exec $REAL_DATE -d "@\$(cat "\$WORK_DIR/clock")" "\$@"
STUB
cat >"$WORK/sleep" <<'STUB'
#!/bin/bash
echo "sleep $*" >>"$CALLS"
[ -f "$WORK_DIR/clock" ] && echo $(($(cat "$WORK_DIR/clock") + ${1%.*})) >"$WORK_DIR/clock"
exit 0
STUB
chmod +x "$WORK/kubectl" "$WORK/systemctl" "$WORK/curl" "$WORK/date" "$WORK/sleep"
SECONDS_FILE=$WORK/state/dump-seconds

run_chain() { # [args...] -> prints the log; leaves $CALLS and $WORK_METRICS
  : >"$CALLS"
  : >"$WORK_METRICS"
  rm -f "$WORK/fails" "$WORK/created" "$WORK/readyz" "$WORK/get_errs" "$WORK/cj_errs" "$WORK/list_errs" \
    "$WORK/clock" "$WORK/created_at" "$WORK/active" "$WORK/max_active" "$WORK/finished" "$WORK"/started-*
  [ -n "${FAKE_START:-}" ] && echo "$FAKE_START" >"$WORK/clock"
  # SEED_SECONDS: last nights' dump durations, "<ns>/<cronjob> <seconds>" lines
  rm -rf "$WORK/state"
  [ -n "${SEED_SECONDS:-}" ] && { mkdir -p "$WORK/state"; printf '%s\n' "$SEED_SECONDS" >"$SECONDS_FILE"; }
  (
    export PATH="$WORK:$PATH" CALLS WORK_METRICS CRONJOBS_FILE WORK_DIR=$WORK
    # The dump poll keeps its default unless a test sets it.
    export NIGHTLY_CHAIN_API_POLL=${NIGHTLY_CHAIN_API_POLL:-0} NIGHTLY_CHAIN_RETRY_DELAY=0 NIGHTLY_CHAIN_LOCK_LIB=/dev/null NIGHTLY_CHAIN_SOURCE_ONLY=1
    export NIGHTLY_CHAIN_DUMP_SECONDS_FILE=$SECONDS_FILE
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
vol=$(tr ' ' '\n' <<<"$steps" | grep -E '^(lvm-pvc-snapshot|daily-backup|t3-state-pull)\.' | tr '\n' ' ')
[ "$vol" = "lvm-pvc-snapshot.service daily-backup.service t3-state-pull.service " ] \
  && ok "volume steps run in order: snapshot, copy, T3 pull" || bad "volume order: [$steps]"
[ "${steps##*nfs-mirror.service }" = "offsite-sync-backup.service " ] \
  && ok "the offsite copy runs last, after nfs-mirror" || bad "host order: [$steps]"
last_dump=$(grep -n 'get job' "$CALLS" | tail -1 | cut -d: -f1)
[ "$last_dump" -lt "$(order 'systemctl start --wait nfs-mirror')" ] && ok "host steps start only after every dump finished" || bad "dumps vs host: $(cat "$CALLS")"
[ "$(order 'lock acquire')" -lt "$(order 'create job')" ] && [ "$(order 'lock release')" -gt "$(order 'offsite-sync-backup')" ] \
  && ok "the kured lock covers the whole night" || bad "lock span: $(cat "$CALLS")"
grep -q 'nightly_chain_last_success_timestamp' "$WORK_METRICS" && ok "a clean night records last success" || bad "success metric: $(cat "$WORK_METRICS")"
grep -q 'nightly_chain_step_ok{step="daily-backup"} 1' "$WORK_METRICS" && grep -q 'nightly_chain_step_seconds{step="t3-state-pull"} ' "$WORK_METRICS" \
  && ok "the volume steps' metrics reach the Pushgateway" || bad "volume metrics: $(cat "$WORK_METRICS")"

# The volume steps run while the dumps do. Here the dumps cannot finish until
# daily-backup has started, so steps that waited for the dumps would end the
# night on a dump timeout.
out=$(NIGHTLY_CHAIN_DOW=3 FAKE_START=1000000 NIGHTLY_CHAIN_DUMP_TIMEOUT=3600 HOLD_FOR=daily-backup run_chain)
! grep -q 'dump timeout' <<<"$out" && [ "$(tail -1 <<<"$out")" = "rc=0" ] \
  && ok "the volume steps run alongside the dumps" || bad "volumes vs dumps: $(grep -E 'dump|step' <<<"$out")"
# The offsite copy sends what the volume steps wrote, so it waits for them.
out=$(NIGHTLY_CHAIN_DOW=3 SLOW_UNIT=t3-state-pull run_chain)
[ "$(order 'systemctl done t3-state-pull')" -lt "$(order 'systemctl start --wait offsite-sync-backup')" ] \
  && ok "the offsite copy waits for the volume steps" || bad "offsite vs volumes: $(cat "$CALLS")"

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
grep -q 'nightly_chain_api_up 0' "$WORK_METRICS" && ok "API down is reported" || bad "api down metric: $(cat "$WORK_METRICS")"

out=$(NIGHTLY_CHAIN_DOW=3 API_SLOW=2 run_chain)
grep -q 'create job -n dbaas postgresql-backup' "$CALLS" && ok "API slow at start: dumps run once it answers" || bad "api slow: no dumps: $out"
[ "$(grep -c 'get --raw /readyz' "$CALLS")" = 3 ] && ok "API slow: checked until ready" || bad "api slow probes: $(grep -c readyz "$CALLS")"
[ "$(tail -1 <<<"$out")" = "rc=0" ] && ok "API slow at start is not a failed night" || bad "api slow rc: $out"
# The Pushgateway keeps the last value pushed, so a night whose API answers
# must push 1, or the 0 of an earlier night stays (2026-12-28 showed 0 after
# a good start, left from 12-27).
grep -q 'nightly_chain_api_up 1' "$WORK_METRICS" && ok "API up is reported" || bad "api up metric: $(cat "$WORK_METRICS")"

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

# A list of the dump CronJobs that fails is a failed night, not a night with
# nothing to dump: before 2026-12-27 a failed `get cronjobs` read as zero
# dumps and the night could still end rc=0. It is tried again like a start.
out=$(NIGHTLY_CHAIN_DOW=3 NIGHTLY_CHAIN_START_TRIES=3 LIST_FAIL=99 run_chain)
[ "$(grep -c 'get cronjobs -A' "$CALLS")" = 3 ] && ok "a failing dump list is tried NIGHTLY_CHAIN_START_TRIES times" || bad "list tries: $(grep -c 'get cronjobs' "$CALLS")"
grep -q 'nightly_chain_dump_list_ok 0' "$WORK_METRICS" && ok "a dump list that never answers is reported" || bad "list metric: $(cat "$WORK_METRICS")"
[ "$(tail -1 <<<"$out")" = "rc=1" ] && ok "a dump list that never answers fails the night" || bad "list rc: $out"
grep -q 'systemctl start --wait nfs-mirror' "$CALLS" && ok "the host steps still run without the dump list" || bad "list host: $(cat "$CALLS")"
out=$(NIGHTLY_CHAIN_DOW=3 LIST_FAIL=1 run_chain)
grep -q 'create job -n dbaas postgresql-backup' "$CALLS" && [ "$(tail -1 <<<"$out")" = "rc=0" ] \
  && ok "a dump list that answers on a retry runs the dumps" || bad "list retry: $out"
[ "$(grep -c 'create job -n ' "$CALLS")" = 2 ] && ok "retry log never becomes a dump" || bad "extra jobs: $(grep 'create job' "$CALLS")"
grep -q 'nightly_chain_dump_list_ok 1' "$WORK_METRICS" && ok "a dump list that answered is reported" || bad "list ok metric: $(cat "$WORK_METRICS")"
for bad_list in 1 empty; do
  out=$(NIGHTLY_CHAIN_DOW=3 NIGHTLY_CHAIN_START_TRIES=2 LIST_BAD=$bad_list run_chain)
  [ "$(tail -1 <<<"$out")" = "rc=1" ] && ! grep -q 'create job' "$CALLS" \
    && ok "a dump list answer that is not whole ($bad_list) fails the night" || bad "list bad $bad_list: $out"
done

# Longest first, from the durations the chain recorded on earlier nights. A
# dump with no record yet goes first: it may be the longest. Dec 25: the main
# Postgres dump started third, at 00:02:20, and ended at 00:51:20.
out=$(NIGHTLY_CHAIN_DOW=7 SEED_SECONDS=$'default/backup-etcd 600\ndbaas/postgresql-backup 3000' run_chain)
starts=$(grep -o 'create job -n [a-z]* [a-z-]*-chain' "$CALLS" | awk '{print $5}' | tr '\n' ' ')
[ "$starts" = "vault-raft-backup-chain postgresql-backup-chain backup-etcd-chain " ] \
  && ok "dumps start longest first, unrecorded ones before them" || bad "start order: [$starts]"

# On the fake clock, one slot: postgresql 300 s, vault 60 s, etcd 60 s, 30 s polls.
# The next dump starts in the poll that sees a slot free, not one poll later.
out=$(NIGHTLY_CHAIN_DOW=7 NIGHTLY_CHAIN_DUMP_PARALLEL=1 NIGHTLY_CHAIN_DUMP_POLL=30 FAKE_START=1000000 \
  JOB_SECONDS="postgresql-backup:300 vault-raft-backup:60 backup-etcd:60" run_chain)
grep -q 'nightly_chain_dump_queue_seconds{step="default/backup-etcd"} 360' "$WORK_METRICS" \
  && ok "a freed slot is filled in the poll that sees it free" || bad "refill: $(grep queue "$WORK_METRICS") $out"
done_line=$(grep -n 'get job -n dbaas postgresql-backup-chain' "$CALLS" | tail -1 | cut -d: -f1)
next_line=$(order 'create job -n vault')
[ -n "$done_line" ] && [ -n "$next_line" ] && ! sed -n "${done_line},${next_line}p" "$CALLS" | grep -q '^sleep' \
  && ok "no poll wait between a dump ending and the next one starting" || bad "refill wait: $(cat "$CALLS")"
grep -q 'nightly_chain_dump_seconds{step="dbaas/postgresql-backup"} 300' "$WORK_METRICS" \
  && ok "each dump's run time is reported" || bad "run time: $(grep dump_seconds "$WORK_METRICS")"
grep -q 'nightly_chain_dump_queue_seconds{step="dbaas/postgresql-backup"} 0' "$WORK_METRICS" \
  && ok "each dump's queue time is reported" || bad "queue time: $(grep queue "$WORK_METRICS")"
grep -q 'nightly_chain_dumps_seconds 420' "$WORK_METRICS" && ok "the whole dump phase time is reported" || bad "phase: $(grep dumps_seconds "$WORK_METRICS")"
grep -q 'dump done: dbaas/postgresql-backup-chain-[0-9]* in 300s, queued 0s' <<<"$out" && ok "the log gives run and queue time" || bad "timing log: $out"
grep -qx 'dbaas/postgresql-backup 300' "$SECONDS_FILE" && grep -qx 'default/backup-etcd 60' "$SECONDS_FILE" \
  && ok "run times are kept for the next night's order" || bad "record: $(cat "$SECONDS_FILE" 2>&1)"

# A finished dump is noticed within the dump poll, 5 s by default: at 30 s,
# the etcd dump that ended at 00:07:38 on 2026-12-28 was seen at 00:08:25.
# The API check stays 30 s apart, so a down API is not asked every 5 s.
out=$(NIGHTLY_CHAIN_DOW=3 NIGHTLY_CHAIN_API_POLL=30 API_SLOW=1 FAKE_START=1000000 \
  JOB_SECONDS="postgresql-backup:7 backup-etcd:7" run_chain)
secs=$(grep -o 'nightly_chain_dump_seconds{step="dbaas/postgresql-backup"} [0-9]*' "$WORK_METRICS" | awk '{print $2}')
[ -n "$secs" ] && [ "$secs" -le 12 ] && ok "a finished dump is noticed within 5 s (7 s dump seen at ${secs}s)" \
  || bad "dump noticed late: ${secs:-none}s $out"
api_wait=$(sed -n "$(order 'get --raw /readyz'),\$p" "$CALLS" | grep -m1 '^sleep')
[ "$api_wait" = "sleep 30" ] && ok "the API check still waits 30 s between tries" || bad "API wait: ${api_wait:-none}"

# The cap holds while slots refill: two slots, three dumps, never three at once.
out=$(NIGHTLY_CHAIN_DOW=7 NIGHTLY_CHAIN_DUMP_PARALLEL=2 NIGHTLY_CHAIN_DUMP_POLL=30 FAKE_START=1000000 \
  JOB_SECONDS="postgresql-backup:300 vault-raft-backup:60 backup-etcd:60" run_chain)
[ "$(cat "$WORK/max_active")" = 2 ] && ok "at most NIGHTLY_CHAIN_DUMP_PARALLEL dumps run at once" || bad "cap: $(cat "$WORK/max_active")"

# A failed dump's time is not a run time: the old record stays, others are kept.
out=$(NIGHTLY_CHAIN_DOW=3 FAIL_JOB=backup-etcd SEED_SECONDS=$'default/backup-etcd 600\nvault/vault-raft-backup 90' run_chain)
grep -qx 'default/backup-etcd 600' "$SECONDS_FILE" && grep -qx 'vault/vault-raft-backup 90' "$SECONDS_FILE" \
  && grep -q '^dbaas/postgresql-backup ' "$SECONDS_FILE" \
  && ok "a failed dump keeps its old run time; dumps not run tonight keep theirs" || bad "record on fail: $(cat "$SECONDS_FILE")"

# The result of each dump, for steps that copy its output: only "complete"
# is safe to copy. A dump past DUMP_TIMEOUT may still be writing.
results=$(
  export PATH="$WORK:$PATH" CALLS WORK_METRICS CRONJOBS_FILE WORK_DIR=$WORK NIGHTLY_CHAIN_DOW=7 FAIL_JOB=backup-etcd
  export NIGHTLY_CHAIN_DUMP_POLL=30 NIGHTLY_CHAIN_DUMP_TIMEOUT=120 JOB_SECONDS="vault-raft-backup:600"
  export NIGHTLY_CHAIN_SOURCE_ONLY=1 NIGHTLY_CHAIN_LOCK_LIB=/dev/null NIGHTLY_CHAIN_DUMP_SECONDS_FILE=$SECONDS_FILE
  : >"$CALLS"; rm -f "$WORK/created" "$WORK/created_at" "$WORK/finished" "$WORK/active"; echo 1000000 >"$WORK/clock"
  . "$HERE/nightly-chain.sh"
  run_dumps >/dev/null
  echo "rc=$? list=$DUMP_LIST_OK"
  for k in "${!DUMP_RESULT[@]}"; do echo "$k ${DUMP_RESULT[$k]}"; done | sort
)
rm -f "$WORK/clock"
[ "$results" = $'rc=1 list=1\ndbaas/postgresql-backup complete\ndefault/backup-etcd failed\nvault/vault-raft-backup timeout' ] \
  && ok "each dump's result is left in DUMP_RESULT" || bad "results: [$results]"

echo
if [ "$fails" -eq 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
