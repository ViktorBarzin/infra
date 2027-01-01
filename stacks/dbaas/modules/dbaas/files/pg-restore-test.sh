#!/usr/bin/env bash
# CronJob pg-restore-test (stacks/dbaas/modules/dbaas/restore_test.tf),
# Thursdays. Proves that pg-cluster-v18 restores from the OFF-HOST copy of its
# WAL archive, the one garage-backup writes to /srv/nfs/cloud-buckets each
# night. Two modes (MODE overrides):
#   check  most weeks: the init container "check" (pg-backup-check.py) reads
#          the copy's base and WAL up to the target and writes nothing; steps
#          1 and 5 below.
#   full   the first Thursday of a month: all the steps below. A restore
#          writes the whole ~30 GB data directory to sdd, so it runs monthly.
#
# pg-restore-test.sh marker   (init container, the cluster's image, psql)
#   0. Insert a row in verify_probe.wal_restore_marker on the live primary,
#      close its WAL segment with pg_switch_wal() and wait until
#      pg_stat_archiver shows that segment archived to the live bucket
#      (ARCHIVE_WAIT seconds, then fail). The off-host copy gets the row the
#      next night, so next week's run checks it.
# pg-restore-test.sh          (main container, kubectl)
#   1. Fail if the marker step or the check failed ($MARKER_DIR/rc,
#      $MARKER_DIR/check.rc); TARGET is the check's ($MARKER_DIR/target). Serve
#      /srv/nfs/cloud-buckets/current/pg-cluster-v18-wal read-only as S3
#      (rclone serve s3, Deployment rclone-s3 in namespace pg-restore-test).
#   2. Bootstrap a one-instance throwaway Cluster there, with the source's
#      image digest, by bootstrap.recovery to TARGET: 30 min before the last
#      garage-backup run started, so the copy holds the WAL to reach it. No
#      WAL archiver on the throwaway Cluster. Postgres refuses to finish a
#      recovery that runs out of WAL before TARGET ("recovery ended before
#      configured recovery target was reached"), so the Cluster never gets
#      healthy and the run fails.
#   3. In the restored verify_probe database, a wal_restore_marker row at or
#      before TARGET (last week's run's) must be present, and none after it.
#   4. pg_dump terraform_state to /dev/null.
#   5. Push pg_restore_test_* to the Pushgateway group mode=<mode> (alerts
#      PGRestoreTest*) and delete everything it made, success or not.
#
# Runbook: docs/runbooks/restore-postgresql.md, "Restore test". Pure helpers
# and the marker step are tested by tests/pg-restore-test.test.sh, the check
# by tests/pg-backup-check.test.py.
set -euo pipefail
# A failed command inside $(...) fails the script too (write_marker).
shopt -s inherit_errexit

SRC_NS="${SRC_NS:-dbaas}"
SRC="${SRC:-pg-cluster-v18}"
NS="${NS:-pg-restore-test}"
PUSHGATEWAY="${PUSHGATEWAY:-http://prometheus-prometheus-pushgateway.monitoring:9091}"
RCLONE_IMAGE="${RCLONE_IMAGE:-}"
COPY_PVC="${COPY_PVC:-pg-restore-test-copy}"
STORAGE_CLASS="${STORAGE_CLASS:-proxmox-lvm-encrypted-sas-scratch}"
# 120Gi: the ~45 GB base, a week of WAL, and room for one CNPG retry, which
# restores the base again beside the renamed old pgdata (80Gi filled up).
STORAGE_SIZE="${STORAGE_SIZE:-120Gi}"
# 3 h: an attempt takes ~45 min on the uncapped class (2026-12-30 run: 48 min
# in all), so this covers one CNPG retry and stops a retry loop before the
# working day loads sdd.
READY_TIMEOUT="${READY_TIMEOUT:-10800}"
ARCHIVE_WAIT="${ARCHIVE_WAIT:-600}"
MARKER_DIR="${MARKER_DIR:-/work}"

log() { echo "$(date -u +%H:%M:%S) $*"; }

