#!/usr/bin/env bash
# CronJob pg-wal-timeline-backup (stacks/dbaas/modules/dbaas/wal_archive.tf),
# hourly. A point-in-time restore needs a base backup on the timeline it
# replays. After a failover or switchover the new primary starts a new
# timeline, and the weekly base would be up to 7 days away, so this takes a
# base backup as soon as the cluster's timeline has none: when the newest
# completed Backup began on an older timeline, or when there is no completed
# Backup at all.
#
# It does nothing while another Backup of the cluster is in progress (one
# created in the last 12 hours that has not completed or failed), and nothing
# from 00:00 to 02:59 UTC, the nightly chain's heavy IO; the 03:00 run catches
# up. Tests: tests/pg-wal-timeline.test.sh.
set -euo pipefail

CLUSTER="${CLUSTER:-pg-cluster-v18}"
NAMESPACE="${NAMESPACE:-dbaas}"
hour=$((10#${NOW_HOUR:-$(date -u +%H)}))

if [ "$hour" -lt 3 ]; then
  echo "nightly chain window (00:00-02:59 UTC); next hour decides"
  exit 0
fi

tl=$(kubectl -n "$NAMESPACE" get cluster "$CLUSTER" -o jsonpath='{.status.timelineID}')
case "$tl" in
  '' | *[!0-9]*) echo "cannot read the timeline of $CLUSTER: '$tl'" >&2; exit 1 ;;
esac

backups=$(kubectl -n "$NAMESPACE" get backups.postgresql.cnpg.io -o json)
cutoff=$(date -u -d '-12 hours' +%Y-%m-%dT%H:%M:%SZ)

busy=$(jq -r --arg c "$CLUSTER" --arg cutoff "$cutoff" '
  [.items[] | select(.spec.cluster.name == $c)
   | select((.status.phase // "") as $p | ["completed", "failed", "walArchivingFailing"] | index($p) | not)
   | select(.metadata.creationTimestamp > $cutoff) | .metadata.name] | join(" ")' <<<"$backups")
if [ -n "$busy" ]; then
  echo "backup in progress: $busy"
  exit 0
fi

# The newest completed Backup's timeline: the first 8 hex digits of its
# first WAL file.
last_wal=$(jq -r --arg c "$CLUSTER" '
  [.items[] | select(.spec.cluster.name == $c and .status.phase == "completed" and (.status.beginWal // "") != "")]
  | sort_by(.status.stoppedAt) | last | .status.beginWal // ""' <<<"$backups")
last_tl=""
[ -n "$last_wal" ] && last_tl=$((16#${last_wal:0:8}))

if [ -n "$last_tl" ] && [ "$last_tl" -eq "$tl" ]; then
  echo "timeline $tl has a base backup (begins at $last_wal)"
  exit 0
fi

name="$CLUSTER-tl$tl-$(date -u +%Y%m%d%H%M)"
echo "timeline $tl has no base backup (newest completed: ${last_wal:-none}); creating $name"
kubectl -n "$NAMESPACE" create -f - <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: $name
  namespace: $NAMESPACE
  labels:
    app.kubernetes.io/created-by: pg-wal-timeline-backup
spec:
  cluster:
    name: $CLUSTER
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
YAML
