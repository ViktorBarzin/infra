#!/bin/bash
# Weekly restore test of the Immich Postgres WAL archive, CronJob
# immich/postgresql-restore-test (Friday 13:00 UTC). Plan:
# docs/plans/2026-12-27-mysql-immich-delta-backups.md, step 5. Runbook:
# docs/runbooks/restore-immich-postgresql.md. Pure helpers are tested by
# tests/immich-restore-test.test.sh.
#
# restore-test.sh restore   (init container; every source mounted read-only)
#   1. Source: the Synology copy on the first Friday of a month, the host
#      copy otherwise (SOURCE overrides). Each has postgresql-base/ and
#      postgresql-wal/ under its root.
#   2. The newest complete base there. Its meta must name this image: a
#      physical base restores only on the same vchord and pgvecto.rs build.
#   3. Target: the newest marker of CronJob postgresql-archive-probe that is
#      exact (asset count unchanged across its insert), written after the
#      base finished, and whose WAL segment is in the source archive.
#   4. Restore the base into the scratch volume and replay the archive to
#      the marker's xid: archive_mode off, recovery_target_timeline current,
#      then promote. The archive is never written.
#   5. Check: the marker is there and no later one; the asset count equals
#      the marker's; a nearest-neighbour query on smart_search uses
#      clip_index and returns rows; pg_amcheck passes on the immich database.
#   6. Push immich_pg_restore_test_* (grouped by source) and leave the
#      tested base's name for prune.
# restore-test.sh prune     (main container; runs only after restore passed;
#                            the host copy mounted read-write)
#   Keeps the tested base, the base before it and any newer base; deletes
#   older bases and, with pg_archivecleanup, the WAL before the oldest kept
#   base. The Synology copy follows at its monthly full sync.
set -euo pipefail

