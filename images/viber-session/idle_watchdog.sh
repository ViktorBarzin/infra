#!/bin/bash
# idle_watchdog.sh: stop this account's pod after VIBER_IDLE_MINUTES with no
# viber-helper call (specs/003-viber sleep.idle-stop).
#
# Every viber-helper call touches $RUN_DIR/last-call. Once a minute this loop
# compares its mtime with the clock; when it is older than the idle time, it
# patches its own StatefulSet's scale to 0 through the in-cluster API with the
# pod's ServiceAccount (Role viber-<account>-self, contracts/pod-helper.md).
# No CronJob: sleeping costs no pod runs.
#
# Without a ServiceAccount token (a local docker run) it logs once and keeps
# running without stopping anything.
#
# `idle_watchdog.sh --stop-now` patches the scale once and exits: 0 when the
# patch went through, 1 otherwise. entrypoint.sh uses it when the install
# fails.
set -uo pipefail

RUN_DIR="${VIBER_RUN_DIR:-/run/viber}"
SA_DIR="${VIBER_SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}"
INTERVAL="${VIBER_WATCHDOG_INTERVAL_SECONDS:-60}"
IDLE_SECONDS=$(( ${VIBER_IDLE_MINUTES:-30} * 60 ))
API="https://${KUBERNETES_SERVICE_HOST:-kubernetes.default.svc}:${KUBERNETES_SERVICE_PORT:-443}"
LAST="$RUN_DIR/last-call"

log() { printf '%s idle-watchdog: %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }

have_api() {
  [ -r "$SA_DIR/token" ] && [ -n "${POD_NAMESPACE:-}" ] && [ -n "${VIBER_STATEFULSET:-}" ]
}

scale_to_zero() {
  curl -fsS --max-time 20 \
    --cacert "$SA_DIR/ca.crt" \
    -H @<(printf 'Authorization: Bearer %s\n' "$(cat "$SA_DIR/token")") \
    -H 'Content-Type: application/merge-patch+json' \
    -X PATCH --data '{"spec":{"replicas":0}}' \
    -o /dev/null \
    "$API/apis/apps/v1/namespaces/$POD_NAMESPACE/statefulsets/$VIBER_STATEFULSET/scale"
}

if [ "${1:-}" = "--stop-now" ]; then
  if ! have_api; then
    log "--stop-now: no ServiceAccount token, POD_NAMESPACE or VIBER_STATEFULSET"
    exit 1
  fi
  log "scaling statefulset $VIBER_STATEFULSET to 0 now"
  scale_to_zero || { log "scale patch failed"; exit 1; }
  exit 0
fi

# A missing mark means the pod has just started: start the clock now.
[ -e "$LAST" ] || touch "$LAST"

warned_no_token=0
while true; do
  sleep "$INTERVAL"
  [ -e "$LAST" ] || touch "$LAST"
  now=$(date +%s)
  last=$(stat -c %Y "$LAST" 2>/dev/null || echo "$now")
  if [ $(( now - last )) -lt "$IDLE_SECONDS" ]; then
    continue
  fi
  if ! have_api; then
    if [ "$warned_no_token" = 0 ]; then
      log "idle for $(( (now - last) / 60 )) min, but no ServiceAccount token, POD_NAMESPACE or VIBER_STATEFULSET; not stopping"
      warned_no_token=1
    fi
    continue
  fi
  log "idle for $(( (now - last) / 60 )) min; scaling statefulset $VIBER_STATEFULSET to 0"
  if ! scale_to_zero; then
    log "scale patch failed; retrying next check"
  fi
done
