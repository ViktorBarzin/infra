#!/bin/bash
# Hourly (CronJob immich/postgresql-archive-probe). Two jobs:
#
# 1. Writes a restore marker: a row in verify_probe.wal_restore_marker with
#    its own transaction id and the asset count. The weekly restore test
#    replays the WAL archive to one marker's xid and checks that the
#    restored database holds exactly that state. asset_count is read before
#    the insert and asset_count_after after it; when they match, no asset
#    commit fell between them and the count is exact at the marker's commit.
#    commit_lsn (after the commit) tells the test which archived segment
#    holds the marker.
# 2. Pushes the archiver's state and the pg_wal size to the Pushgateway
#    (job immich-postgresql-archive) for the ImmichWal* alerts.
#
# docs/plans/2026-12-27-mysql-immich-delta-backups.md, steps 4 and 5.
set -euo pipefail
q() { psql -X -v ON_ERROR_STOP=1 -At -d "$1" -c "$2"; }

if [ "$(q postgres "SELECT count(*) FROM pg_database WHERE datname = 'verify_probe'")" = 0 ]; then
  q postgres "CREATE DATABASE verify_probe"
fi
q verify_probe "CREATE TABLE IF NOT EXISTS wal_restore_marker (
  xid bigint PRIMARY KEY,
  ts timestamptz NOT NULL DEFAULT now(),
  asset_count bigint NOT NULL,
  asset_count_after bigint,
  commit_lsn pg_lsn)" >/dev/null

before=$(q immich "SELECT count(*) FROM asset")
xid=$(q verify_probe "INSERT INTO wal_restore_marker (xid, asset_count) VALUES (txid_current(), $before) RETURNING xid" | head -1)
after=$(q immich "SELECT count(*) FROM asset")
q verify_probe "UPDATE wal_restore_marker SET asset_count_after = $after, commit_lsn = pg_current_wal_lsn() WHERE xid = $xid;
  DELETE FROM wal_restore_marker WHERE ts < now() - interval '35 days'" >/dev/null
echo "marker xid $xid, assets $before/$after"

read -r archived failed last_ok last_fail < <(q postgres "SELECT archived_count, failed_count,
  coalesce(floor(extract(epoch FROM last_archived_time)), 0)::bigint,
  coalesce(floor(extract(epoch FROM last_failed_time)), 0)::bigint FROM pg_stat_archiver" | tr '|' ' ')
wal_bytes=$(q postgres "SELECT coalesce(sum(size), 0) FROM pg_ls_waldir()")

metrics="immich_pg_archiver_archived_count $archived
immich_pg_archiver_failed_count $failed
immich_pg_archiver_last_archived_timestamp $last_ok
immich_pg_archiver_last_failed_timestamp $last_fail
immich_pg_wal_bytes $wal_bytes
immich_pg_archive_probe_last_success_timestamp $(date +%s)"

# Perl's core HTTP::Tiny: the image has no curl or wget. The push retries
# for up to ~11 minutes (12 tries, 60 s apart): a Pushgateway reschedule
# (node drain or rebuild; its RWO volume must detach and reattach) leaves no
# ready pod for 3 to 9 minutes, and one missed hourly push plus a second one
# is enough to fire ImmichWalArchiveProbeStale. Only the push is retried: the
# marker above is written once per run. The Job's active_deadline_seconds
# (900) bounds the whole run.
push() {
  perl -MHTTP::Tiny -e 'local $/; my $b = <STDIN>; my $r = HTTP::Tiny->new(timeout => 10)->post($ARGV[0], {content => $b, headers => {"Content-Type" => "text/plain"}}); print STDERR "pushgateway: $r->{status} $r->{reason}\n"; exit($r->{success} ? 0 : 1)' \
    "${PUSHGATEWAY_URL:-http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/immich-postgresql-archive}" <<<"$metrics"
}
for try in $(seq 1 "${PUSH_TRIES:-12}"); do
  push && exit 0
  [ "$try" -lt "${PUSH_TRIES:-12}" ] && sleep "${PUSH_RETRY_SECONDS:-60}"
done
echo "pushgateway: giving up after ${PUSH_TRIES:-12} tries" >&2
exit 1