# mode_for <day of month>: full on the first Thursday of a month (the
# CronJob runs on Thursdays, so on days 1-7), check otherwise.
mode_for() {
  if [ "$1" -le 7 ]; then echo full; else echo check; fi
}

# check_markers <target epoch> <newest marker at or before target, epoch or
# empty> <markers after target>: prints the verdict, returns non-zero on a
# failed check. Markers are weekly (each run writes one), so the newest
# before the target is usually last week's; how close recovery got to the
# target is Postgres's own check (step 2).
check_markers() {
  local target=$1 newest=$2 after=$3
  if [ -z "$newest" ]; then
    echo "no marker at or before the target"; return 1
  fi
  if [ "$after" != 0 ]; then
    echo "$after marker(s) after the target: recovery overshot"; return 1
  fi
  echo "newest marker $(((target - newest) / 3600)) h before the target, none after"
}

live() { psql -X -v ON_ERROR_STOP=1 -At -d "$1" -c "$2"; }

# write_marker: inserts a marker on the live primary (PGHOST, as
# verify_probe), closes its WAL segment and waits until the archiver has
# archived it. Prints "epoch|walfile".
write_marker() {
  local ts walfile i archived=""
  live verify_probe "CREATE TABLE IF NOT EXISTS wal_restore_marker (ts timestamptz PRIMARY KEY DEFAULT now())" >/dev/null
  ts=$(live verify_probe "INSERT INTO wal_restore_marker DEFAULT VALUES RETURNING floor(extract(epoch FROM ts))::bigint" | head -1)
  live verify_probe "DELETE FROM wal_restore_marker WHERE ts < now() - interval '35 days'" >/dev/null
  # The segment pg_switch_wal() closes holds the insert's commit (or a later
  # switch closed it already, and that segment is newer).
  walfile=$(live verify_probe "SELECT pg_walfile_name(pg_switch_wal())")
  log "marker $(date -u -d "@$ts" +%FT%TZ), segment $walfile; waiting for the archiver" >&2
  # The archiver archives segments in order. last_archived_wal can also be a
  # .backup or .history name; its first 24 characters are a segment name.
  for ((i = 0; i < ARCHIVE_WAIT / 5; i++)); do
    archived=$(live verify_probe "SELECT last_archived_wal = '$walfile' OR left(last_archived_wal, 24) > '$walfile' FROM pg_stat_archiver")
    [ "$archived" = t ] && break
    sleep 5
  done
  [ "$archived" = t ] || {
    echo "segment $walfile not archived after ${ARCHIVE_WAIT}s: $(live verify_probe "SELECT * FROM pg_stat_archiver")" >&2
    return 1
  }
  echo "$ts|$walfile"
}

# marker_step: the init container's command. Records the result in
# $MARKER_DIR for the main container, which fails the run (and pushes
# pg_restore_test_success 0) when it is not 0.
marker_step() {
  local rc
  # Not "write_marker || rc=$?": bash ignores errexit inside a function
  # called as the left side of ||, and a failed insert would go unnoticed.
  set +e
  (set -e; write_marker) >"$MARKER_DIR/marker" 2>"$MARKER_DIR/log"
  rc=$?
  set -e
  cat "$MARKER_DIR/log" >&2
  echo "$rc" >"$MARKER_DIR/rc"
}

push() { # success duration target
  local now; now=$(date +%s)
  # One group per mode, so a check's push does not hide the last full
  # restore's timestamps (PGRestoreTestStale watches each).
  {
    echo "pg_restore_test_success $1"
    echo "pg_restore_test_duration_seconds $2"
    echo "pg_restore_test_target_timestamp ${3:-0}"
    echo "pg_restore_test_last_run_timestamp $now"
    [ "$1" = 1 ] && echo "pg_restore_test_last_success_timestamp $now"
  } | curl -sf --data-binary @- "$PUSHGATEWAY/metrics/job/pg-restore-test/mode/$mode" || log "WARN: Pushgateway push failed"
}

