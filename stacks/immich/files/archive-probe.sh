#!/bin/bash
# Hourly, task archive-probe of the Loop in the immich-postgresql pod
# (stacks/immich/main.tf). Pushes the WAL archiver's state and the pg_wal size
# to the Pushgateway (job immich-postgresql-archive) for the ImmichWal* alerts.
# It writes nothing to the database: the weekly restore test writes its own
# marker (files/restore-test.sh), so an idle database archives nothing here,
# and ImmichWalArchivingFailing reads the age of the oldest segment still
# waiting to be archived instead of the age of the newest archived one.
#
# docs/plans/2026-12-27-mysql-immich-delta-backups.md, step 4;
# docs/plans/2026-12-30-periodic-work-consolidation.md.
set -euo pipefail
q() { psql -X -v ON_ERROR_STOP=1 -At -d "$1" -c "$2"; }

read -r archived failed last_ok last_fail < <(q postgres "SELECT archived_count, failed_count,
  coalesce(floor(extract(epoch FROM last_archived_time)), 0)::bigint,
  coalesce(floor(extract(epoch FROM last_failed_time)), 0)::bigint FROM pg_stat_archiver" | tr '|' ' ')
wal_bytes=$(q postgres "SELECT coalesce(sum(size), 0) FROM pg_ls_waldir()")
# Segments that are finished but not yet archived, and how long the oldest has
# waited. archive_command takes seconds per segment, so a wait of many minutes
# means the archiver is stuck, failing or far behind.
read -r ready oldest_ready < <(q postgres "SELECT count(*),
  coalesce(floor(extract(epoch FROM now() - min(modification))), 0)::bigint
  FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready'" | tr '|' ' ')

metrics="immich_pg_archiver_archived_count $archived
immich_pg_archiver_failed_count $failed
immich_pg_archiver_last_archived_timestamp $last_ok
immich_pg_archiver_last_failed_timestamp $last_fail
immich_pg_wal_bytes $wal_bytes
immich_pg_archiver_ready_segments $ready
immich_pg_archiver_oldest_ready_seconds $oldest_ready
immich_pg_archive_probe_last_success_timestamp $(date +%s)"

# Perl's core HTTP::Tiny: the image has no curl or wget. The push retries
# for up to ~11 minutes (12 tries, 60 s apart): a Pushgateway reschedule
# (node drain or rebuild; its RWO volume must detach and reattach) leaves no
# ready pod for 3 to 9 minutes, and one missed hourly push plus a second one
# is enough to fire ImmichWalArchiveProbeStale. The tries bound the run; the
# Loop does not start the next run while this one is going.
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
