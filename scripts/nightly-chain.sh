#!/usr/bin/env bash
# nightly-chain — run the night's backups in dependency order instead of at
# hand-staggered times.
#
# Deploy to PVE host at /usr/local/bin/nightly-chain (scripts/ci/pve-scripts-sync.sh).
# Schedule: daily 00:00 UTC via nightly-chain.timer. The six host backup
# timers are disabled; this is the only thing that starts them.
#
# Order, and why:
#   0. Take kured's node lock (scripts/kured-lock.sh) as "pve-nightly-chain",
#      waiting up to 2 h. While the chain holds it, kured does not reboot a
#      node and the weekly k8s-version-upgrade chain does not drain one, so no
#      drain overlaps the night's disk-heavy work (2026-11-02: drains during
#      nfs-mirror saturated the host's IO and leaked Proxmox CSI slots). If the
#      lock is still busy after the wait, the night runs anyway and reports it:
#      backups matter more than the overlap.
#   0. Wait for the cluster API: /readyz every API_POLL seconds, API_TRIES
#      times (20 min). Still not ready: skip the dumps, run the host steps.
#   1. DB and app dumps: every CronJob annotated
#      backup.viktorbarzin.me/nightly-chain=daily (and =sunday on Sundays),
#      started with `kubectl create job --from=cronjob/...`, at most
#      DUMP_PARALLEL at a time, longest runs first, each Job checked every
#      DUMP_POLL seconds. The CronJobs themselves are suspended; a Job
#      created from a CronJob still updates its lastSuccessfulTime
#      (kubernetes pkg/controller/cronjob/cronjob_controllerv2.go, checked for
#      v1.35), so the *BackupStale alerts keep working. Most dumps land on
#      /srv/nfs, so they must finish before step 2 copies it.
#      A dump whose Job cannot be created is tried again every
#      NIGHTLY_CHAIN_RETRY_DELAY seconds, NIGHTLY_CHAIN_START_TRIES times in
#      all, while the other dumps go on (2026-11-12: the host lost its route
#      to the API from 00:01:56 to about 00:06 and eight dumps were skipped
#      for the night). A create that errors after the Job was written is
#      noticed by the retry, which finds the Job and follows it.
#      Following a dump, only NotFound means its Job is gone (kget). A timeout
#      or other API error means "look again next poll", bounded by
#      DUMP_TIMEOUT (2026-12-27: with the host disk at 100% one slow
#      `get job` read as gone, the running postgresql dump was judged failed,
#      and nfs-mirror started copying /srv/nfs while it still wrote).
#   1b. Alongside the dumps, one after the other (start_volume_steps):
#      lvm-pvc-snapshot    thin snapshots of the Proxmox CSI PVCs
#      daily-backup        copies from those snapshots to sda
#      t3-state-pull       the devvm's nightly T3 snapshots to sda (2026-11-11)
#      They read LVM snapshots and the devvm, not /srv/nfs, so they need
#      nothing from the dumps. Until 2026-12-29 they ran after nfs-mirror and
#      added about 6.5 min to a night whose dumps take about 7.5.
#   2. nfs-mirror          /srv/nfs -> /mnt/backup, including tonight's dumps
#      On quiet incremental nights send completed trees to Synology while
#      the volume steps finish. Join before the final acknowledgement.
#   3. Wait for the volume steps.
#   4. offsite-sync-backup sda + immich to the Synology, after 1b-2 wrote sda
#   devvm-home-backup was step 5 until 2026-11-12: the devvm is disposable now
#   (docs/plans/2026-11-11-disposable-devvm.md) and the second rebuild drill
#   passed with nothing lost, so a file copy of /home is no longer kept. Its
#   script and units still ship, disabled, and its last copies stay on sda.
#   Each host step is its own systemd unit with its own IO class, timeout and
#   metrics; this script only starts it and waits. A failed step is reported
#   and the chain carries on, because the later steps do not lose anything by
#   running on yesterday's copy of an earlier one.
#   5. Release the lock.
#
# If the cluster API does not answer, the dumps cannot run, but the host
# steps still do: they are the recovery copies for exactly that situation.
#
# Testing: `nightly-chain --only backup-etcd,t3-state-pull` runs just
# those (no lock, no full-night success metric). Tests: scripts/nightly-chain.test.sh.
set -uo pipefail

