#!/bin/bash
# Tests for scripts/nfs-mirror.sh's sync manifest. Local directories stand
# in for /srv/nfs (SRC), /mnt/backup (DST) and the Synology (SYN). After each
# mirror run the test copies DST to SYN the way offsite-sync-backup Step 1's
# incremental pass does (rsync -rltH --files-from=<manifest>) and checks that
# SYN then matches DST: same files, same bytes, same hard-link groups.
# mountpoint and curl are stubs. No host access.
# Run: bash scripts/nfs-mirror.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }

SRC=$WORK/nfs
DST=$WORK/backup
SYN=$WORK/synology
MANIFEST=$DST/.changed-files
mkdir -p "$WORK/bin" "$SRC" "$DST" "$SYN"

cat >"$WORK/bin/mountpoint" <<'STUB'
#!/bin/bash
exit 0
STUB
cat >"$WORK/bin/curl" <<'STUB'
#!/bin/bash
cat >/dev/null
exit 0
STUB
chmod +x "$WORK/bin/mountpoint" "$WORK/bin/curl"

run_mirror() { # -> rc of nfs-mirror; its log is in $WORK/log
  (
    export PATH="$WORK/bin:$PATH" LC_ALL=C
    export NFS_MIRROR_SRC="$SRC/" NFS_MIRROR_DST="$DST/"
    export NFS_MIRROR_LOG="$WORK/log" NFS_MIRROR_LOCKFILE="$WORK/lock"
    export NFS_MIRROR_PUSHGATEWAY=http://stub NFS_MIRROR_STATE="$WORK/state"
    export NFS_CHANGES_TAKE="$HERE/nfs-changes-take.sh"
    export NFS_CHANGES_INBOX="$WORK/take/inbox" NFS_CHANGES_LOCK="$WORK/take/lock"
    export OFFSITE_NFS_PENDING="$WORK/take/offsite.pending"
    # Every night a full walk: the incremental mode has its own tests in
    # nfs-mirror-incremental.test.sh.
    bash "$HERE/nfs-mirror.sh" --full
  ) >/dev/null 2>&1
}

# offsite-sync-backup Step 1, incremental mode, with its flags. Empties the
# manifest afterwards, as Step 1 does.
run_step1() {
  rsync -rltH --chmod=Du=rwx,Dgo=rx,Fu=rw,Fog=r --files-from="$MANIFEST" \
    "$DST/" "$SYN/" || echo "step1 rsync rc=$?"
  : >"$MANIFEST"
}

# Step 1, full mode: what the Synology holds after a full walk.
full_walk() {
  rsync -rltH --delete --exclude='.changed-files*' "$DST/" "$SYN/"
}

# tree <root> [<path list>]: one line per regular file or symlink of <root>
# under chrome-service-backup/, cloud-buckets/ and app/: path, md5, the number
# of listed paths sharing its inode, and the first such path. With a path
# list, only those paths are counted, so SYN can be compared to DST while it
# still holds a generation the incremental pass does not delete.
tree() {
  local root=$1 only=${2:-}
  (cd "$root" && find chrome-service-backup cloud-buckets app \
      \( -type f -o -type l \) -printf '%i\t%p\n' 2>/dev/null) |
    sort -t"$(printf '\t')" -k2 |
    if [ -n "$only" ]; then awk -F'\t' 'NR==FNR{keep[$0]=1; next} keep[$2]' "$only" -; else cat; fi |
    while IFS=$'\t' read -r ino p; do
      if [ -L "$root/$p" ]; then sum="-> $(readlink "$root/$p")"
      else sum=$(md5sum <"$root/$p" | cut -c1-12); fi
      printf '%s\t%s\t%s\n' "$ino" "$p" "$sum"
    done |
    awk -F'\t' '{ino[NR]=$1; p[NR]=$2; s[NR]=$3; n[$1]++; if (!($1 in first)) first[$1]=$2}
      END {for (i=1; i<=NR; i++) printf "%s %s links=%d group=%s\n", p[i], s[i], n[ino[i]], first[ino[i]]}'
}
paths_of() { (cd "$1" && find chrome-service-backup cloud-buckets app \( -type f -o -type l \) -printf '%p\n' 2>/dev/null | sort); }

