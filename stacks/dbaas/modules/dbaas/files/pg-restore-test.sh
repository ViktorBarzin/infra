#!/usr/bin/env bash
# CronJob pg-restore-test (stacks/dbaas/modules/dbaas/restore_test.tf), weekly.
# Proves that pg-cluster-v18 restores from the OFF-HOST copy of its WAL
# archive, the one garage-backup writes to /srv/nfs/cloud-buckets each night:
#
#   1. Serve /srv/nfs/cloud-buckets/current/pg-cluster-v18-wal read-only as
#      S3 (rclone serve s3, Deployment rclone-s3 in namespace pg-restore-test).
#   2. Bootstrap a one-instance throwaway Cluster there, with the source's
#      image digest, by bootstrap.recovery to TARGET: 30 min before the last
#      garage-backup run started, so the copy holds the WAL to reach it. No
#      WAL archiver on the throwaway Cluster.
#   3. In the restored verify_probe database, the newest wal_restore_marker
#      row (CronJob pg-wal-marker writes one an hour) must be at most 65 min
#      before TARGET, and none may be after it.
#   4. pg_dump terraform_state to /dev/null.
#   5. Push pg_restore_test_* to the Pushgateway (alerts PGRestoreTest*) and
#      delete everything it made, success or not.
#
# Runbook: docs/runbooks/restore-postgresql.md, "Restore test". Pure helpers
# are tested by tests/pg-restore-test.test.sh.
set -euo pipefail

SRC_NS="${SRC_NS:-dbaas}"
SRC="${SRC:-pg-cluster-v18}"
NS="${NS:-pg-restore-test}"
PUSHGATEWAY="${PUSHGATEWAY:-http://prometheus-prometheus-pushgateway.monitoring:9091}"
RCLONE_IMAGE="${RCLONE_IMAGE:-}"
COPY_PVC="${COPY_PVC:-pg-restore-test-copy}"
STORAGE_CLASS="${STORAGE_CLASS:-proxmox-lvm-encrypted-sas-scratch}"
STORAGE_SIZE="${STORAGE_SIZE:-80Gi}"
READY_TIMEOUT="${READY_TIMEOUT:-10800}"

log() { echo "$(date -u +%H:%M:%S) $*"; }

# target_from_pushgateway <pushgateway /api/v1/metrics JSON>: TARGET as epoch
# seconds, 30 min before the newest successful garage-backup run started
# (backup_last_success_timestamp - garage_backup_duration_seconds - 1800).
# Empty when garage-backup has not pushed both.
target_from_pushgateway() {
  jq -r '
    [.data[] | select(.labels.job == "garage-backup")] | first // {} |
    (.backup_last_success_timestamp.metrics[0].value // "") as $end |
    (.garage_backup_duration_seconds.metrics[0].value // "") as $dur |
    if $end == "" or $dur == "" then "" else
      (($end | tonumber) - ($dur | tonumber) - 1800 | floor | tostring) end' <<<"$1"
}

# check_markers <target epoch> <newest marker at or before target, epoch or
# empty> <markers after target>: prints the verdict, returns non-zero on a
# failed check.
check_markers() {
  local target=$1 newest=$2 after=$3
  if [ -z "$newest" ]; then
    echo "no marker at or before the target"; return 1
  fi
  if [ "$after" != 0 ]; then
    echo "$after marker(s) after the target: recovery overshot"; return 1
  fi
  if [ $((target - newest)) -gt 3900 ]; then
    echo "newest marker is $(((target - newest) / 60)) min before the target (want at most 65): recovery stopped early"; return 1
  fi
  echo "newest marker $(((target - newest) / 60)) min before the target, none after"
}

push() { # success duration target
  local now; now=$(date +%s)
  {
    echo "pg_restore_test_success $1"
    echo "pg_restore_test_duration_seconds $2"
    echo "pg_restore_test_target_timestamp ${3:-0}"
    echo "pg_restore_test_last_run_timestamp $now"
    [ "$1" = 1 ] && echo "pg_restore_test_last_success_timestamp $now"
  } | curl -sf --data-binary @- "$PUSHGATEWAY/metrics/job/pg-restore-test" || log "WARN: Pushgateway push failed"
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

main() {
  local target_iso image key secret i phase pod newest after
  start=$(date +%s)
  target=""
  on_exit() {
    local rc=$?
    cleanup
    [ "$rc" -eq 0 ] || push 0 $(( $(date +%s) - start )) "$target"
    exit "$rc"
  }
  trap on_exit EXIT

  [ -n "$RCLONE_IMAGE" ] || { echo "RCLONE_IMAGE is not set" >&2; exit 1; }
  # A leftover from a killed run would block the names below.
  cleanup

  if [ -n "${TARGET_TIME:-}" ]; then
    target=$(date -u -d "$TARGET_TIME" +%s)
  else
    target=$(target_from_pushgateway "$(curl -sf "$PUSHGATEWAY/api/v1/metrics")")
  fi
  [ -n "$target" ] || { echo "no successful garage-backup run in the Pushgateway; nothing to restore from" >&2; exit 1; }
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
  log "markers: newest at or before target $(date -u -d "@${newest:-0}" +%H:%M:%S), after target $after"
  check_markers "$target" "$newest" "$after"

  log "pg_dump terraform_state"
  kubectl -n "$NS" exec "$pod" -c postgres -- bash -c 'pg_dump -U postgres -d terraform_state > /dev/null'
  log "databases restored: $(q postgres "SELECT count(*) FROM pg_database WHERE NOT datistemplate")"

  push 1 $(( $(date +%s) - start )) "$target"
  log "PASS in $(( $(date +%s) - start ))s"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