HOLDER=pve-nightly-chain
LOCK_TTL=${NIGHTLY_CHAIN_LOCK_TTL:-28800}      # 8 h, longer than a slow night
LOCK_WAIT=${NIGHTLY_CHAIN_LOCK_WAIT:-7200}     # 2 h
DUMP_PARALLEL=${NIGHTLY_CHAIN_DUMP_PARALLEL:-3}
DUMP_TIMEOUT=${NIGHTLY_CHAIN_DUMP_TIMEOUT:-7200}
API_POLL=${NIGHTLY_CHAIN_API_POLL:-30}
API_TRIES=${NIGHTLY_CHAIN_API_TRIES:-41}       # 41 checks API_POLL apart: 20 min
# At 30 s a finished dump waited up to 30 s to be seen and its slot to free
# (2026-12-28: the etcd dump ended 00:07:38 and was seen 00:08:25). A pass
# reads at most DUMP_PARALLEL Jobs, so 5 s is under 1 request a second.
DUMP_POLL=${NIGHTLY_CHAIN_DUMP_POLL:-5}
START_TRIES=${NIGHTLY_CHAIN_START_TRIES:-5}
RETRY_DELAY=${NIGHTLY_CHAIN_RETRY_DELAY:-180}   # 5 tries cover ~12 min of no API
ANNOTATION=backup.viktorbarzin.me/nightly-chain
# Run alongside the dumps, in this order (lvm-pvc-snapshot makes what
# daily-backup copies); nfs-mirror and offsite-sync-backup follow the dumps.
VOLUME_STEPS=(lvm-pvc-snapshot daily-backup t3-state-pull)
PUSHGATEWAY="${NIGHTLY_CHAIN_PUSHGATEWAY:-http://10.0.20.100:30091}"
PUSHGATEWAY_JOB=nightly-chain
LOCK_LIB=${NIGHTLY_CHAIN_LOCK_LIB:-/usr/local/bin/kured-lock}
KUBECTL=${KUBECTL:-kubectl}
# systemd gives the service no HOME, so kubectl would find no config.
KUBECONFIG="${KUBECONFIG:-/root/.kube/config}"
export KUBECONFIG

# shellcheck source=kured-lock.sh
[ -r "$LOCK_LIB" ] && . "$LOCK_LIB"

log() { echo "$(date -u +%H:%M:%S) $*"; }

METRICS=""
metric() { METRICS+="$*"$'\n'; }
push() {
  printf '%s' "$METRICS" | curl -s --connect-timeout 5 --max-time 10 --data-binary @- \
    "${PUSHGATEWAY}/metrics/job/${PUSHGATEWAY_JOB}" >/dev/null 2>&1 || true
  METRICS=""
}

# wanted <name> -> true when --only is unset or names it
ONLY=""
wanted() { [ -z "$ONLY" ] || [[ ",$ONLY," == *",$1,"* ]]; }