SCRATCH=${SCRATCH:-/scratch}
PUSHGATEWAY=${PUSHGATEWAY:-http://prometheus-prometheus-pushgateway.monitoring:9091}

log() { echo "$(date -u +%H:%M:%S) $*"; }

# complete_bases <base dir>: names of bases with all four files, oldest first.
# A base appears on the host only once complete, but an interrupted copy to
# the Synology can leave a directory with some of its files.
complete_bases() {
  local d
  for d in "$1"/*/; do
    d=${d%/}
    [[ $(basename "$d") =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || continue
    if [ -s "$d/base.tar.gz" ] && [ -s "$d/pg_wal.tar.gz" ] && [ -s "$d/backup_manifest" ] && [ -s "$d/meta" ]; then
      basename "$d"
    fi
  done | sort
}

# pick_marker <wal dir>: reads "xid|ts|asset_count|walfile" rows, newest
# first, on stdin; prints the first row whose segment is archived in <wal dir>.
pick_marker() {
  local xid ts count walfile
  while IFS='|' read -r xid ts count walfile; do
    if [ -f "$1/$walfile.zst" ]; then
      echo "$xid|$ts|$count|$walfile"
      return 0
    fi
  done
  return 1
}

# bases_to_prune <tested> <bases, oldest first...>: the bases older than the
# one before <tested>. Prints nothing when <tested> is not among them.
bases_to_prune() {
  local tested=$1 b prev="" found=0
  shift
  for b in "$@"; do [ "$b" = "$tested" ] && found=1; done
  [ "$found" = 1 ] || return 0
  for b in "$@"; do [[ "$b" < "$tested" ]] && prev=$b; done
  [ -n "$prev" ] || return 0
  for b in "$@"; do [[ "$b" < "$prev" ]] && echo "$b"; done
  return 0
}

# oldest_kept <tested> <bases, oldest first...>: the base before <tested>, or
# <tested> when it is the oldest.
oldest_kept() {
  local tested=$1 b prev=""
  shift
  for b in "$@"; do [[ "$b" < "$tested" ]] && prev=$b; done
  echo "${prev:-$tested}"
}

# backup_file_of <wal dir> <base stamp>: the archived backup history file
# (<segment>.<offset>.backup, without .zst) whose label names the base.
backup_file_of() {
  local f
  for f in "$1"/*.backup.zst; do
    [ -f "$f" ] || continue
    if zstd -q -dc "$f" | grep -qx "LABEL: immich-base-$2"; then
      basename "$f" .zst
      return 0
    fi
  done
  return 1
}

push() { # source success duration target
  local now body
  now=$(date +%s)
  body="immich_pg_restore_test_success $2
immich_pg_restore_test_duration_seconds $3
immich_pg_restore_test_target_timestamp ${4:-0}
immich_pg_restore_test_last_run_timestamp $now"
  [ "$2" = 1 ] && body="$body
immich_pg_restore_test_last_success_timestamp $now"
  # Perl's core HTTP::Tiny: the image has no curl or wget.
  printf '%s\n' "$body" | perl -MHTTP::Tiny -e 'local $/; my $b = <STDIN>; my $r = HTTP::Tiny->new(timeout => 30)->post($ARGV[0], {content => $b, headers => {"Content-Type" => "text/plain"}}); print STDERR "pushgateway: $r->{status} $r->{reason}\n"; exit($r->{success} ? 0 : 1)' \
    "$PUSHGATEWAY/metrics/job/immich-postgresql-restore-test/source/$1"
}

# Globals: the EXIT trap runs after restore's locals are gone.
source=""
start=0
target=0
on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ -n "$source" ]; then
    push "$source" 0 $(($(date +%s) - start)) "$target" || true
  fi
  exit "$rc"
}

restore() {
  local root base_dir wal_dir stamp base image finished row xid ts want walfile
  local data sock pid i state
  if [ -n "${SOURCE:-}" ]; then
    source=$SOURCE
  elif [ "$(date -u +%d)" -le 7 ]; then
    source=synology
  else
    source=host
  fi
  root="/src/$source"
  base_dir="$root/postgresql-base"
  wal_dir="$root/postgresql-wal"
  start=$(date +%s)
  data="$SCRATCH/data"
  sock="$SCRATCH/sock"
  trap on_exit EXIT

  stamp=$(complete_bases "$base_dir" | tail -1)
  [ -n "$stamp" ] || { echo "no complete base in $base_dir" >&2; exit 1; }
  base="$base_dir/$stamp"
  image=$(sed -n 's/^image=//p' "$base/meta")
  [ "$image" = "$POSTGRES_IMAGE" ] || { echo "base $stamp was taken on $image, this test runs $POSTGRES_IMAGE; restore it with that image" >&2; exit 1; }
  finished=$(stat -c %Y "$base/meta")
  log "source $source, base $stamp (finished $(date -u -d "@$finished" +%FT%TZ))"

  row=$(psql -X -v ON_ERROR_STOP=1 -At -h "$LIVE_HOST" -d verify_probe -c "
    SELECT xid, floor(extract(epoch FROM ts))::bigint, asset_count, pg_walfile_name(commit_lsn)
    FROM wal_restore_marker
    WHERE asset_count = asset_count_after AND ts > to_timestamp($finished)
    ORDER BY xid DESC LIMIT 2000" | pick_marker "$wal_dir") \
    || { echo "no exact marker after the base whose segment is in $wal_dir" >&2; exit 1; }
  IFS='|' read -r xid ts want walfile <<<"$row"
  target=$ts
  log "target marker xid $xid at $(date -u -d "@$ts" +%FT%TZ), $want assets, segment $walfile"

  rm -rf "$data" "$sock"
  mkdir -m 700 "$data"
  mkdir "$sock"
  tar -xzf "$base/base.tar.gz" -C "$data"
  tar -xzf "$base/pg_wal.tar.gz" -C "$data/pg_wal"
  touch "$data/recovery.signal"
  log "base extracted ($(du -sh "$data" | cut -f1)); replaying"
  # The base's PGDATA holds the live server's postgresql.override.conf with
  # archive_mode on. It is read only through /etc/postgresql/postgresql.conf,
  # which this server does not use, and -c archive_mode=off wins anyway.
  # mmap: the container's 64 MB /dev/shm fails parallel query and index work.
  postgres -D "$data" -c listen_addresses='' -c unix_socket_directories="$sock" \
    -c shared_preload_libraries='vchord.so, vectors.so' -c "search_path=\"\$user\", public, vectors" \
    -c shared_buffers=512MB -c max_wal_size=5GB -c archive_mode=off \
    -c dynamic_shared_memory_type=mmap \
    -c restore_command="test -f $wal_dir/%f.zst && zstd -q -dc $wal_dir/%f.zst > %p" \
    -c recovery_target_xid="$xid" -c recovery_target_timeline=current \
    -c recovery_target_action=promote >"$SCRATCH/postgres.log" 2>&1 &
  pid=$!
  for ((i = 0; i < ${READY_TIMEOUT:-7200} / 5; i++)); do
    if ! kill -0 "$pid" 2>/dev/null; then
      tail -20 "$SCRATCH/postgres.log" >&2
      echo "postgres exited during recovery" >&2
      exit 1
    fi
    state=$(psql -X -At -h "$sock" -d postgres -c 'SELECT pg_is_in_recovery()' 2>/dev/null || true)
    [ "$state" = f ] && break
    sleep 5
  done
  [ "$state" = f ] || { tail -20 "$SCRATCH/postgres.log" >&2; echo "recovery did not finish in time" >&2; exit 1; }
  grep -E 'recovery stopping|redo done|selected new timeline' "$SCRATCH/postgres.log" || true

  r() { psql -X -v ON_ERROR_STOP=1 -At -h "$sock" -d "$1" -c "$2"; }
  [ "$(r verify_probe "SELECT count(*) FROM wal_restore_marker WHERE xid = $xid")" = 1 ] \
    || { echo "target marker $xid missing after replay: recovery stopped early" >&2; exit 1; }
  i=$(r verify_probe "SELECT count(*) FROM wal_restore_marker WHERE xid > $xid")
  [ "$i" = 0 ] || { echo "$i marker(s) after the target: recovery overshot" >&2; exit 1; }
  i=$(r immich "SELECT count(*) FROM asset")
  [ "$i" = "$want" ] || { echo "asset count $i, marker says $want" >&2; exit 1; }
  log "marker and asset count ($i) match"
  r immich "SET enable_seqscan = off; EXPLAIN SELECT \"assetId\" FROM smart_search ORDER BY embedding <=> (SELECT embedding FROM smart_search LIMIT 1) LIMIT 5" | grep -q clip_index \
    || { echo "nearest-neighbour query does not use clip_index" >&2; exit 1; }
  i=$(r immich "SELECT count(*) FROM (SELECT \"assetId\" FROM smart_search ORDER BY embedding <=> (SELECT embedding FROM smart_search LIMIT 1) LIMIT 5) s")
  [ "$i" = 5 ] || { echo "nearest-neighbour query returned $i rows" >&2; exit 1; }
  log "clip_index answers"
  pg_amcheck -h "$sock" -d immich --install-missing
  log "pg_amcheck passed"
  pg_ctl -D "$data" stop -m fast -w >/dev/null

  echo "$stamp" >"$SCRATCH/tested-base"
  push "$source" 1 $(($(date +%s) - start)) "$target"
  log "PASS in $(($(date +%s) - start))s"
}

prune() {
  local base_dir=${PRUNE_ROOT:-/prune}/postgresql-base wal_dir=${PRUNE_ROOT:-/prune}/postgresql-wal
  local tested keep backup b
  local -a bases old
  tested=$(cat "$SCRATCH/tested-base")
  mapfile -t bases < <(complete_bases "$base_dir")
  keep=$(oldest_kept "$tested" "${bases[@]}")
  mapfile -t old < <(bases_to_prune "$tested" "${bases[@]}")
  # Find the WAL start of the oldest kept base before deleting anything.
  backup=$(backup_file_of "$wal_dir" "$keep") \
    || { echo "no backup history file labelled immich-base-$keep in $wal_dir; nothing pruned" >&2; exit 1; }
  for b in "${old[@]}"; do
    log "delete base $b"
    rm -rf "${base_dir:?}/$b"
  done
  log "delete WAL before $backup (oldest kept base $keep)"
  pg_archivecleanup -x .zst "$wal_dir" "$backup"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  case "${1:-}" in
    restore) restore ;;
    prune) prune ;;
    *) echo "usage: $0 restore|prune" >&2; exit 2 ;;
  esac
fi
