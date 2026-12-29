#!/bin/sh
# Second step of the garage-backup CronJob (stacks/garage/main.tf); runs in
# the rclone image after backup_prepare.py wrote /work/buckets and
# /work/rclone.env. Layout under $BACKUP_ROOT (Cloud's `cloud bucket restore`
# reads it, so it is a contract):
#
#   current/<bucket>/<key>        the mirror as of this run
#   <YYYY-MM-DD>/<bucket>/<key>   what this run overwrote or deleted, so the
#                                 version the previous run had copied
#
# A bucket named in $NO_HISTORY_BUCKETS (comma-separated) is synced without
# dated copies: current/ only. For the Postgres WAL archive
# (pg-cluster-v18-wal) its objects never change and the deletes are the
# plugin's retention, so history would only hold a second copy of expired
# backups.
#
# A bucket that is gone from Garage moves whole from current/ into the dated
# directory, so it ages out like a deleted object. The newest $KEEP dated
# directories stay; older ones are deleted. Retention counts directories, not
# days, so a job that stops running never ages out the last copies.
#
# Each run first moves what it replaces into .staging/<date>/<bucket>, then
# into the dated directory with --ignore-existing, and deletes the rest. So a
# second run on the same day adds to that day's directory and never replaces
# a file in it: the dated copy stays the version the previous night had. A
# .staging left by a killed run is merged the same way at the next start.
#
# Pushes backup_last_success_timestamp (job garage-backup) only when every
# bucket synced; GarageBackupStale reads it. Also pushes the per-bucket sizes
# backup_prepare.py wrote to /work/metrics.prom.
set -eu

BACKUP_ROOT="${BACKUP_ROOT:-/backup}"
KEEP="${KEEP:-7}"
DATE="${BACKUP_DATE:-$(date -u +%Y-%m-%d)}"
START=$(date +%s)

set -a
. /work/rclone.env
set +a

