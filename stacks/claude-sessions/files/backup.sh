#!/bin/bash
# Nightly backup of the claude-sessions ClickHouse to the PVE NFS share
# (mounted at /backups in both the server pod and this job).
#
# ClickHouse's native BACKUP writes the parts of database claude and of the
# netsec hourly rollups (every netsec table named *_hourly) to disk 'backups'.
# The raw netsec tables are left out on purpose (Viktor, 2026-11-11): they hold
# every connection, name and URL, age out after 365 days, and would not fit the
# offsite copy. The rollups are kept forever and cannot be rebuilt.
# They are listed at run time, so a new rollup is included and a raw table
# never is.
# Sunday (or when no full backup exists yet) takes a full backup; other days
# take an incremental against the newest full, so a restore needs at most two
# backups. Retention: incrementals 14 days, fulls 21 days, which keeps the
# base of every retained incremental (a base is at most 7 days older).
# Was 28 and 35 until 2026-12-26: the directory reached 236 GB (12 fulls of
# 3.5-18 GB, 52 incrementals of 2.5-4.6 GB) and was most of /srv/nfs's
# ~8 GB/day decline (StorageForecastFull). Incrementals are cumulative against
# the week's full, so each holds up to a week of new and merged parts; 14
# days of them still gives two weeks of daily restore points, the same window
# as the postgres and mysql dumps.
# Restore: docs/runbooks/restore-claude-sessions.md.
#
# Bandwidth cap: the BACKUP query reads at most BACKUP_BANDWIDTH bytes/s
# (ClickHouse max_backup_bandwidth, 0 = unlimited). Unthrottled, the run
# that the nightly-chain starts at ~00:01 UTC copied 7.7 GB in ~280 s
# (2026-12-12). The data is on sdd, but the copy lands on /srv/nfs on the
# Proxmox host's sdc, where etcd lives: sdc ran 80-90% busy and etcd WAL fsync
# p99 hit 8 s from 00:03 to the end of the backup every night, and kube-apiserver
# failed liveness and restarted on 11-29, 12-06 (twice, both full backups),
# 12-11 and 12-12 (ControlPlaneStaticPodRestarted). The mysql and postgres
# dumps running beside it did not stall etcd once it had finished. At 8 MiB/s
# a 7-8 GB backup takes ~16 min, well inside the chain's 2 h dump timeout.
# A Sunday full is ~15 GiB and takes ~32 min.
#
# Client timeout: BACKUP runs synchronously and sends the client nothing until
# it ends, so clickhouse-client's default receive_timeout (300 s) expired on
# every capped full. The server finished the backup anyway, but the client
# exited 159, the Job retried, and the retry started a second 15 GiB full on
# sdc (2026-12-13: full 00:03-00:36, then a duplicate from 00:36, etcd WAL
# fsync p99 1.97 s, EtcdWalFsyncSlow). RECEIVE_TIMEOUT matches the chain's
# 2 h dump timeout.
#
# Retries are cheap: only backups ClickHouse finished (they hold a .backup
# file) count as a base, and a Sunday retry after today's full has finished
# takes an incremental instead of another full.
set -euo pipefail

BACKUP_BANDWIDTH=${BACKUP_BANDWIDTH:-8388608}
RECEIVE_TIMEOUT=${RECEIVE_TIMEOUT:-7200}
ch() { clickhouse-client --host "$CH_HOST" --port 9000 --user default --password "$CLICKHOUSE_PASSWORD" --max_backup_bandwidth="$BACKUP_BANDWIDTH" --receive_timeout="$RECEIVE_TIMEOUT" "$@"; }

t0=$(date -u +%s)
stamp=$(date -u +%Y%m%d-%H%M%S)
# TABLE netsec.a, TABLE netsec.b, ... ; empty when the netsec database is absent.
rollups=$(ch -q "SELECT arrayStringConcat(groupArray(concat('TABLE netsec.', name)), ', ')
  FROM (SELECT name FROM system.tables WHERE database = 'netsec' AND endsWith(name, '_hourly')
        AND engine LIKE '%MergeTree' ORDER BY name)")
what="DATABASE claude${rollups:+, $rollups}"

# Newest finished full; a directory without .backup is an interrupted run.
latest_full=$(find /backups -mindepth 2 -maxdepth 2 -type f -name .backup -path '/backups/full-*/.backup' -printf '%h\n' \
  | xargs -r -n1 basename | sort | tail -1)
full_done_today=0
case "$latest_full" in "full-$(date -u +%Y%m%d)-"*) full_done_today=1 ;; esac

if [ -z "$latest_full" ] || [ "${FORCE_FULL:-0}" = 1 ] || \
   { [ "$(date -u +%u)" = 7 ] && [ "$full_done_today" = 0 ] && [ "${FORCE_INCREMENTAL:-0}" != 1 ]; }; then
  kind=full
  name="full-$stamp"
  query="BACKUP $what TO Disk('backups', '$name')"
else
  kind=incremental
  name="incr-$stamp"
  query="BACKUP $what TO Disk('backups', '$name') SETTINGS base_backup = Disk('backups', '$latest_full')"
fi

echo "backup kind=$kind name=$name base=${latest_full:-none} what=$what"
result=$(ch -q "$query" --format TSV)
echo "$result"
status=$(printf '%s' "$result" | cut -f2)
if [ "$status" != BACKUP_CREATED ]; then
  echo "backup failed: status=$status"
  exit 1
fi
if [ ! -f "/backups/$name/.backup" ]; then
  echo "backup reported success but /backups/$name/.backup is missing"
  exit 1
fi

lines=$(ch -q "SELECT count() FROM claude.lines")
find /backups -mindepth 1 -maxdepth 1 -type d -name 'incr-*' -mtime +14 -exec rm -rf {} +
find /backups -mindepth 1 -maxdepth 1 -type d -name 'full-*' -mtime +21 -exec rm -rf {} +

dur=$(( $(date -u +%s) - t0 ))
bytes=$(du -sb "/backups/$name" | cut -f1)
echo "backup written: /backups/$name kind=$kind bytes=$bytes lines=$lines duration_s=$dur"
# No "# TYPE" lines: other backup jobs push these names untyped, and
# Pushgateway rejects a push whose type disagrees (400 Bad Request).
cat > /tmp/metrics <<METRICS
backup_last_success_timestamp $(date -u +%s)
backup_duration_seconds $dur
backup_output_bytes{kind="$kind"} $bytes
claude_sessions_backup_lines $lines
METRICS
wget -qO- --post-file=/tmp/metrics "$PUSHGATEWAY/metrics/job/claude-sessions-backup" || { echo "pushgateway push failed"; exit 1; }