same_as_dst() { # <label>
  paths_of "$DST" >"$WORK/dst.paths"
  tree "$DST" >"$WORK/dst.tree"
  tree "$SYN" "$WORK/dst.paths" >"$WORK/syn.tree"
  if diff -u "$WORK/dst.tree" "$WORK/syn.tree" >"$WORK/diff"; then
    ok "$1"
  else
    bad "$1"; head -20 "$WORK/diff"
  fi
}

# chrome_gen <name> <changed file>...: one chrome-service-backup generation,
# made the way the CronJob makes it: rsync -aH --link-dest=<previous> from the
# profile, so unchanged files are hard links to the previous generation.
PROFILE=$WORK/profile
mkdir -p "$PROFILE/chromium-data/Default"
for i in $(seq 1 30); do echo "state $i" >"$PROFILE/chromium-data/Default/f$i"; done
ln -s Default "$PROFILE/chromium-data/Profile"
CB=$SRC/chrome-service-backup
mkdir -p "$CB"
chrome_gen() {
  local name=$1; shift
  local f; for f in "$@"; do echo "$name" >>"$PROFILE/chromium-data/Default/$f"; done
  local prev; prev=$(find "$CB" -mindepth 1 -maxdepth 1 -type d | sort | tail -1)
  rsync -aH --delete ${prev:+--link-dest="$prev"} "$PROFILE/" "$CB/$name/"
}

# Cloud bucket backups: current/ plus dated folders of objects garage-backup
# moved out of current/.
GB=$SRC/cloud-buckets
mkdir -p "$GB/current/b1" "$SRC/app"
for i in $(seq 1 10); do echo "object $i" >"$GB/current/b1/o$i"; done
echo "plain file" >"$SRC/app/data.txt"

# --- night 0: first mirror, then a full walk puts it all on the Synology ---
chrome_gen 2026_11_01_12
for d in 2 3 4 5 6 7 8; do chrome_gen "2026_11_0${d}_12" "f$d"; done
run_mirror; rc=$?
[ "$rc" -eq 0 ] && ok "first mirror exits 0" || bad "first mirror exits 0 (rc=$rc)"
full_walk; : >"$MANIFEST"
same_as_dst "full walk: Synology equals sda"

# --- night 1: two new generations, the oldest pruned, garage moved objects ---
chrome_gen 2026_11_09_12 f9
chrome_gen 2026_11_10_12 f10 f11
echo "brand new" >"$PROFILE/chromium-data/Default/g1"
chrome_gen 2026_11_11_12
rm -rf "$CB/2026_11_01_12"
mkdir -p "$GB/2026-11-11/b1"
mv "$GB/current/b1/o1" "$GB/2026-11-11/b1/o1"       # deleted object
cp -p "$GB/current/b1/o2" "$GB/2026-11-11/b1/o2"    # overwritten object:
echo "object 2, v2" >"$GB/current/b1/o2"            #   old copy moved out
echo "never in current" >"$GB/2026-11-11/b1/o99"    # no match in current/
echo "здравей" >"$SRC/app/здравей.txt"               # UTF-8 name, C locale
ln -s data.txt "$SRC/app/link"
echo "more" >>"$SRC/app/data.txt"
run_mirror; rc=$?
[ "$rc" -eq 0 ] && ok "second mirror exits 0" || bad "second mirror exits 0 (rc=$rc)"

lines=$(wc -l <"$MANIFEST")
# find -cnewer listed every path of every inode that gained a link: the 30
# profile files in all 10 generations, 300+ lines. Now: the 3 new generations
# (3 x 31), at most one older path per hard-link group (31), 3 app and 4
# cloud-buckets files. An older generation appears only through the one file
# that changed in it, the first path of that file's group.
old=$(grep '^chrome-service-backup/2026_11_03_12/' "$MANIFEST" | grep -v '/f3$')
[ -z "$old" ] && ok "manifest skips old-generation paths that only gained hard links" \
  || bad "manifest skips old-generation paths that only gained hard links: $old"
if [ "$lines" -le 131 ]; then ok "manifest is small ($lines lines)"; else bad "manifest is small ($lines lines)"; fi
grep -qx 'app/здравей.txt' "$MANIFEST" && ok "UTF-8 name listed unescaped" || bad "UTF-8 name listed unescaped"
grep -qx 'app/link' "$MANIFEST" && ok "new symlink listed" || bad "new symlink listed"
if [ "$(sort "$MANIFEST" | uniq -d | wc -l)" -eq 0 ]; then ok "manifest has no duplicates"; else bad "manifest has no duplicates"; fi

