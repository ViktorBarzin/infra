#!/bin/bash
# Tests for scripts/offsite-sync-backup.sh. No host access: the Synology is a
# local directory, and stubs on PATH stand in for ssh, curl, mountpoint and
# date. rsync is the real binary, so the per-leg numbers come from rsync's own
# --stats output. Fixtures are a few small files.
# Run: bash scripts/offsite-sync-backup.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/offsite-sync-backup.sh"
REAL_RSYNC=$(command -v rsync)
REAL_DATE=$(command -v date)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# metric <push file> <series>: the value pushed for one series, or empty.
metric() { [ -f "$1" ] && awk -v s="$2" '$1 == s { print $2 }' "$1"; }

mkbin() {
  local bin="$1/bin"
  mkdir -p "$bin"
  cat > "$bin/mountpoint" <<'EOF'
#!/bin/bash
exit 0
EOF
  # ssh: "true" is the reachability probe; any other command runs locally
  # with /volume1 mapped into the fake Synology.
  cat > "$bin/ssh" <<'EOF'
#!/bin/bash
cmd="${!#}"
# FAKE_SSH_SLEEPY=<file>: the probe fails while <file> is missing and
# creates it, as a hibernating NAS answers only after its disks spun up.
if [ "$cmd" = true ] && [ -n "${FAKE_SSH_SLEEPY:-}" ] && [ ! -e "$FAKE_SSH_SLEEPY" ]; then
  touch "$FAKE_SSH_SLEEPY"; exit 255
fi
[ "$cmd" = true ] && exit "${FAKE_SSH_RC:-0}"
[ "${FAKE_SSH_RC:-0}" = 0 ] || exit 255
exec sh -c "${cmd//\/volume1/$FAKE_REMOTE/volume1}"
EOF
  # rsync: the real binary against the fake Synology. FAKE_RSYNC_FAIL makes a
  # call whose arguments contain that text exit 23 after it ran.
  cat > "$bin/rsync" <<EOF
#!/bin/bash
args=()
for a in "\$@"; do args+=("\${a/Administrator@192.168.1.13:\/volume1/\$FAKE_REMOTE/volume1}"); done
"$REAL_RSYNC" "\${args[@]}"; rc=\$?
if [ -n "\${FAKE_APPEND:-}" ]; then echo t3-state/arrived >>"\$FAKE_APPEND"; fi
if [ -n "\${FAKE_REWRITE:-}" ]; then echo rewritten/by-another-writer >"\$FAKE_REWRITE"; fi
if [ -n "\${FAKE_RSYNC_FAIL:-}" ] && [[ " \${args[*]}" == *"\$FAKE_RSYNC_FAIL"* ]]; then
  echo "rsync error: some files/attrs were not transferred (code 23)" >&2; exit 23
fi
exit \$rc
EOF
  cat > "$bin/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_PUSH.args"
cat >> "$FAKE_PUSH"
EOF
  cat > "$bin/date" <<EOF
#!/bin/bash
[ "\${1:-}" = "+%d" ] && { echo "\$FAKE_DAY"; exit 0; }
[ "\${1:-}" = "+%Y-%m" ] && { echo "\$FAKE_MONTH"; exit 0; }
exec "$REAL_DATE" "\$@"
EOF
  cat > "$bin/nfs-changes-take" <<'EOF'
#!/bin/bash
cat "$NFS_CHANGES_LOG" >> "$OFFSITE_NFS_PENDING" && : > "$NFS_CHANGES_LOG"
EOF
  chmod +x "$bin"/*
}

# fixture <dir>: sda, NFS, NFS-SSD and a Synology that already holds last
# night's state, including this week's pvc-data/2026-52/ and this month's
# (2026-12) full passes. New tonight: two manifest files on sda (300 + 500 bytes), a
# dated cloud-buckets directory with one moved object (already on the Synology
# under current/) and one new 100-byte object, and Immich files on both NFS
# roots (700 bytes, 1100 bytes).
fixture() {
  local t="$1" s
  mkbin "$t"
  s="$t/remote/volume1/Backup/Viki"
  mkdir -p "$t/sda/pvc-data/2026-52/ns/pvc" "$t/sda/cloud-buckets/current" "$t/sda/cloud-buckets/2026-12-26" \
           "$t/nfs/immich/upload" "$t/nfs-ssd/immich/thumbs" "$t/state" "$t/offsite-state" \
           "$s/pve-backup/cloud-buckets/current" "$s/pve-backup/pvc-data/2026-52" "$s/nfs" "$s/nfs-ssd"
  echo 2026-12 > "$t/offsite-state/full-month.sda"
  echo 2026-12 > "$t/offsite-state/full-month.nfs"
  head -c 300 /dev/urandom > "$t/sda/pvc-data/2026-52/ns/pvc/a"
  head -c 500 /dev/urandom > "$t/sda/pvc-data/2026-52/ns/pvc/b"
  printf 'pvc-data/2026-52/ns/pvc/a\npvc-data/2026-52/ns/pvc/b\n' > "$t/sda/.changed-files"
  head -c 4000 /dev/urandom > "$t/sda/cloud-buckets/2026-12-26/moved"
  cp -p "$t/sda/cloud-buckets/2026-12-26/moved" "$s/pve-backup/cloud-buckets/current/moved"
  head -c 100 /dev/urandom > "$t/sda/cloud-buckets/2026-12-26/new"
  head -c 700 /dev/urandom > "$t/nfs/immich/upload/p.jpg"
  head -c 1100 /dev/urandom > "$t/nfs-ssd/immich/thumbs/p.webp"
  printf '%s\n' "$t/nfs/immich/upload/p.jpg" "$t/nfs-ssd/immich/thumbs/p.webp" \
    "$t/nfs/immich/upload/gone.jpg" "$t/nfs/other/x" > "$t/sda/.nfs-changes.log"
}

# run <dir> <day> [VAR=value ...]: run the script once; rc in <dir>/rc, the
# metrics it pushed in <dir>/push.
run() {
  local t="$1" day="$2"; shift 2
  rm -f "$t/push" "$t/push.args"
  env PATH="$t/bin:$PATH" FAKE_REMOTE="$t/remote" FAKE_PUSH="$t/push" FAKE_DAY="$day" FAKE_MONTH=2026-12 \
    OFFSITE_STATE_DIR="$t/offsite-state" \
    OFFSITE_BACKUP_ROOT="$t/sda" OFFSITE_NFS_ROOT="$t/nfs" OFFSITE_NFS_SSD_ROOT="$t/nfs-ssd" \
    NFS_MIRROR_STATE="$t/state" NFS_MIRROR_LOCKFILE="$t/state/mirror.lock" OFFSITE_LOCKFILE="$t/state/lock" OFFSITE_NFS_PENDING="$t/state/pending" \
    NFS_CHANGES_TAKE="$t/bin/nfs-changes-take" "$@" \
    bash "$SCRIPT" > "$t/out" 2>&1
  echo $? > "$t/rc"
}

leg() { metric "$1/push" "offsite_sync_leg_$2{leg=\"$3\"}"; }

# 1. Ordinary night, every leg succeeds.
T="$WORK/ok"; fixture "$T"; run "$T" 15
check "ok: exits 0" '[ "$(cat "$T/rc")" = 0 ]'
check "ok: success timestamp pushed" '[ -n "$(metric "$T/push" backup_last_success_timestamp)" ]'
check "ok: status 0 pushed" '[ "$(metric "$T/push" offsite_sync_last_status)" = 0 ]'
check "ok: preseed sent 1 file, 100 literal bytes (moved object linked)" \
  '[ "$(leg "$T" files_transferred preseed)" = 1 ] && [ "$(leg "$T" literal_bytes preseed)" = 100 ]'
check "ok: sda incremental sent 2 files, 800 bytes" \
  '[ "$(leg "$T" files_transferred sda_incremental)" = 2 ] && [ "$(leg "$T" literal_bytes sda_incremental)" = 800 ]'
check "ok: nfs Immich sent 1 file, 700 bytes" \
  '[ "$(leg "$T" files_transferred nfs_incremental)" = 1 ] && [ "$(leg "$T" literal_bytes nfs_incremental)" = 700 ]'
check "ok: nfs-ssd Immich sent 1 file, 1100 bytes" \
  '[ "$(leg "$T" files_transferred nfs_ssd_incremental)" = 1 ] && [ "$(leg "$T" literal_bytes nfs_ssd_incremental)" = 1100 ]'
check "ok: legs that did not run report ran 0" \
  '[ "$(leg "$T" ran sda_full)" = 0 ] && [ "$(leg "$T" ran nfs_full)" = 0 ] && [ "$(leg "$T" ran preseed)" = 1 ]'
check "ok: every leg has an elapsed time" \
  '[ -n "$(leg "$T" duration_seconds sda_incremental)" ] && [ -n "$(leg "$T" duration_seconds nfs_full)" ]'
check "ok: totals are the leg sums (5 files, 2700 bytes, 0 failed)" \
  '[ "$(metric "$T/push" offsite_sync_files_transferred)" = 5 ] && [ "$(metric "$T/push" offsite_sync_literal_bytes)" = 2700 ] && [ "$(metric "$T/push" offsite_sync_failed_legs)" = 0 ]'
check "ok: run duration pushed" '[ -n "$(metric "$T/push" offsite_sync_duration_seconds)" ]'
check "ok: files really reached the Synology" \
  '[ -f "$T/remote/volume1/Backup/Viki/pve-backup/pvc-data/2026-52/ns/pvc/b" ] && [ -f "$T/remote/volume1/Backup/Viki/nfs-ssd/immich/thumbs/p.webp" ]'
check "ok: manifest cleared, pending removed, marker touched" \
  '[ ! -s "$T/sda/.changed-files" ] && [ ! -e "$T/state/pending" ] && [ -e "$T/sda/.last-offsite-sync" ]'
check "ok: push is a POST, so it replaces only the names it sends" \
  '! grep -qE -- "-X *(PUT|DELETE)|--request *(PUT|DELETE)" "$T/push.args"'

# 2. The nfs-ssd Immich leg fails: no success timestamp, failure visible,
# retry state kept.
T="$WORK/fail"; fixture "$T"; run "$T" 15 FAKE_RSYNC_FAIL=Viki/nfs-ssd
check "fail: exits 1" '[ "$(cat "$T/rc")" = 1 ]'
check "fail: no success timestamp pushed" '[ -z "$(metric "$T/push" backup_last_success_timestamp)" ]'
check "fail: status 1 pushed" '[ "$(metric "$T/push" offsite_sync_last_status)" = 1 ]'
check "fail: leg marked failed with rsync's exit code" \
  '[ "$(leg "$T" failed nfs_ssd_incremental)" = 1 ] && [ "$(leg "$T" exit_code nfs_ssd_incremental)" = 23 ]'
check "fail: 1 failed leg in total" '[ "$(metric "$T/push" offsite_sync_failed_legs)" = 1 ]'
check "fail: other legs still report what they sent" '[ "$(leg "$T" literal_bytes nfs_incremental)" = 700 ]'
check "fail: manifest and pending kept for the retry, marker not touched" \
  '[ -s "$T/sda/.changed-files" ] && grep -q immich "$T/state/pending" && [ ! -e "$T/sda/.last-offsite-sync" ]'

# 3. Preseed fails: the main pass still copies the directory, so the night
# succeeds, but the failed leg is visible.
T="$WORK/preseed"; fixture "$T"; run "$T" 15 FAKE_RSYNC_FAIL=cloud-buckets/2026-12-26
check "preseed fail: exits 0" '[ "$(cat "$T/rc")" = 0 ]'
check "preseed fail: leg marked failed" '[ "$(leg "$T" failed preseed)" = 1 ] && [ "$(metric "$T/push" offsite_sync_failed_legs)" = 1 ]'

# 4. Full mode (no full pass yet this month) covers the three full legs.
T="$WORK/full"; fixture "$T"; echo 2026-11 > "$T/offsite-state/full-month.sda"; echo 2026-11 > "$T/offsite-state/full-month.nfs"
run "$T" 03
check "full: exits 0" '[ "$(cat "$T/rc")" = 0 ]'
check "full: sda full sent manifest and bucket files" '[ "$(leg "$T" ran sda_full)" = 1 ] && [ "$(leg "$T" files_transferred sda_full)" -ge 2 ]'
check "full: Immich full legs sent 700 and 1100 bytes" \
  '[ "$(leg "$T" literal_bytes nfs_full)" = 700 ] && [ "$(leg "$T" literal_bytes nfs_ssd_full)" = 1100 ]'
check "full: incremental legs did not run" '[ "$(leg "$T" ran sda_incremental)" = 0 ]'

check "full: both month markers moved to 2026-12" \
  '[ "$(cat "$T/offsite-state/full-month.sda")" = 2026-12 ] && [ "$(cat "$T/offsite-state/full-month.nfs")" = 2026-12 ]'
# Until 2026-12-28 every night of days 1-7 walked everything (42-51 min).
# Once a pass succeeded this month, the next night is incremental.
run "$T" 04
check "full: the night after a successful full pass is incremental" \
  '[ "$(leg "$T" ran sda_full)" = 0 ] && [ "$(leg "$T" ran nfs_full)" = 0 ] && [ "$(cat "$T/rc")" = 0 ]'

# 4b. A failed full pass keeps its month marker, so the next night tries
# again, also after day 7.
T="$WORK/full-fail"; fixture "$T"; echo 2026-11 > "$T/offsite-state/full-month.sda"
run "$T" 01 FAKE_RSYNC_FAIL=--delete
check "full fail: exits 1, sda marker not moved" \
  '[ "$(cat "$T/rc")" = 1 ] && [ "$(cat "$T/offsite-state/full-month.sda")" = 2026-11 ]'
run "$T" 09
check "full fail: retried on day 9, marker moved" \
  '[ "$(leg "$T" ran sda_full)" = 1 ] && [ "$(cat "$T/rc")" = 0 ] && [ "$(cat "$T/offsite-state/full-month.sda")" = 2026-12 ]'
check "full fail: the Immich legs keep their own marker and did not rerun" '[ "$(leg "$T" ran nfs_full)" = 0 ]'

# 4c. No marker (first night after this change): the full pass is due.
T="$WORK/no-marker"; fixture "$T"; rm "$T/offsite-state/full-month.sda"
run "$T" 20
check "no marker: full pass, marker written" \
  '[ "$(leg "$T" ran sda_full)" = 1 ] && [ "$(cat "$T/offsite-state/full-month.sda")" = 2026-12 ]'

# New week. daily-backup's first run of a week starts pvc-data/<week>/ as
# hard links into last week's (rsync --link-dest) and lists only what it
# wrote. Until 2026-12-28 that night walked all of /mnt/backup with -H
# (2,205 s, 3.12M entries) to rebuild those links on the Synology.
# week_fixture <dir>: sda holds 2026-51 and the new 2026-52 (file "same" a
# link into 2026-51, "chg" rewritten this week, a, b and chg listed); the
# Synology holds 2026-51.
week_fixture() {
  local t="$1" s="$1/remote/volume1/Backup/Viki/pve-backup/pvc-data"
  fixture "$t"
  rmdir "$s/2026-52"
  mkdir -p "$t/sda/pvc-data/2026-51/ns/pvc" "$s/2026-51/ns/pvc"
  head -c 6000 /dev/urandom > "$t/sda/pvc-data/2026-51/ns/pvc/same"
  ln "$t/sda/pvc-data/2026-51/ns/pvc/same" "$t/sda/pvc-data/2026-52/ns/pvc/same"
  cp -p "$t/sda/pvc-data/2026-51/ns/pvc/same" "$s/2026-51/ns/pvc/same"
  echo last-week > "$t/sda/pvc-data/2026-51/ns/pvc/chg"
  cp -p "$t/sda/pvc-data/2026-51/ns/pvc/chg" "$s/2026-51/ns/pvc/chg"
  echo this-week-new > "$t/sda/pvc-data/2026-52/ns/pvc/chg"
  echo pvc-data/2026-52/ns/pvc/chg >> "$t/sda/.changed-files"
}
syn() { echo "$1/remote/volume1/Backup/Viki/pve-backup/pvc-data/$2"; }

T="$WORK/week"; week_fixture "$T"
mkdir -p "$(syn "$T" 2026-52.prelink)/junk"   # left by a killed run
run "$T" 28
check "week: exits 0, no full walk, incremental sent only a, b and chg" \
  '[ "$(cat "$T/rc")" = 0 ] && [ "$(leg "$T" ran sda_full)" = 0 ] && [ "$(leg "$T" literal_bytes sda_incremental)" = 814 ]'
check "week: a file rewritten this week leaves last week's linked copy alone" \
  '[ "$(cat "$(syn "$T" 2026-52)/ns/pvc/chg")" = this-week-new ] && [ "$(cat "$(syn "$T" 2026-51)/ns/pvc/chg")" = last-week ]'
check "week: the new week on the Synology links last week's file" \
  '[ "$(syn "$T" 2026-52)/ns/pvc/same" -ef "$(syn "$T" 2026-51)/ns/pvc/same" ]'
check "week: the new files are there, no temp folder left" \
  '[ -f "$(syn "$T" 2026-52)/ns/pvc/b" ] && [ ! -e "$(syn "$T" 2026-52.prelink)" ] && [ ! -e "$(syn "$T" 2026-52)/junk" ]'
check "week: no full walk requested" '[ ! -e "$T/sda/.force-full-sync" ]'
run "$T" 29
check "week: the next night does not link again" '! grep -q "linking pvc-data" "$T/out" && [ "$(cat "$T/rc")" = 0 ]'

# Last week missing on the Synology: linking is impossible, walk everything.
T="$WORK/week-noprev"; week_fixture "$T"; rm -rf "$(syn "$T" 2026-51)"
run "$T" 28
check "week, no previous on the Synology: full walk rebuilds the link" \
  '[ "$(leg "$T" ran sda_full)" = 1 ] && [ "$(syn "$T" 2026-52)/ns/pvc/same" -ef "$(syn "$T" 2026-51)/ns/pvc/same" ] && [ ! -e "$T/sda/.force-full-sync" ]'

# Last week still has queued changes (a failed night): its Synology copy is
# stale, so a link would carry the stale version. Walk everything.
T="$WORK/week-queued"; week_fixture "$T"; echo pvc-data/2026-51/ns/pvc/same >> "$T/sda/.changed-files"
run "$T" 28
check "week, last week still queued: full walk" '[ "$(leg "$T" ran sda_full)" = 1 ] && [ "$(cat "$T/rc")" = 0 ]'

# A failed link falls back to a full walk, which keeps its flag until it
# succeeds.
T="$WORK/week-cpfail"; week_fixture "$T"; printf '#!/bin/bash\n[[ "$*" == *.prelink* ]] && exit 1\nexec %s "$@"\n' "$(command -v cp)" > "$T/bin/cp"; chmod +x "$T/bin/cp"
run "$T" 28 FAKE_RSYNC_FAIL=--delete
check "week, failed link and failed walk: flag kept for the next night" \
  '[ "$(cat "$T/rc")" = 1 ] && [ "$(leg "$T" failed prelink)" = 1 ] && [ -e "$T/sda/.force-full-sync" ]'
run "$T" 29
check "week, failed link: the next night walks everything and clears the flag" \
  '[ "$(leg "$T" ran sda_full)" = 1 ] && [ "$(cat "$T/rc")" = 0 ] && [ ! -e "$T/sda/.force-full-sync" ]'

# 5. Synology unreachable: no timestamp, not even 0; status 1.
T="$WORK/ssh"; fixture "$T"; run "$T" 15 FAKE_SSH_RC=255 SYNO_PROBE_PAUSE=0
check "ssh down: probe tried 3 times" '[ "$(grep -c "did not answer SSH" "$T/out")" = 2 ]'
check "ssh down: exits 1" '[ "$(cat "$T/rc")" = 1 ]'
check "ssh down: no success timestamp pushed" '[ -z "$(metric "$T/push" backup_last_success_timestamp)" ]'
check "ssh down: status 1 pushed" '[ "$(metric "$T/push" offsite_sync_last_status)" = 1 ]'

# 5b. Synology asleep: the first probe times out while its disks spin up, the
# second answers, and the night goes on as usual.
T="$WORK/sleepy"; fixture "$T"; run "$T" 15 FAKE_SSH_SLEEPY="$T/awake" SYNO_PROBE_PAUSE=0
check "nas asleep: one retry" '[ "$(grep -c "did not answer SSH" "$T/out")" = 1 ]'
check "nas asleep: exits 0" '[ "$(cat "$T/rc")" = 0 ]'
check "nas asleep: status 0 pushed" '[ "$(metric "$T/push" offsite_sync_last_status)" = 0 ]'

# 6. Immich Postgres archive folders go whole every night, even when the
# change log does not list them, and a hole in the WAL is reported.
T="$WORK/pgwal"; fixture "$T"
w="$T/nfs/immich/postgresql-wal"; mkdir -p "$w" "$T/nfs/immich/postgresql-base/20261224T130000Z"
for seg in 00000001000000100000001A 00000001000000100000001B 00000001000000100000001D 0000000100000010000000FF 000000010000001100000000; do
  echo "$seg" > "$w/$seg.zst"
done
echo label > "$w/00000001000000100000001B.00000028.backup.zst"
echo base > "$T/nfs/immich/postgresql-base/20261224T130000Z/base.tar.gz"
run "$T" 15
r="$T/remote/volume1/Backup/Viki/nfs/immich"
check "pg archive: exits 0" '[ "$(cat "$T/rc")" = 0 ]'
check "pg archive: segments and base copied without a change-log entry" \
  '[ -f "$r/postgresql-wal/00000001000000100000001D.zst" ] && [ -f "$r/postgresql-base/20261224T130000Z/base.tar.gz" ]'
check "pg archive: leg reported" '[ "$(leg "$T" ran immich_pg_archive)" = 1 ]'
check "pg archive: holes 1C and 1E..FE counted (226), across the 10/FF -> 11/00 boundary" \
  '[ "$(metric "$T/push" offsite_immich_wal_missing_segments)" = 226 ]'
check "pg archive: the first hole is named in the log" 'grep -q "missing WAL segment 00000001000000100000001C.zst" "$T/out"'
check "ok night: no archive folder, nothing missing" '[ "$(metric "$WORK/ok/push" offsite_immich_wal_missing_segments)" = 0 ] && [ "$(leg "$WORK/ok" ran immich_pg_archive)" = 0 ]'

# A mirror batch starts while volume files can still arrive. Only its
# confirmed prefix may be acknowledged and the night remains unconfirmed.
batch_fixture() {
  fixture "$1"
  mkdir -p "$1/sda/claude-sessions-backup" "$1/sda/t3-state"
  echo a > "$1/sda/claude-sessions-backup/a"
  ln "$1/sda/claude-sessions-backup/a" "$1/sda/claude-sessions-backup/b"
  echo b > "$1/sda/t3-state/arrived"
  printf '%s\n' claude-sessions-backup/a claude-sessions-backup/b >> "$1/sda/.changed-files"
}
T="$WORK/batch"; batch_fixture "$T"
run "$T" 15 OFFSITE_MIRROR_BATCH=1 FAKE_APPEND="$T/sda/.changed-files"
s="$T/remote/volume1/Backup/Viki/pve-backup"
check "batch preserves donor and link" '[ "$s/claude-sessions-backup/a" -ef "$s/claude-sessions-backup/b" ]'
check "batch leaves volume copies alone" '[ ! -e "$s/pvc-data/2026-52/ns" ] && grep -q "^pvc-data/" "$T/sda/.changed-files"'
check "batch leaves concurrent appends pending" 'grep -q "^t3-state/arrived" "$T/sda/.changed-files"'
check "batch never clears Immich or reports a complete night" '[ -s "$T/sda/.nfs-changes.log" ] && [ ! -f "$T/sda/.last-offsite-sync" ] && [ -z "$(metric "$T/push" backup_last_success_timestamp)" ]'
check "batch only removes confirmed paths" '! grep -q "^claude-sessions-backup/" "$T/sda/.changed-files"'
run "$T" 15
check "final pass includes late arrival and both volume files" '[ -f "$s/t3-state/arrived" ] && [ -f "$s/pvc-data/2026-52/ns/pvc/b" ] && [ ! -s "$T/sda/.changed-files" ]'
check "final totals include earlier batch once" '[ "$(metric "$T/push" offsite_sync_literal_bytes)" = 2704 ]'
T="$WORK/incomplete"; fixture "$T"; touch "$T/state/manifest-pending"
run "$T" 15
check "interrupted producer cannot publish success" '[ "$(cat "$T/rc")" != 0 ] && [ -s "$T/sda/.changed-files" ] && [ -z "$(metric "$T/push" backup_last_success_timestamp)" ]'
T="$WORK/batch-failure"; batch_fixture "$T"
run "$T" 15 OFFSITE_MIRROR_BATCH=1 FAKE_RSYNC_FAIL=--files-from
check "failed batch keeps its work" '[ "$(cat "$T/rc")" != 0 ] && grep -q "^claude-sessions-backup/" "$T/sda/.changed-files"'
T="$WORK/missing-donor"; batch_fixture "$T"
echo claude-sessions-backup/expired >>"$T/sda/.changed-files"
run "$T" 15 OFFSITE_MIRROR_BATCH=1
check "missing donor requires full reconciliation" '[ -e "$T/sda/.force-full-sync" ] && [ -s "$T/sda/.changed-files" ]'
run "$T" 15
check "reconstruction restores links and clears flag" '[ "$(leg "$T" ran sda_full)" = 1 ] && [ ! -e "$T/sda/.force-full-sync" ]'
T="$WORK/batch-full"; batch_fixture "$T"; touch "$T/sda/.force-full-sync"
run "$T" 15 OFFSITE_MIRROR_BATCH=1
check "batch cannot start a full pass or remove the flag" '[ -f "$T/sda/.force-full-sync" ] && [ -s "$T/sda/.changed-files" ] && [ ! -e "$T/remote/volume1/Backup/Viki/pve-backup/pvc-data/2026-52/ns" ]'

# A writer that rewrites the queue instead of appending makes the
# acknowledgement refuse. The night must still report its failure.
T="$WORK/rewrite"; fixture "$T"
run "$T" 15 FAKE_REWRITE="$T/sda/.changed-files"
check "rewritten queue: exits 1" '[ "$(cat "$T/rc")" = 1 ]'
check "rewritten queue: status 1 pushed, no success timestamp" \
  '[ "$(metric "$T/push" offsite_sync_last_status)" = 1 ] && [ -z "$(metric "$T/push" backup_last_success_timestamp)" ]'
check "rewritten queue: the other writer's line is kept" 'grep -q "^rewritten/by-another-writer" "$T/sda/.changed-files"'

# NAS disk health: the newest DSM daily disk report becomes per-disk gauges.
T="$WORK/disks"; fixture "$T"; mkdir -p "$T/reports"
echo '{"disks":[{"path":"/dev/sda","serial":"OLD","smart_attr":[],"hibernation":{"hibernation":1}}]}' > "$T/reports/data-2026-12-29.json"
cat > "$T/reports/data-2026-12-30.json" <<'JSON'
{"disks":[{"path":"/dev/sda","serial":"V8GDRHLR  ","hibernation":{"deepsleep":0,"hibernation":23431},
 "smart_attr":[["4","091","091","000","37565"],["5","100","100","005","0"],["9","092","092","000","60215"],
  ["194","157","157","000","39 (Min/Max 18/49)"],["197","100","100","000","2"],["198","100","100","000","0"],["199","200","200","000","0"]],
 "smart_test_log":[{"result":"smart_complete","time":"2023/03/10 00:00:01","type":"quick"},
  {"result":"smart_complete","time":"2023/02/10 00:00:11","type":"quick"}]}]}
JSON
run "$T" 15 SYNO_DISK_REPORTS="$T/reports"
D='{disk="sda",serial="V8GDRHLR"}'
check "disks: newest report's counters pushed" \
  '[ "$(metric "$T/push" "nas_disk_start_stop_count$D")" = 37565 ] && [ "$(metric "$T/push" "nas_disk_power_on_hours$D")" = 60215 ] && [ "$(metric "$T/push" "nas_disk_pending_sectors$D")" = 2 ]'
check "disks: temperature is the current value, not Min/Max" '[ "$(metric "$T/push" "nas_disk_temperature_celsius$D")" = 39 ]'
check "disks: hibernation count and last self-test pushed" \
  '[ "$(metric "$T/push" "nas_disk_hibernations$D")" = 23431 ] && [ "$(metric "$T/push" "nas_disk_last_selftest_timestamp_seconds$D")" = 1678406401 ]'
check "disks: backup still succeeds" '[ "$(cat "$T/rc")" = 0 ]'
run "$T" 15 SYNO_DISK_REPORTS="$T/missing"
check "disks: no report skips the gauges, backup still succeeds" \
  '[ "$(cat "$T/rc")" = 0 ] && ! grep -q nas_disk_ "$T/push"'

echo
[ "$fails" = 0 ] && echo "all passed" || echo "$fails failed"
[ "$fails" = 0 ]