# dump_list -> "<ns> <cronjob>" lines for tonight; non-zero when the API
# errors or its answer is not one whole CronJob list. An empty or cut-off
# answer must not read as "no dumps tonight".
dump_list() {
  local dow=${NIGHTLY_CHAIN_DOW:-$(date -u +%u)}
  $KUBECTL get cronjobs -A -o json | jq -rn --arg a "$ANNOTATION" --arg sun "$([ "$dow" = 7 ] && echo 1)" '
    input
    | if (.items | type) == "array" then .items[] else error("no CronJob list") end
    | (.metadata.annotations[$a] // "") as $when
    | select($when == "daily" or ($when == "sunday" and $sun == "1"))
    | "\(.metadata.namespace) \(.metadata.name)"'
}

# list_dumps -> dump_list, tried START_TRIES times RETRY_DELAY apart, as a
# failed start is: /readyz answering once does not mean the next read will.
list_dumps() {
  local try out
  for ((try = 1; ; try++)); do
    out=$(dump_list) && [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
    [ "$try" -ge "$START_TRIES" ] && return 1
    log "dump list failed, retrying in ${RETRY_DELAY}s ($try/${START_TRIES})" >&2
    sleep "$RETRY_DELAY"
  done
}

# Each dump's last run time, "<ns>/<cronjob> <seconds>" per line, written by
# run_dumps and read the next night to start the longest dumps first.
DUMP_SECONDS_FILE=${NIGHTLY_CHAIN_DUMP_SECONDS_FILE:-/var/lib/nightly-chain/dump-seconds}

# dump_order < "<ns> <cronjob>" lines -> the same lines, longest recorded run
# first. A dump with no record goes before them all, since it may be the
# longest; ties keep the list's order.
dump_order() {
  awk 'NR == FNR { s[$1] = $2; next }
       NF { k = $1 "/" $2; print (k in s ? s[k] : 999999999), FNR, $0 }' \
    <(cat "$DUMP_SECONDS_FILE" 2>/dev/null; echo) - \
    | sort -k1,1nr -k2,2n | cut -d' ' -f3-
}

# dump_seconds_save <"<ns>/<cronjob> <seconds>" lines> -> merges them into
# DUMP_SECONDS_FILE; dumps not run tonight keep their record. A failed write
# costs only tomorrow's order, so it is logged, not a failed night.
dump_seconds_save() {
  local tmp=""
  [ -n "$1" ] || return 0
  if mkdir -p "$(dirname "$DUMP_SECONDS_FILE")" && tmp=$(mktemp "$DUMP_SECONDS_FILE.XXXXXX") \
    && awk 'NR == FNR { s[$1] = $2; next } NF && !($1 in s) { print } END { for (k in s) print k, s[k] }' \
      <(printf '%s' "$1") <(cat "$DUMP_SECONDS_FILE" 2>/dev/null) | sort >"$tmp" \
    && mv "$tmp" "$DUMP_SECONDS_FILE"; then
    return 0
  fi
  [ -n "$tmp" ] && rm -f "$tmp"
  log "could not record dump run times in $DUMP_SECONDS_FILE; tomorrow's order uses the old record"
  return 1
}

# kget <args...> -> prints the object's JSON and returns 0; returns 1 with no
# output when the object does not exist (NotFound); 2 on any other error.
# Only NotFound means gone. A timeout or other API error says nothing about
# the object (2026-12-27 13:44: with the host disk at 100% one `get job` for
# the running postgresql dump failed, the chain took it for a Job that was
# gone and judged the dump failed, and nfs-mirror started copying /srv/nfs
# while pg_dump still wrote to it).
kget() {
  local out
  out=$($KUBECTL get "$@" --ignore-not-found -o json 2>/dev/null) || return 2
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# job_state <ns> <job> <cronjob> <started-epoch> -> complete | failed | running
# Many backup CronJobs set ttlSecondsAfterFinished: 10, so a finished Job is
# often deleted before the next poll sees it (2026-11-11: mysql, drone-logbook
# and mailserver succeeded, and the first live run waited on them for an hour
# because a missing Job read as running). A Job that is gone counts as
# complete when its CronJob's lastSuccessfulTime is at or after the dump
# started, which a Job created from the CronJob updates, and as failed
# otherwise. An API error on either read is "running": look again next poll,
# and DUMP_TIMEOUT still bounds the wait.
job_state() {
  local ns=$1 job=$2 cj=$3 started=$4 json last rc=0
  json=$(kget job -n "$ns" "$job") || rc=$?
  if [ "$rc" = 0 ]; then
    jq -r '
      [.status.conditions[]? | select(.status == "True") | .type] as $c
      | if ($c | index("Complete")) then "complete"
        elif ($c | index("Failed")) then "failed"
        else "running" end' <<<"$json" 2>/dev/null || echo running
    return 0
  fi
  [ "$rc" = 1 ] || { echo running; return 0; }
  rc=0
  json=$(kget cronjob -n "$ns" "$cj") || rc=$?
  case "$rc" in
    1) echo failed; return 0 ;;    # Job and CronJob both gone: nothing ran it to success
    2) echo running; return 0 ;;
  esac
  last=$(jq -r '.status.lastSuccessfulTime // "" | if . == "" then 0 else fromdateiso8601 end' <<<"$json" 2>/dev/null) || last=""
  if [ -z "$last" ]; then
    echo running   # unreadable answer: look again next poll
  elif [ "$last" -ge "$started" ]; then
    echo complete
  else
    echo failed
  fi
}

# start_dump <ns> <cronjob> <job> -> 0 when the Job exists afterwards, 1 when
# it does not, 2 when the API cannot tell. A create can fail after the API
# wrote the Job (an etcd timeout), and a retry then gets AlreadyExists, so a
# failed create checks for the Job.
start_dump() {
  $KUBECTL create job -n "$1" "$3" --from=cronjob/"$2" >/dev/null && return 0
  kget job -n "$1" "$3" >/dev/null
}

# run_dumps -> 0 when every dump completed. Leaves each dump's result in
# DUMP_RESULT["<ns>/<cronjob>"]: complete, failed, timeout (its Job may still
# be writing) or unstarted; only complete output is safe to copy. With no
# dump list, DUMP_LIST_OK is 0 and every dump is unknown.
# Each pass first settles the dumps that ended, then fills the freed slots
# from the queue, longest first, and only then waits DUMP_POLL seconds.
declare -A DUMP_RESULT=()
DUMP_LIST_OK=0
run_dumps() {
  local queue=() next=() running=() started=() still=() still_started=() ns cj job state i rc=0
  local stamp t0 now secs tries due entry start_rc list ran=""
  DUMP_RESULT=()
  DUMP_LIST_OK=0
  t0=$(date +%s)
  stamp=$(date -u +%Y%m%d%H%M)
  if ! list=$(list_dumps); then
    log "dumps: FAILED to list the dump CronJobs after ${START_TRIES} tries; no dump runs tonight"
    metric "nightly_chain_dump_list_ok 0"
    return 1
  fi
  DUMP_LIST_OK=1
  metric "nightly_chain_dump_list_ok 1"
  while read -r ns cj; do
    [ -n "$ns" ] || continue
    wanted "$cj" || continue
    queue+=("$ns $cj 0 0")   # namespace, CronJob, failed starts, next try (epoch)
  done < <(dump_order <<<"$list")
  log "dumps: ${#queue[@]} tonight, ${DUMP_PARALLEL} at a time"
  while [ "${#queue[@]}" -gt 0 ] || [ "${#running[@]}" -gt 0 ]; do
    still=()
    still_started=()
    for i in "${!running[@]}"; do
      read -r ns cj job <<<"${running[$i]}"
      state=$(job_state "$ns" "$job" "$cj" "${started[$i]}")
      secs=$(($(date +%s) - ${started[$i]}))
      if [ "$state" = running ] && [ "$secs" -ge "$DUMP_TIMEOUT" ]; then
        state=timeout
      fi
      if [ "$state" = running ]; then
        still+=("${running[$i]}")
        still_started+=("${started[$i]}")
        continue
      fi
      DUMP_RESULT["$ns/$cj"]=$state
      metric "nightly_chain_dump_seconds{step=\"$ns/$cj\"} $secs"
      if [ "$state" = complete ]; then
        log "dump done: $ns/$job in ${secs}s, queued $((${started[$i]} - t0))s"
        metric "nightly_chain_step_ok{step=\"$ns/$cj\"} 1"
      else
        log "dump $state: $ns/$job after ${secs}s"
        metric "nightly_chain_step_ok{step=\"$ns/$cj\"} 0"
        rc=1
      fi
      # A failed run's time says nothing about the next run's; a timeout's does.
      [ "$state" = failed ] || ran+="$ns/$cj $secs"$'\n'
    done
    running=("${still[@]}")
    started=("${still_started[@]}")
    now=$(date +%s)
    next=()
    for entry in "${queue[@]}"; do
      read -r ns cj tries due <<<"$entry"
      if [ "${#running[@]}" -ge "$DUMP_PARALLEL" ] || [ "$due" -gt "$now" ]; then
        next+=("$entry")
        continue
      fi
      job="${cj}-chain-${stamp}"
      start_rc=0
      start_dump "$ns" "$cj" "$job" || start_rc=$?
      now=$(date +%s)
      if [ "$start_rc" = 0 ]; then
        log "dump started: $ns/$job"
      elif [ $((tries + 1)) -lt "$START_TRIES" ]; then
        log "dump start failed, retrying in ${RETRY_DELAY}s ($((tries + 1))/${START_TRIES}): $ns/$cj"
        next+=("$ns $cj $((tries + 1)) $((now + RETRY_DELAY))")
        continue
      elif [ "$start_rc" = 2 ]; then
        # Last try, and the API could not say whether the Job exists. Follow
        # it: job_state reports it failed if it never ran.
        log "dump start unclear after ${START_TRIES} tries, following it: $ns/$job"
      else
        log "dump FAILED to start after ${START_TRIES} tries: $ns/$cj"
        metric "nightly_chain_step_ok{step=\"$ns/$cj\"} 0"
        DUMP_RESULT["$ns/$cj"]=unstarted
        rc=1
        continue
      fi
      running+=("$ns $cj $job")
      started+=("$now")
      metric "nightly_chain_dump_queue_seconds{step=\"$ns/$cj\"} $((now - t0))"
    done
    queue=("${next[@]}")
    if [ "${#running[@]}" -gt 0 ] || [ "${#queue[@]}" -gt 0 ]; then
      sleep "$DUMP_POLL"
    fi
  done
  metric "nightly_chain_dumps_seconds $(($(date +%s) - t0))"
  dump_seconds_save "$ran"
  return "$rc"
}

# A read from sda can overlap the volume writes. Keep the existing serial
# path for a partial run, lock loss, high host IO pressure, and full passes.
quiet_io() {
  awk '/^full avg10=[0-9.]+ / {split($2,a,"="); quiet=a[2]+0 < 0.5} END {exit !quiet}' \
    "${NIGHTLY_CHAIN_IO:-/proc/pressure/io}"
}

# Whether this week's pvc-data dir existed before daily-backup could make
# it: the first night of a week sends no batch. Read at the chain's start,
# since daily-backup now runs alongside the dumps.
WEEK_DIR_AT_START=0
week_dir_at_start() {
  [ -d "${NIGHTLY_CHAIN_ROOT:-/mnt/backup}/pvc-data/$(date +%Y-%W)" ] && WEEK_DIR_AT_START=1
  return 0
}

can_batch() {
  local root=${NIGHTLY_CHAIN_ROOT:-/mnt/backup} result
  [[ ${NIGHTLY_CHAIN_OVERLAP:-1} == 1 && -z $ONLY && $1 == 1 && $2 == 0 && $DUMP_LIST_OK == 1 ]] || return 1
  local day=${NIGHTLY_CHAIN_DAY:-$(date +%d)}
  [[ ${NIGHTLY_CHAIN_DOW:-$(date +%u)} != 7 ]] && (( 10#$day > 7 )) || return 1
  [[ $WEEK_DIR_AT_START == 1 && ! -e "$root/.force-full-sync" ]] || return 1
  for result in "${DUMP_RESULT[@]}"; do [[ $result == complete ]] || return 1; done
  quiet_io
}

# run_step <unit> -> runs one host step and records it; 0 when it succeeded
run_step() {
  local u=$1 start rc=0
  start=$(date +%s)
  log "step start: $u"
  if systemctl start --wait "$u.service"; then
    log "step done: $u"
    metric "nightly_chain_step_ok{step=\"$u\"} 1"
  else
    log "step FAILED: $u"
    metric "nightly_chain_step_ok{step=\"$u\"} 0"
    rc=1
  fi
  metric "nightly_chain_step_seconds{step=\"$u\"} $(($(date +%s) - start))"
  return "$rc"
}

# run_steps <unit...> -> runs the wanted ones in order; 0 when all succeeded
run_steps() {
  local u rc=0
  for u in "$@"; do
    wanted "$u" || continue
    run_step "$u" || rc=1
  done
  return "$rc"
}

# start_volume_steps -> starts VOLUME_STEPS in the background, one after the
# other, while the dumps run. They read the LVM snapshots and the devvm, not
# /srv/nfs, so they need nothing from the dumps. The background shell keeps
# its own metrics and hands them over in a file that join_volume_steps reads.
VOLUME_PID=""
VOLUME_METRICS=""
start_volume_steps() {
  VOLUME_METRICS=$(mktemp) || { log "no temp file for the volume steps; they run after the dumps"; VOLUME_METRICS=""; return 0; }
  log "volume steps started alongside the dumps"
  (
    METRICS=""
    rc=0
    run_steps "${VOLUME_STEPS[@]}" || rc=1
    printf '%s' "$METRICS" >"$VOLUME_METRICS"
    exit "$rc"
  ) &
  VOLUME_PID=$!
}

# join_volume_steps -> waits for the volume steps (runs them now if they
# could not start in the background); 0 when all succeeded
join_volume_steps() {
  local rc=0
  if [ -z "$VOLUME_PID" ]; then
    run_steps "${VOLUME_STEPS[@]}"
    return
  fi
  wait "$VOLUME_PID" || rc=1
  METRICS+=$(cat "$VOLUME_METRICS" 2>/dev/null)$'\n'
  rm -f "$VOLUME_METRICS"
  VOLUME_PID=""
  return "$rc"
}

# run_host_steps <lock held> <dump status> -> 0 when every step succeeded.
# The volume steps are already running; nfs-mirror copies tonight's dumps,
# then the offsite copy waits for every step that writes sda.
run_host_steps() {
  local rc=0 batch="" ok=1 ran=0
  if wanted nfs-mirror; then
    if run_step nfs-mirror; then
      if can_batch "${1:-0}" "${2:-1}"; then
        log "starting Synology mirror batch"
        OFFSITE_MIRROR_BATCH=1 nice -n 10 ionice -c3 timeout 7200 "${NIGHTLY_CHAIN_SYNC:-/usr/local/bin/offsite-sync-backup}" &
        batch=$!
        ran=1
      fi
    else
      rc=1
    fi
  fi
  join_volume_steps || rc=1
  if [[ -n $batch ]] && ! wait "$batch"; then
    log "mirror batch FAILED, paths remain queued for the final pass"
    rc=1
    ok=0
  fi
  run_steps offsite-sync-backup || rc=1
  metric "nightly_chain_mirror_batch_ran $ran"
  if (( ran )); then metric "nightly_chain_step_ok{step=\"mirror-batch\"} $ok"; fi
  return "$rc"
}

# api_ready -> true once /readyz answers, checked API_TRIES times API_POLL
# apart. It keeps its own, longer poll so a down API is not asked every 5 s.
# etcd shares the HDD with bulk IO and stays there by choice (2026-10-19,
# docs/architecture/storage.md): its clients wait out slow spells. On
# 2026-12-27 etcd timed out from 00:00:01 to 00:00:08, the one check at 00:00
# failed, and the night ran without a single dump.
api_ready() {
  local try
  for ((try = 1; try <= API_TRIES; try++)); do
    if $KUBECTL get --raw /readyz >/dev/null 2>&1; then
      [ "$try" -gt 1 ] && log "cluster API ready after $((try - 1)) failed checks"
      return 0
    fi
    [ "$try" -lt "$API_TRIES" ] && sleep "$API_POLL"
  done
  return 1
}

main() {
  local start rc=0 locked=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --only) ONLY=$2; shift 2 ;;
      *) echo "usage: nightly-chain [--only name,name,...]" >&2; return 64 ;;
    esac
  done
  start=$(date +%s)
  # HDDSaturated reads these two to skip sdd during the dumps
  # (stacks/monitoring/modules/monitoring/alert_rules/r730-host.yaml); keep their names.
  metric "nightly_chain_running 1"
  metric "nightly_chain_last_start_timestamp $start"
  push

  if api_ready; then
    # Push 1 too: the Pushgateway keeps the last value, so a night that
    # pushed only the 0 would keep reporting the API down.
    metric "nightly_chain_api_up 1"
    if [ -z "$ONLY" ]; then
      if kured_lock_acquire "$HOLDER" "$LOCK_TTL" "$LOCK_WAIT"; then
        locked=1
        log "kured lock taken as $HOLDER"
      else
        log "kured lock still busy after ${LOCK_WAIT}s; running without it"
      fi
      metric "nightly_chain_lock_acquired $locked"
    fi
    week_dir_at_start
    start_volume_steps
    run_dumps || rc=1
  else
    log "cluster API not ready after $API_TRIES checks ${API_POLL}s apart: skipping the dumps, running the host steps"
    metric "nightly_chain_api_up 0"
    rc=1
  fi

  run_host_steps "$locked" "$rc" || rc=1

  [ "$locked" = 1 ] && kured_lock_release "$HOLDER"
  metric "nightly_chain_running 0"
  metric "nightly_chain_duration_seconds $(($(date +%s) - start))"
  if [ -z "$ONLY" ]; then
    metric "nightly_chain_last_status $rc"
    [ "$rc" = 0 ] && metric "nightly_chain_last_success_timestamp $(date +%s)"
  fi
  push
  log "nightly chain finished rc=$rc in $(($(date +%s) - start))s"
  return "$rc"
}

if [ "${NIGHTLY_CHAIN_SOURCE_ONLY:-0}" != 1 ]; then
  exec 9>"${NIGHTLY_CHAIN_LOCKFILE:-/run/nightly-chain.lock}" || exit 1
  flock -n 9 || { log "another chain is active"; exit 1; }
  main "$@"
fi
