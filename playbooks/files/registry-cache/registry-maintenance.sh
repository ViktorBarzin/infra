#!/usr/bin/env bash
#
# Daily maintenance for the registry cache VM, in the ONE order that is safe.
# Declared by playbooks/registry-cache.yml; do not edit on the box.
#
# WHY A WRAPPER RATHER THAN FIVE CRON LINES
# -----------------------------------------
# The old schedule ran these as separate root-crontab entries spaced by clock
# time, which only holds the ordering if every step finishes inside its slot.
# Nobody has measured how long garbage-collect takes on a 34 GB store, and the
# VM has been at 100% disk, so the slots were an assumption. Running them in one
# process makes the order a property of the script instead.
#
# THE ORDER IS THE POINT
# ----------------------
#   1. expire-unscheduled.py  expires cached manifests the registry lost the
#                             expiry for, so step 2 can reclaim their layers
#   2. garbage-collect        deletes the blobs no manifest references
#   3. fix-broken-blobs.sh    finds layer links whose blob step 2 removed
#   4. docker restart         clears the in-memory blob-descriptor cache
#
# Steps 3 and 4 must stay strictly AFTER step 2, and must run even if step 2
# fails. The existing crontab's own comment records why: without the restart
# "the registry serves 200 with 0 bytes for blobs that were GC-ed (stale inmemory
# cache)", and containerd reports that as "unexpected EOF". So this script does
# NOT use `set -e` — a failure in one step is logged and the sequence continues,
# because skipping the repair and the restart is worse than the original failure.
#
# RESIDUAL RISK, stated rather than hidden
# ----------------------------------------
# Registry garbage-collect is documented upstream as unsafe to run concurrently
# with pushes. These are pull-through caches, so no client pushes — but the proxy
# itself writes blobs as it fetches them from upstream, which is the same race. A
# pull landing mid-GC can lose a blob. 02:00 local is the quietest window, and
# steps 3 and 4 are the existing mitigation. The stronger option, not taken here,
# is flipping `maintenance.readonly.enabled: true` in each config, restarting,
# GC-ing, flipping back and restarting again: it removes the race and costs two
# extra restarts plus a read-only window on every cluster image pull.
#
# HOW UNUSED IMAGES GO
# --------------------
# Each registry deletes a cached manifest or blob proxy.ttl (168h) after it
# fetched it from upstream; a cache hit does not extend that. Step 1 covers the
# manifests whose expiry the registry lost. garbage-collect then deletes what no
# remaining manifest references: the manifest bodies the expiry leaves behind
# and the layers of expired manifests.
#
# `--delete-untagged` (`-m`) is deliberately NOT passed. On a pull-through cache
# many manifests are referenced only by digest, and that flag would delete them
# while pods still pull them. The expiry above removes them once they are 168h
# old, so the flag would add nothing but early deletions.
#
# NOTICED WHEN IT FAILS
# ---------------------
# The run ends by writing each step's result and its finish time to $METRICS.
# node_exporter's textfile collector exports that file (job registry-cache-host),
# and stacks/monitoring alert_rules/registry-cache.yaml alerts on a failed step
# or on no run in 26h. A failed step is logged here and does not stop the run.
#
# registry-private is absent from every step. It was decommissioned 2026-05-07,
# and two of the old crontab lines still named it, so `docker exec
# registry-private ...` and `docker restart ... registry-private` failed every
# Sunday.

set -uo pipefail

# The overrides exist for tests/registry-maintenance-alerts.test.sh.
LOG=${LOG:-/var/log/registry-maintenance.log}
LOCK=${LOCK:-/var/lock/registry-maintenance.lock}
DIR=${REGISTRY_DIR:-/opt/registry}
DOCKER=${DOCKER:-/usr/bin/docker}
# The Ubuntu prometheus-node-exporter package reads *.prom from this directory.
METRICS=${METRICS:-/var/lib/prometheus/node-exporter/registry_maintenance.prom}
GC_CONTAINERS=(registry-dockerhub registry-ghcr registry-ghcr-cloud registry-quay registry-k8s registry-kyverno)
RESTART_CONTAINERS=(registry-dockerhub registry-ghcr registry-ghcr-cloud)

log() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }

# One run at a time. A GC that overruns 24h must not meet the next day's run.
exec 9>"$LOCK" || exit 1
if ! flock -n 9; then
    log "another registry-maintenance run holds $LOCK; exiting" >>"$LOG"
    exit 0
fi

exec >>"$LOG" 2>&1

rc=0
steps=()
step() { # <id> <command...>
    local id=$1
    shift
    log "START $id"
    if "$@"; then
        log "OK    $id"
        steps+=("$id 1")
    else
        local s=$?
        log "FAIL  $id (exit $s) — continuing, see the ordering note in this script"
        steps+=("$id 0")
        rc=1
    fi
}

# Written beside the target and renamed, so a scrape never reads half a file;
# the collector ignores names that do not end in .prom.
write_metrics() {
    {
        echo "# HELP registry_maintenance_step_success 1 if the step succeeded in the last run of registry-maintenance.sh, 0 if it failed."
        echo "# TYPE registry_maintenance_step_success gauge"
        for s in "${steps[@]}"; do
            echo "registry_maintenance_step_success{step=\"${s% *}\"} ${s##* }"
        done
        echo "# HELP registry_maintenance_last_run_timestamp_seconds When the last run of registry-maintenance.sh finished."
        echo "# TYPE registry_maintenance_last_run_timestamp_seconds gauge"
        echo "registry_maintenance_last_run_timestamp_seconds $(date +%s)"
    } >"$METRICS.new" && mv -f "$METRICS.new" "$METRICS"
}

log "=== registry maintenance begins ==="
df -h / | tail -1

step expire-unscheduled \
    python3 "$DIR/expire-unscheduled.py" "${GC_CONTAINERS[@]#registry-}"

for c in "${GC_CONTAINERS[@]}"; do
    step "garbage-collect-${c#registry-}" \
        "$DOCKER" exec "$c" registry garbage-collect /etc/distribution/config.yml
done

step fix-broken-blobs \
    python3 "$DIR/fix-broken-blobs.sh"

step restart \
    "$DOCKER" restart "${RESTART_CONTAINERS[@]}"

df -h / | tail -1
write_metrics || { log "could not write $METRICS"; rc=1; }
log "=== registry maintenance done (rc=$rc) ==="
exit "$rc"