# merge <staging dir> <dated dir>: add what the dated dir lacks, drop the
# rest. On failure the staging dir stays for the next run to merge.
merge() {
  rclone move "$1" "$2" --ignore-existing --create-empty-src-dirs -q && rm -rf "$1"
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Wrongmove's photos have a flat, restricted key space. Only this prefix
# qualifies for the inventory path. The default S3 modtime comparison costs
# one HeadObject per key. A recursive server-time listing has the digest,
# size and upload time for single-part objects without those HEADs.
photo_list() {
  rclone lsf "$photos" -R --files-only --fast-list --use-server-modtime \
    --format hstp --time-format unixnano --separator ' ' --csv >"$tmp/raw" || return 1
  LC_ALL=C sort "$tmp/raw" >"$1" || return 1
}

photo_disk() {
  rclone lsf "$current" -R --files-only --format stp --time-format unixnano \
    --separator ' ' --csv >"$tmp/disk" || return 1
}

# One line per image: digest, bytes, upload time, key, confirmed local
# mtime. A lost or truncated receipt causes more checks, never fewer.
photo_delta() {
  photos=garage:wrongmove/images
  current="$BACKUP_ROOT/current/wrongmove/images"
  history="$STAGE/$DATE/wrongmove/images"
  receipt="$BACKUP_ROOT/.wrongmove-images"
  mkdir -p "$current" || return 1
  photo_list "$tmp/list" || return 1
  photo_disk || return 1
  # The CSV writer quotes spaces, newlines and embedded quotes. Fall back
  # to the general sync for any unexpected key, directory or missing digest.
  if ! awk '
    NF != 4 || length($1)!=32 || $1 !~ /^[a-f0-9]+$/ || $2 !~ /^[0-9]+$/ ||
    $3 !~ /^[0-9]+$/ || length($4)!=64 || $4 !~ /^[a-f0-9]+$/ || seen[$4]++ {exit 1}
  ' "$tmp/list" || ! awk '
    NF != 3 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ ||
    length($3)!=64 || $3 !~ /^[a-f0-9]+$/ {exit 1}
  ' "$tmp/disk"; then
    rm -f "$receipt" || return 1
    echo "images: general comparison required"
    return 2
  fi
  : >"$tmp/copy"
  : >"$tmp/move"
  delta=0
  if [ -f "$receipt" ]; then
    delta=1
    awk -v old="$receipt" -v disk="$tmp/disk" -v copy="$tmp/copy" -v move="$tmp/move" '
      FILENAME==old { if (NF==5) saved[$4]=$0; next }
      FILENAME==disk { stamp[$3]=$2; bytes[$3]=$1; next }
      {
        if (saved[$4] == $0 " " stamp[$4] && bytes[$4]==$2) reuse++
        else print $4 >copy
        delete stamp[$4]
      }
      END {for (k in stamp) print k >move; print reuse+0}
    ' "$receipt" "$tmp/disk" "$tmp/list" >"$tmp/reuse" || return 1
    echo "image delta: copy=$(wc -l <"$tmp/copy") move=$(wc -l <"$tmp/move") reuse=$(cat "$tmp/reuse")"
    # Move the old receipt out of service before changing any data. Never
    # compare a half-applied batch with an earlier inventory on restart.
    rm -f "$receipt" || return 1
    if [ -s "$tmp/copy" ]; then
      rclone copy "$photos" "$current" --files-from-raw "$tmp/copy" --no-traverse \
        --ignore-times --backup-dir "$history" --stats-one-line --stats 0 -v || return 1
    fi
    if [ -s "$tmp/move" ]; then
      # Confirm the complete listing again before moving any missing key.
      photo_list "$tmp/confirm" || return 1
      cmp -s "$tmp/list" "$tmp/confirm" || return 2
      rclone move "$current" "$history" --files-from-raw "$tmp/move" --no-traverse || return 1
    fi
  else
    echo "images: verifying initial inventory"
    rclone sync "$photos" "$current" --fast-list --checksum --backup-dir "$history" \
      --stats-one-line --stats 0 -v || return 1
  fi
  photo_list "$tmp/after" || return 1
  cmp -s "$tmp/list" "$tmp/after" || return 2
  if [ "$delta" = 1 ]; then
    # Only this run writes under images/, and only the keys it copied or
    # moved. The rest is as the first share listing saw it, so stat just the
    # copied files instead of listing all of them again (52-65 s a night
    # over NFS for 173k images on 2026-12-29).
    : >"$tmp/fresh"
    if [ -s "$tmp/copy" ]; then
      rclone lsf "$current" --files-from-raw "$tmp/copy" --no-traverse --files-only \
        --format stp --time-format unixnano --separator ' ' --csv >"$tmp/fresh" || return 1
    fi
    awk -v copy="$tmp/copy" -v move="$tmp/move" -v fresh="$tmp/fresh" '
      FILENAME==copy || FILENAME==move {gone[$0]=1; next}
      FILENAME==fresh {print; next}
      !($3 in gone)
    ' "$tmp/copy" "$tmp/move" "$tmp/fresh" "$tmp/disk" >"$tmp/disk.new" || return 1
    mv "$tmp/disk.new" "$tmp/disk" || return 1
  else
    photo_disk || return 1
  fi
  awk -v disk="$tmp/disk" '
    FILENAME==disk {stamp[$3]=$2; bytes[$3]=$1; next}
    {if (!($4 in stamp) || bytes[$4]!=$2) exit 1; print $0,stamp[$4]; delete stamp[$4]}
    END {for(k in stamp) exit 1}
  ' "$tmp/disk" "$tmp/list" >"$receipt.new" || return 1
  mv "$receipt.new" "$receipt" || return 1
}

mkdir -p "$BACKUP_ROOT/current"
STAGE="$BACKUP_ROOT/.staging"
for left in "$STAGE"/*/; do
  [ -d "$left" ] || continue
  echo "== merging $(basename "$left") left by an earlier run"
  merge "$left" "$BACKUP_ROOT/$(basename "$left")" || { echo "FAIL: could not merge $left"; exit 1; }
done
total=0
failed=0
while IFS= read -r bucket; do
  [ -n "$bucket" ] || continue
  total=$((total + 1))
  echo "== $bucket"
  # The positional parameters hold the history flag, or nothing.
  case ",${NO_HISTORY_BUCKETS:-}," in
    *",$bucket,"*) set -- ;;
    *) set -- --backup-dir "$STAGE/$DATE/$bucket" ;;
  esac
  if [ "$bucket" = wrongmove ] && [ "$#" -gt 0 ]; then
    rc=0
    photo_delta || rc=$?
    case "$rc" in
      0) set -- "$@" --exclude '/images/**' ;;
      2) echo "images: reconcile whole bucket" ;;
      *) echo "FAIL: image inventory"; failed=$((failed + 1)); continue ;;
    esac
  fi
  if ! rclone sync "garage:$bucket" "$BACKUP_ROOT/current/$bucket" "$@" \
      --create-empty-src-dirs --stats-one-line --stats 0 -v; then
    echo "FAIL: $bucket"
    failed=$((failed + 1))
  fi
  if [ -d "$STAGE/$DATE/$bucket" ] && ! merge "$STAGE/$DATE/$bucket" "$BACKUP_ROOT/$DATE/$bucket"; then
    echo "FAIL: $bucket (staging merge)"
    failed=$((failed + 1))
  fi
done < /work/buckets

# Buckets that no longer exist in Garage.
for dir in "$BACKUP_ROOT"/current/*/; do
  [ -d "$dir" ] || continue
  bucket=$(basename "$dir")
  if ! grep -qxF "$bucket" /work/buckets; then
    if [ "$bucket" = wrongmove ]; then rm -f "$BACKUP_ROOT/.wrongmove-images"; fi
    # Its last state wins over an earlier run's copies from today.
    echo "== $bucket is gone from Garage; moving it to $DATE/"
    if rclone move "$BACKUP_ROOT/current/$bucket" "$BACKUP_ROOT/$DATE/$bucket" \
        --create-empty-src-dirs -q; then
      rm -rf "${BACKUP_ROOT:?}/current/$bucket"
    else
      echo "FAIL: moving $bucket"
      failed=$((failed + 1))
    fi
  fi
done

[ "$failed" -ne 0 ] || rm -rf "$STAGE"

# Retention: keep the newest $KEEP dated directories.
if [ "$failed" -eq 0 ]; then
ls -1 "$BACKUP_ROOT" | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' | sort -r \
  | awk -v keep="$KEEP" 'NR > keep' | while IFS= read -r old; do
    echo "== removing $old (older than the newest $KEEP)"
    # Another run pruning the same directory at once makes rm report files
    # that vanished under it; what is left goes at the next run.
    rm -rf "${BACKUP_ROOT:?}/$old" 2>/dev/null || echo "WARN: $old not fully removed"
  done
fi

END=$(date +%s)
metrics="garage_backup_buckets $total
garage_backup_failed_buckets $failed
garage_backup_duration_seconds $((END - START))
garage_backup_last_run_timestamp $END
"
if [ "$failed" -eq 0 ]; then
  metrics="${metrics}backup_last_success_timestamp $END
"
fi
# Per-bucket size and quota from backup_prepare.py.
if [ -f /work/metrics.prom ]; then
  metrics="${metrics}$(cat /work/metrics.prom)
"
fi
if [ -n "${PUSHGATEWAY:-}" ]; then
  printf '%s' "$metrics" > /tmp/metrics
  wget -q -O /dev/null --post-file=/tmp/metrics \
    "$PUSHGATEWAY/metrics/job/garage-backup" || echo "WARN: Pushgateway push failed"
fi

echo "$total bucket(s), $failed failed, $((END - START)) s"
[ "$failed" -eq 0 ]
