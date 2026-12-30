#!/bin/bash
# Thumbnail freshness, hourly: task thumbnail-freshness of the Loop in the
# immich-postgresql pod (stacks/immich/main.tf; why it exists:
# stacks/immich/thumbnail_reconcile.tf, "Thumbnail freshness"). Per run it
#   - counts uploads from the last 6 hours, older than 15 minutes, that have
#     no thumbnail, and the age of the oldest;
#   - reads the depth of the three BullMQ queues an upload passes through
#     from Redis, as the ACL user immich;
#   - pushes both to the Pushgateway under job immich-thumbnail-freshness.
# ImmichThumbnailsLagging needs both (pending uploads AND queued jobs);
# ImmichThumbnailFreshnessStale reads the last-run gauge. Any failed step
# exits non-zero before the push, so nothing partial is pushed: the gauges go
# stale, ImmichThumbnailFreshnessStale fires and the task fails
# (LoopTaskFailing).
#
# The postgres image has psql and Perl but no redis-cli or curl, so Perl
# speaks the Redis protocol and HTTP (core IO::Socket::INET and HTTP::Tiny).
set -euo pipefail
OUT=$(mktemp)
trap 'rm -f "$OUT"' EXIT

row=$(psql -v ON_ERROR_STOP=1 -tA -F' ' -c "
  SELECT count(*),
         coalesce(extract(epoch FROM now() - min(a.\"createdAt\"))::bigint, 0)
  FROM asset a
  WHERE a.\"deletedAt\" IS NULL
    AND a.visibility <> 'hidden'
    AND a.\"createdAt\" < now() - interval '15 minutes'
    AND a.\"createdAt\" > now() - interval '6 hours'
    AND NOT EXISTS (
      SELECT 1 FROM asset_file f
      WHERE f.\"assetId\" = a.id AND f.type = 'thumbnail')")
read -r pending oldest <<<"$row"
[[ $pending =~ ^[0-9]+$ && $oldest =~ ^[0-9]+$ ]] || { echo "bad scan row: $row" >&2; exit 1; }

{
  echo "# HELP immich_thumbnail_pending_assets Uploads from the last 6h, older than 15 min, with no thumbnail."
  echo "# TYPE immich_thumbnail_pending_assets gauge"
  echo "immich_thumbnail_pending_assets $pending"
  echo "# HELP immich_thumbnail_pending_oldest_seconds Age of the oldest such upload, 0 if none."
  echo "# TYPE immich_thumbnail_pending_oldest_seconds gauge"
  echo "immich_thumbnail_pending_oldest_seconds $oldest"
  echo "# HELP immich_job_queue_jobs Jobs waiting or running in an Immich BullMQ queue."
  echo "# TYPE immich_job_queue_jobs gauge"
} >"$OUT"

# One connection: AUTH as immich, then LLEN for wait/active and ZCARD for
# prioritized (a sorted set) of each queue. Any reply other than +OK to AUTH
# or an integer to a count is an error and stops the run.
perl -MIO::Socket::INET -e '
  my $s = IO::Socket::INET->new(PeerAddr => $ENV{REDIS_HOST}, PeerPort => 6379, Timeout => 10)
    or die "connect $ENV{REDIS_HOST}: $@\n";
  sub cmd {
    my @a = @_;
    print $s "*" . scalar(@a) . "\r\n" . join("", map { "\$" . length($_) . "\r\n$_\r\n" } @a);
    my $r = <$s>;
    die "no reply to $a[0]\n" unless defined $r;
    $r =~ s/\r\n$//;
    return $r;
  }
  my $auth = cmd("AUTH", "immich", $ENV{REDIS_PASSWORD});
  die "login as immich failed: $auth\n" unless $auth eq "+OK";
  for my $q (qw(metadataExtraction storageTemplateMigration thumbnailGeneration)) {
    for my $st (qw(wait active prioritized)) {
      my $r = cmd($st eq "prioritized" ? "ZCARD" : "LLEN", "immich_bull:$q:$st");
      die "no count for $q:$st: $r\n" unless $r =~ /^:(\d+)$/;
      print "immich_job_queue_jobs{queue=\"$q\",state=\"$st\"} $1\n";
    }
  }
' >>"$OUT"

{
  echo "# HELP immich_thumbnail_freshness_last_run_timestamp Unix time of the last successful freshness scan."
  echo "# TYPE immich_thumbnail_freshness_last_run_timestamp gauge"
  echo "immich_thumbnail_freshness_last_run_timestamp $(date +%s)"
} >>"$OUT"
grep -v '^#' "$OUT"

perl -MHTTP::Tiny -e 'local $/; my $b = <STDIN>; my $r = HTTP::Tiny->new(timeout => 20)->post($ARGV[0], {content => $b, headers => {"Content-Type" => "text/plain"}}); print STDERR "pushgateway: $r->{status} $r->{reason}\n"; exit($r->{success} ? 0 : 1)' \
  http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/immich-thumbnail-freshness <"$OUT"