cleanup() {
  log "cleanup"
  kubectl -n "$NS" delete cluster.postgresql.cnpg.io restore --ignore-not-found --wait=true --timeout=10m || true
  kubectl -n "$NS" delete objectstore.barmancloud.cnpg.io offsite-copy --ignore-not-found || true
  kubectl -n "$NS" delete deployment,service rclone-s3 --ignore-not-found || true
  kubectl -n "$NS" delete secret rclone-s3-auth --ignore-not-found || true
}

# Globals: the EXIT trap runs after main's locals are gone.
start=0
target=""
mode=""

main() {
  local target_iso image key secret i phase pod newest after
  start=$(date +%s)
  target=""
  mode=${MODE:-$(mode_for "$(date -u +%-d)")}
  on_exit() {
    local rc=$?
    # A check touches nothing in $NS; a manual full run may be using it.
    [ "$mode" = check ] || cleanup
    [ "$rc" -eq 0 ] || push 0 $(( $(date +%s) - start )) "$target"
    exit "$rc"
  }
  trap on_exit EXIT
  log "mode $mode"

  target=$(cat "$MARKER_DIR/target" 2>/dev/null || true)
  [ "$(cat "$MARKER_DIR/rc" 2>/dev/null)" = 0 ] || {
    echo "marker step failed: $(cat "$MARKER_DIR/log" 2>/dev/null || echo 'no result')" >&2
    exit 1
  }
  log "marker written and archived: $(cat "$MARKER_DIR/marker")"
  [ "$(cat "$MARKER_DIR/check.rc" 2>/dev/null)" = 0 ] || {
    echo "copy check failed: $(cat "$MARKER_DIR/check.log" 2>/dev/null || echo 'no result')" >&2
    exit 1
  }
  log "copy checked: $(tail -n 3 "$MARKER_DIR/check.log" | tr '\n' ' ')"

  if [ "$mode" = check ]; then
    push 1 $(( $(date +%s) - start )) "$target"
    log "PASS (check) in $(( $(date +%s) - start ))s"
    return
  fi

  [ -n "$RCLONE_IMAGE" ] || { echo "RCLONE_IMAGE is not set" >&2; exit 1; }
  # A leftover from a killed run would block the names below.
  cleanup
  target_iso=$(date -u -d "@$target" +%Y-%m-%dT%H:%M:%SZ)
  image=$(kubectl -n "$SRC_NS" get cluster "$SRC" -o jsonpath='{.spec.imageName}')
  log "target $target_iso, image $image"

  key="restore$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  secret=$(head -c 24 /dev/urandom | base64 | tr -d '/+=\n')
  kubectl -n "$NS" create secret generic rclone-s3-auth \
    --from-literal=S3_ACCESS_KEY_ID="$key" --from-literal=S3_SECRET_ACCESS_KEY="$secret" \
    --from-literal=S3_REGION=us-east-1 >/dev/null

  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: rclone-s3
  namespace: $NS
spec:
  replicas: 1
  selector:
    matchLabels: {app: rclone-s3}
  template:
    metadata:
      labels: {app: rclone-s3}
    spec:
      securityContext: {runAsUser: 10001, runAsGroup: 10001, runAsNonRoot: true}
      containers:
        - name: rclone
          image: $RCLONE_IMAGE
          args: [serve, s3, /data, --addr, ":8080", --read-only, --etag-hash, "", --no-modtime,
                 --auth-key, "\$(S3_ACCESS_KEY_ID),\$(S3_SECRET_ACCESS_KEY)"]
          env:
            - {name: HOME, value: /tmp}
          envFrom:
            - secretRef: {name: rclone-s3-auth}
          ports: [{containerPort: 8080}]
          readinessProbe: {tcpSocket: {port: 8080}, periodSeconds: 5}
          resources:
            requests: {cpu: 50m, memory: 64Mi}
            limits: {memory: 512Mi}
          volumeMounts:
            - {name: copy, mountPath: /data/pg-cluster-v18-wal, readOnly: true}
      volumes:
        - name: copy
          persistentVolumeClaim: {claimName: $COPY_PVC, readOnly: true}
---
apiVersion: v1
kind: Service
metadata:
  name: rclone-s3
  namespace: $NS
spec:
  selector: {app: rclone-s3}
  ports: [{port: 8080, targetPort: 8080}]
---
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata:
  name: offsite-copy
  namespace: $NS
spec:
  configuration:
    destinationPath: s3://pg-cluster-v18-wal/
    endpointURL: http://rclone-s3.$NS.svc.cluster.local:8080
    s3Credentials:
      accessKeyId: {name: rclone-s3-auth, key: S3_ACCESS_KEY_ID}
      secretAccessKey: {name: rclone-s3-auth, key: S3_SECRET_ACCESS_KEY}
      region: {name: rclone-s3-auth, key: S3_REGION}
    wal: {compression: zstd}
    data: {compression: zstd}
  instanceSidecarConfiguration:
    env:
      - {name: AWS_REQUEST_CHECKSUM_CALCULATION, value: when_required}
      - {name: AWS_RESPONSE_CHECKSUM_VALIDATION, value: when_required}
    resources:
      requests: {cpu: 50m, memory: 256Mi}
      limits: {memory: 1Gi}
YAML
  kubectl -n "$NS" rollout status deployment/rclone-s3 --timeout=5m

  # max_connections and max_worker_processes must be at least the source's
  # for WAL replay; the rest is sized for a throwaway.
  # fsync off: a backend that has to fsync (pg_control's minRecoveryPoint, an
  # evicted dirty buffer) waits behind a restartpoint's sync phase, which took
  # up to 55 s on a capped volume. CNPG 1.30's full-recovery Job polls
  # pg_is_in_recovery() with a fresh connection and a fixed 5 s connect
  # timeout, so one slow backend start ends the attempt as "instance in
  # recovery". fsync off also spares sdd the syncs. The Cluster is deleted
  # after the check, so it needs no crash safety.
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: restore
  namespace: $NS
spec:
  instances: 1
  imageName: $image
  postgresql:
    parameters:
      max_connections: "400"
      shared_buffers: 256MB
      fsync: "off"
  resources:
    requests: {cpu: 100m, memory: 1Gi}
    limits: {memory: 3Gi}
  storage:
    size: $STORAGE_SIZE
    storageClass: $STORAGE_CLASS
  bootstrap:
    recovery:
      source: origin
      recoveryTarget:
        targetTime: "$target_iso"
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: offsite-copy
          serverName: $SRC
YAML

  log "waiting for the restored cluster (up to ${READY_TIMEOUT}s)"
  for ((i = 0; i < READY_TIMEOUT / 30; i++)); do
    phase=$(kubectl -n "$NS" get cluster.postgresql.cnpg.io restore -o jsonpath='{.status.phase}' 2>/dev/null || true)
    [ "$phase" = "Cluster in healthy state" ] && break
    [ $((i % 10)) -eq 0 ] && log "phase: ${phase:-none}"
    sleep 30
  done
  [ "$phase" = "Cluster in healthy state" ] || { echo "restored cluster not ready: $phase" >&2; exit 1; }
  pod=$(kubectl -n "$NS" get cluster.postgresql.cnpg.io restore -o jsonpath='{.status.currentPrimary}')
  log "restored: $pod"

  q() { kubectl -n "$NS" exec "$pod" -c postgres -- psql -U postgres -d "$1" -Atc "$2"; }
  newest=$(q verify_probe "SELECT floor(extract(epoch FROM max(ts)))::bigint FROM wal_restore_marker WHERE ts <= to_timestamp($target)")
  after=$(q verify_probe "SELECT count(*) FROM wal_restore_marker WHERE ts > to_timestamp($target)")
  log "markers: newest at or before target $(date -u -d "@${newest:-0}" +%FT%TZ), after target $after"
  check_markers "$target" "$newest" "$after"

  log "pg_dump terraform_state"
  kubectl -n "$NS" exec "$pod" -c postgres -- bash -c 'pg_dump -U postgres -d terraform_state > /dev/null'
  log "databases restored: $(q postgres "SELECT count(*) FROM pg_database WHERE NOT datistemplate")"

  push 1 $(( $(date +%s) - start )) "$target"
  log "PASS in $(( $(date +%s) - start ))s"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  case "${1:-}" in
    marker) marker_step ;;
    *) main "$@" ;;
  esac
fi
