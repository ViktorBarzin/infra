#!/bin/bash
# Weekly physical base backup of the Immich Postgres, run by the
# immich-postgresql-base CronJob. With the WAL archive in
# /srv/nfs/immich/postgresql-wal it allows a point-in-time restore
# (docs/plans/2026-12-27-mysql-immich-delta-backups.md, step 2).
#
# Writes BASE_DIR/<stamp>.partial and renames it to BASE_DIR/<stamp> only
# when pg_basebackup has finished and synced, so a directory without the
# suffix is always a whole base. `meta` beside it records the server image
# digest and extension versions: a physical base restores only on the same
# vchord and pgvecto.rs builds. Old bases are pruned by the restore test,
# after a newer base has passed it, not here.
set -euo pipefail
dir=${BASE_DIR:-/base}
stamp=$(date -u +%Y%m%dT%H%M%SZ)
t0=$(date +%s)

# This Job is the only writer (concurrency_policy Forbid). A .partial is
# left only by a run that was killed (OOM, node loss), which skipped the
# trap below.
find "$dir" -mindepth 1 -maxdepth 1 -name '*.partial' -exec rm -rf {} +
tmp="$dir/$stamp.partial"
trap 'rm -rf "$tmp"' EXIT

pg_basebackup -D "$tmp" -Ft -z -X stream --checkpoint=spread --label "immich-base-$stamp" --no-password
{
  echo "image=$POSTGRES_IMAGE"
  echo "server_version=$(psql -Atc 'show server_version')"
  psql -Atc "select 'extension.' || extname || '=' || extversion from pg_extension order by 1"
} > "$tmp/meta"
sync "$tmp/meta"
mv "$tmp" "$dir/$stamp"
trap - EXIT
sync "$dir"

bytes=$(du -sb "$dir/$stamp" | cut -f1)
echo "base $stamp: $bytes bytes in $(( $(date +%s) - t0 ))s"
# Perl's core HTTP::Tiny: the image has no curl or wget.
perl -MHTTP::Tiny -e 'local $/; my $b = <STDIN>; my $r = HTTP::Tiny->new(timeout => 30)->post($ARGV[0], {content => $b, headers => {"Content-Type" => "text/plain"}}); print STDERR "pushgateway: $r->{status} $r->{reason}\n"; exit($r->{success} ? 0 : 1)' \
  "${PUSHGATEWAY_URL:-http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/immich-postgresql-base}" <<EOF
backup_duration_seconds $(( $(date +%s) - t0 ))
backup_output_bytes $bytes
backup_last_success_timestamp $(date +%s)
EOF