# The Synology's own pre-seed of the dated folder is not run here, as if it
# failed: the incremental pass alone must still complete the folder.
run_step1
same_as_dst "incremental: Synology equals sda, hard links included"
n=$(stat -c %h "$SYN/chrome-service-backup/2026_11_11_12/chromium-data/Default/f20")
m=$(stat -c %h "$DST/chrome-service-backup/2026_11_11_12/chromium-data/Default/f20")
# The Synology still holds the pruned 2026_11_01_12 until its next full walk.
[ "$n" -eq $((m + 1)) ] && ok "unchanged file is one inode on the Synology (links $n = sda $m + pruned gen)" \
  || bad "unchanged file is one inode on the Synology (links $n, sda $m)"
full_walk
n=$(stat -c %h "$SYN/chrome-service-backup/2026_11_11_12/chromium-data/Default/f20")
[ "$n" -eq "$m" ] && ok "after the next full walk link counts equal sda ($n)" || bad "after the next full walk link counts equal sda ($n vs $m)"
same_as_dst "after the next full walk: Synology equals sda"
: >"$MANIFEST"

# --- night 2: nothing changed ---
run_mirror
lines=$(wc -l <"$MANIFEST")
[ "$lines" -eq 0 ] && ok "nothing changed: manifest stays empty" || bad "nothing changed: manifest stays empty ($lines lines)"

# --- night 3: a dump still being written ---
# The postgresql and mysql backup Jobs write each dump under a .part name and
# rename it when complete. A .part is a dump still being written (or one whose
# Job died), so the mirror must not copy it (2026-12-27: nfs-mirror started
# while pg_dump still wrote wrongmove's 4.5 GB dump in place).
mkdir -p "$SRC/postgresql-backup/per-db/wrongmove" "$SRC/mysql-backup/per-db/app"
echo done >"$SRC/postgresql-backup/per-db/wrongmove/dump_2026_12_26_00_00.dump"
echo half >"$SRC/postgresql-backup/per-db/wrongmove/dump_2026_12_27_00_00.dump.part"
echo half >"$SRC/mysql-backup/per-db/app/dump_2026_12_27_00_00.sql.gz.part"
run_mirror
[ -f "$DST/postgresql-backup/per-db/wrongmove/dump_2026_12_26_00_00.dump" ] \
  && ok "a finished dump is mirrored" || bad "a finished dump is mirrored"
[ ! -e "$DST/postgresql-backup/per-db/wrongmove/dump_2026_12_27_00_00.dump.part" ] \
  && [ ! -e "$DST/mysql-backup/per-db/app/dump_2026_12_27_00_00.sql.gz.part" ] \
  && ok "a dump still being written (.part) is not mirrored" || bad "a dump still being written (.part) is not mirrored"

# --- night 4: the Postgres WAL archive bucket ---
# The SQLite sidecar excludes (*-wal) also matched the directory
# cloud-buckets/current/pg-cluster-v18-wal, so the main Postgres WAL archive
# never reached sda or the Synology (found 2026-12-28, 38 GB missing).
mkdir -p "$GB/current/pg-cluster-v18-wal/wals/0000000100000001"
echo seg >"$GB/current/pg-cluster-v18-wal/wals/0000000100000001/000000010000000100000002.zst"
echo side >"$SRC/app/queue.db-wal"
run_mirror
[ -f "$DST/cloud-buckets/current/pg-cluster-v18-wal/wals/0000000100000001/000000010000000100000002.zst" ] \
  && ok "a directory named *-wal is mirrored" || bad "a directory named *-wal is mirrored"
[ ! -e "$DST/app/queue.db-wal" ] && ok "a SQLite -wal file is still left out" || bad "a SQLite -wal file is still left out"

# --- night 5: Lidarr's music and its soulseek downloads ---
# Re-downloadable, so Viktor chose not to back them up (2026-12-28): 5.4 GB
# and 1.7 GB on sda. Lidarr's database and config still are.
L=$SRC/servarr/lidarr
mkdir -p "$L/music/Artist/Album" "$L/soulseek/complete" "$L/Backups/scheduled"
echo flac >"$L/music/Artist/Album/01.flac"
echo flac >"$L/soulseek/complete/02.flac"
echo db >"$L/lidarr.db"; echo cfg >"$L/config.xml"; echo zip >"$L/Backups/scheduled/lidarr_backup.zip"
run_mirror
[ ! -e "$DST/servarr/lidarr/music/Artist/Album/01.flac" ] && [ ! -e "$DST/servarr/lidarr/soulseek/complete/02.flac" ] \
  && ok "Lidarr's music and soulseek downloads are not mirrored" || bad "Lidarr's music and soulseek downloads are not mirrored"
[ -f "$DST/servarr/lidarr/lidarr.db" ] && [ -f "$DST/servarr/lidarr/config.xml" ] && [ -f "$DST/servarr/lidarr/Backups/scheduled/lidarr_backup.zip" ] \
  && ok "Lidarr's database, config and backups are mirrored" || bad "Lidarr's database, config and backups are mirrored"
# The excludes leave a copy already on sda in place: rsync --delete skips
# excluded paths, and the mirror passes no --delete-excluded.
mkdir -p "$DST/servarr/lidarr/music/Old"; echo old >"$DST/servarr/lidarr/music/Old/03.flac"
run_mirror
[ -f "$DST/servarr/lidarr/music/Old/03.flac" ] && ok "a copy of an excluded path already on sda is left alone" \
  || bad "a copy of an excluded path already on sda is left alone"

# --- nights 6+: Home Assistant Sofia backups leave the host once a week ---
# HA writes a full backup every night and keeps 3 on NFS. Viktor chose one
# off-host copy a week (2026-12-30): sda keeps this week's and last week's.
HA=$SRC/ha-sofia-backup
mkdir -p "$HA"
ha_night() { # <day>: HA writes that day's backup and keeps the newest 3
  local f="$HA/automatic_backup_2026_12_3_day-$(printf %02d "$1").tar"
  echo "backup of day $1" >"$f"
  touch -d "2027-01-01 05:30 UTC + $1 days" "$f"
  ls -1t "$HA"/automatic_backup_* | tail -n +4 | xargs -r rm --
}
ha_on_sda() { (cd "$DST/ha-sofia-backup" 2>/dev/null && ls -1 automatic_backup_* 2>/dev/null | sed 's/.*day-//; s/\.tar//' | tr '\n' ' '); }
echo manual >"$HA/pre_updates_2026_12_07.tar"
for d in 1 2 3; do ha_night "$d"; done
: >"$MANIFEST"
run_mirror
[ "$(ha_on_sda)" = "03 " ] && ok "first HA copy: only the newest backup" || bad "first HA copy: only the newest backup (sda: $(ha_on_sda))"
grep -qx 'ha-sofia-backup/automatic_backup_2026_12_3_day-03.tar' "$MANIFEST" \
  && ok "the weekly HA copy is in the Synology manifest" || bad "the weekly HA copy is in the Synology manifest"
[ -f "$DST/ha-sofia-backup/pre_updates_2026_12_07.tar" ] && ok "a hand-made HA backup is mirrored as before" \
  || bad "a hand-made HA backup is mirrored as before"
for d in 4 5 6 7 8 9; do ha_night "$d"; run_mirror; done
[ "$(ha_on_sda)" = "03 " ] && ok "no HA copy until a week has passed" || bad "no HA copy until a week has passed (sda: $(ha_on_sda))"
ha_night 10; run_mirror
[ "$(ha_on_sda)" = "03 10 " ] && ok "a week later: the new HA backup is copied, last week's kept" \
  || bad "a week later: the new HA backup is copied, last week's kept (sda: $(ha_on_sda))"
for d in 11 12 13 14 15 16 17; do ha_night "$d"; run_mirror; done
[ "$(ha_on_sda)" = "10 17 " ] && ok "two weeks later: sda holds the last two weekly HA backups" \
  || bad "two weeks later: sda holds the last two weekly HA backups (sda: $(ha_on_sda))"

# --- speedtest-tracker's logs are not backed up ---
mkdir -p "$SRC/speedtest/log" "$SRC/speedtest/.config"
echo line >"$SRC/speedtest/log/laravel.log"; echo cfg >"$SRC/speedtest/.config/app"
run_mirror
[ ! -e "$DST/speedtest/log/laravel.log" ] && [ -f "$DST/speedtest/.config/app" ] \
  && ok "speedtest's logs are not mirrored, its config is" || bad "speedtest's logs are not mirrored, its config is"

echo
if [ "$fails" -eq 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
