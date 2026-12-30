#!/bin/bash
# Tests for sqlite_copy in scripts/daily-backup.sh. No host access: builds
# small SQLite files in a temp dir. Needs sqlite3 and python3.
# Run: bash scripts/daily-backup.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'chmod -R u+w "$WORK"; rm -rf "$WORK"' EXIT

fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }

# The volume list shared with lvm-pvc-snapshot.
export PVC_BACKUP_POLICY="$HERE/pvc-backup-policy.sh"
# shellcheck source=daily-backup.sh
DAILY_BACKUP_SOURCE_ONLY=1 . "$HERE/daily-backup.sh"
set +e   # daily-backup.sh turns on errexit; these checks read return codes
export SQLITE_TIMEOUT=10

# snapshot_db <dir> <wal-rows>: a WAL-mode database of 2000 rows (about 500
# pages) as an LVM snapshot catches it while the app has it open: the -shm
# the app wrote, <wal-rows> more rows not yet checkpointed in the -wal, and
# the directory read-only. On 2026-12-25 this state made `.backup` loop until
# its timeout for calibre app.db, navidrome and immich-memories, 5 minutes
# each.
snapshot_db() {
  mkdir -p "$1"
  (cd "$1" && python3 -I -c '
import os, shutil, sqlite3, sys
c = sqlite3.connect("app.db")
c.execute("pragma journal_mode=wal"); c.execute("pragma wal_autocheckpoint=0")
c.execute("create table t(x)")
c.executemany("insert into t values (?)", [("x" * 1000,)] * 2000); c.commit()
c.execute("pragma wal_checkpoint(TRUNCATE)")
c.executemany("insert into t values (?)", [("y" * 1000,)] * int(sys.argv[1])); c.commit()
for s in ("", "-wal", "-shm"): shutil.copy("app.db" + s, "snap" + s)
c.close()
for s in ("", "-wal", "-shm"): os.replace("snap" + s, "app.db" + s)
' "$2")
  chmod a-w "$1" "$1"/*
}

rows() { sqlite3 "$1" 'select count(*) from t' 2>/dev/null; }

# 1. Snapshot with an empty WAL: copy finishes fast and has every row.
snapshot_db "$WORK/s1" 0
start=$(date +%s)
sqlite_copy "$WORK/s1/app.db" "$WORK/out1.db"; rc=$?
took=$(($(date +%s) - start))
[ "$rc" = 0 ] && ok "empty WAL: copy succeeds" || bad "empty WAL: rc=$rc after ${took}s"
[ "$took" -lt 5 ] && ok "empty WAL: done in ${took}s" || bad "empty WAL: took ${took}s"
[ "$(rows "$WORK/out1.db")" = 2000 ] && ok "empty WAL: 2000 rows" || bad "empty WAL: rows=$(rows "$WORK/out1.db")"

# 2. Snapshot with committed rows still in the WAL: the copy includes them.
snapshot_db "$WORK/s2" 300
sqlite_copy "$WORK/s2/app.db" "$WORK/out2.db"; rc=$?
[ "$rc" = 0 ] && ok "WAL rows: copy succeeds" || bad "WAL rows: rc=$rc"
[ "$(rows "$WORK/out2.db")" = 2300 ] && ok "WAL rows: 2300 rows" || bad "WAL rows: rows=$(rows "$WORK/out2.db")"

# 3. Last night's copy and its leftovers are in the way: they are replaced.
printf 'old' >"$WORK/out3.db"; printf 'x' >"$WORK/out3.db-journal"; printf 'x' >"$WORK/out3.db-wal"
sqlite_copy "$WORK/s1/app.db" "$WORK/out3.db"; rc=$?
[ "$rc" = 0 ] && ok "existing dest: copy succeeds" || bad "existing dest: rc=$rc"
[ "$(rows "$WORK/out3.db")" = 2000 ] && ok "existing dest: 2000 rows" || bad "existing dest: rows=$(rows "$WORK/out3.db")"
[ ! -e "$WORK/out3.db-journal" ] && [ ! -e "$WORK/out3.db-wal" ] && ok "existing dest: no stale journal or WAL" || bad "existing dest: stale journal or WAL left"

# 3b. A WAL-mode database the app had closed: no -wal or -shm beside it. On
# the read-only snapshot SQLite cannot create the -shm a WAL read needs, so
# VACUUM INTO failed with "unable to open database file (14)" for 7 databases
# on 2026-12-28 and they took the slower raw-copy path.
mkdir -p "$WORK/s6"
sqlite3 "$WORK/s6/app.db" 'pragma journal_mode=wal; create table t(x); insert into t values (1),(2),(3);' >/dev/null
chmod a-w "$WORK/s6" "$WORK/s6"/*
sqlite_copy "$WORK/s6/app.db" "$WORK/out6.db"; rc=$?
[ "$rc" = 0 ] && ok "closed WAL db: copy succeeds" || bad "closed WAL db: rc=$rc err=${SQLITE_ERROR:-}"
[ "${SQLITE_METHOD:-}" = vacuum ] && ok "closed WAL db: VACUUM INTO works" || bad "closed WAL db: method=${SQLITE_METHOD:-} err=${SQLITE_ERROR:-}"
[ "$(sqlite3 "$WORK/out6.db" 'select count(*) from t')" = 3 ] && ok "closed WAL db: 3 rows" || bad "closed WAL db: rows wrong"

# 4. VACUUM INTO fails (stderr kept): the copy falls back to the raw .db
# with its -wal, replays the committed WAL rows, checks the result and
# publishes it. The raw .db alone would lose the 300 rows in the -wal.
mkdir -p "$WORK/bin"
cat >"$WORK/bin/sqlite3" <<'STUB'
#!/bin/bash
case "$*" in *"VACUUM INTO"*) echo "Error: stub refuses VACUUM INTO" >&2; exit 1 ;; esac
exec /usr/bin/sqlite3 "$@"
STUB
chmod +x "$WORK/bin/sqlite3"
PATH="$WORK/bin:$PATH" sqlite_copy "$WORK/s2/app.db" "$WORK/out4.db"; rc=$?
[ "$rc" = 0 ] && ok "VACUUM fails: raw copy with WAL succeeds" || bad "VACUUM fails: rc=$rc err=${SQLITE_ERROR:-}"
[ "$(rows "$WORK/out4.db")" = 2300 ] && ok "VACUUM fails: the WAL's 2300 rows are in the copy" || bad "VACUUM fails: rows=$(rows "$WORK/out4.db")"
[ "${SQLITE_METHOD:-}" = raw+wal ] && ok "VACUUM fails: method raw+wal" || bad "VACUUM fails: method=${SQLITE_METHOD:-}"
grep -q 'stub refuses VACUUM INTO' <<<"${SQLITE_ERROR:-}" && ok "VACUUM fails: its error is kept" || bad "VACUUM fails: error=${SQLITE_ERROR:-}"
[ ! -e "$WORK/out4.db-wal" ] && [ ! -e "$WORK/out4.db.partial" ] && ok "VACUUM fails: no -wal or staging file left" || bad "VACUUM fails: leftovers: $(echo "$WORK"/out4*)"

# 5. A corrupt database: nothing is published and the last verified copy
# stays as it was.
mkdir -p "$WORK/s5"
{ printf 'SQLite format 3\0'; head -c 8192 /dev/urandom; } >"$WORK/s5/app.db"
cp "$WORK/out1.db" "$WORK/out5.db"; before=$(md5sum <"$WORK/out5.db")
sqlite_copy "$WORK/s5/app.db" "$WORK/out5.db"; rc=$?
[ "$rc" != 0 ] && ok "corrupt db: copy fails" || bad "corrupt db: rc=0 method=${SQLITE_METHOD:-}"
[ "$(md5sum <"$WORK/out5.db")" = "$before" ] && ok "corrupt db: last verified copy kept" || bad "corrupt db: last copy changed"
[ -n "${SQLITE_ERROR:-}" ] && ok "corrupt db: error reported" || bad "corrupt db: no error"
[ ! -e "$WORK/out5.db.partial" ] && ok "corrupt db: no staging file left" || bad "corrupt db: staging left"

# 6. rsync --stats: the bytes rsync wrote, not the size of the tree.
printf 'Number of files: 3\nLiteral data: 1,234,567 bytes\nMatched data: 0 bytes\n' >"$WORK/stats"
[ "$(rsync_literal_bytes "$WORK/stats")" = 1234567 ] && ok "rsync stats: literal bytes parsed" || bad "rsync stats: $(rsync_literal_bytes "$WORK/stats")"
printf '>f+++++++++ a\n' >"$WORK/stats"
[ -z "$(rsync_literal_bytes "$WORK/stats")" ] && ok "rsync stats: none after a kill" || bad "rsync stats: invented $(rsync_literal_bytes "$WORK/stats")"

# Nextcloud's copy leaves out what Nextcloud rebuilds: the app code in html/
# (the image reinstalls it), the installed apps in custom_apps/ (occ
# app:install fetches them again) and the preview thumbnails. They were
# 11,286 + 136k of its 155k files, which took 406 s to walk on 2026-12-28 for
# 0 changed bytes. Run through real rsync so the patterns are checked, with
# an old copy of the excluded files already in the destination.
N=$WORK/nc; mkdir -p "$N/src/html/apps" "$N/src/custom_apps/calendar" "$N/src/data/appdata_oc1/preview/1" "$N/src/data/admin/files/custom_apps" "$N/src/config" "$N/dst/html" "$N/dst/custom_apps/tasks"
touch "$N/src/html/apps/a.php" "$N/src/custom_apps/calendar/app.php" "$N/src/data/appdata_oc1/preview/1/p.jpg" "$N/src/data/admin/files/doc.txt" \
  "$N/src/data/admin/files/custom_apps/notes.txt" "$N/src/config/config.php" "$N/dst/html/old.php" "$N/dst/custom_apps/tasks/old.php"
mapfile -t filt < <(pvc_rsync_filters nextcloud/nextcloud-data-encrypted)
rsync -a --delete "${filt[@]}" "$N/src/" "$N/dst/"
[ -f "$N/dst/data/admin/files/doc.txt" ] && [ -f "$N/dst/config/config.php" ] && ok "nextcloud: files and config copied" || bad "nextcloud: user files missing: $(cd "$N/dst" && find . -type f)"
[ -f "$N/dst/data/admin/files/custom_apps/notes.txt" ] && ok "nextcloud: a user folder named custom_apps is copied" || bad "nextcloud: user's custom_apps folder left out"
[ ! -e "$N/dst/html" ] && [ ! -e "$N/dst/custom_apps" ] && [ ! -e "$N/dst/data/appdata_oc1/preview" ] && ok "nextcloud: html, custom_apps and previews left out, old copies removed" || bad "nextcloud: excluded paths copied: $(cd "$N/dst" && find . -type f)"
# Paperless's copy leaves out its search index, which `document_index
# reindex` rebuilds; its merges rewrote 0.51 GB on 2026-12-30.
P=$WORK/pl; mkdir -p "$P/src/index" "$P/src/media/documents/originals" "$P/src/data/index" "$P/dst/index"
touch "$P/src/index/_MAIN_1.toc" "$P/src/media/documents/originals/0001.pdf" "$P/src/data/index/keep" "$P/dst/index/_MAIN_0.toc"
mapfile -t filt < <(pvc_rsync_filters paperless-ngx/paperless-ngx-data-encrypted)
rsync -a --delete "${filt[@]}" "$P/src/" "$P/dst/"
[ -f "$P/dst/media/documents/originals/0001.pdf" ] && [ -f "$P/dst/data/index/keep" ] && ok "paperless: documents and other index folders copied" || bad "paperless: files missing: $(cd "$P/dst" && find . -type f)"
[ ! -e "$P/dst/index" ] && ok "paperless: search index left out, old copy removed" || bad "paperless: index copied: $(cd "$P/dst" && find . -type f)"
[ -z "$(pvc_rsync_filters forgejo/forgejo-data-encrypted)" ] && ok "other volumes: no filters" || bad "forgejo filters: $(pvc_rsync_filters forgejo/forgejo-data-encrypted)"

# The databases of a Chromium profile are not exported: the profile's raw
# files are in pvc-data, and no one restores one database of a browser
# profile on its own. 19 of the 54 exports on 2026-12-28. Other volumes keep
# every database, wherever it sits.
for p in "proxy/proxy-profile-vbarzin-gmail-com-5f8bbfba Default/heavy_ad_intervention_opt_out.db" \
         "proxy/proxy-profile-vbarzin-gmail-com-5f8bbfba profile/Default/declarative_performance_observer.db" \
         "proxy/proxy-profile-vbarzin-gmail-com-5f8bbfba profile/first_party_sets.db" \
         "proxy/proxy-profile-x first_party_sets.db" \
         "chrome-emo/chrome-emo-profile-encrypted chromium-data/Default/heavy_ad_intervention_opt_out.db" \
         "chrome-service/chrome-service-profile-encrypted .pki/nssdb/cert9.db"; do
  set -- $p
  sqlite_export_wanted "$1" "$2" && bad "browser db exported: $1 $2" || ok "browser db skipped: $1 $2"
done
for p in "frigate/frigate-config-encrypted frigate.db" "demo/a Default/app.db" "proxy/proxy-profile-x notes.db"; do
  set -- $p
  sqlite_export_wanted "$1" "$2" && ok "db exported: $1 $2" || bad "db skipped: $1 $2"
done
set --

# --- The whole script, against stubs -----------------------------------
# A host with three PVC origins: A has a snapshot from this run, B's
# snapshot failed in this run, and C (an excluded cache) only has a
# snapshot from an earlier run. lvs lists all of them, as the host did on
# 2026-12-27 when daily-backup read two Dec 26 Renovate snapshots.
E=$WORK/e2e; mkdir -p "$E/bin" "$E/root" "$E/mnt" "$E/fix"
A=vm-9999-pvc-aaa; B=vm-9999-pvc-bbb; C=vm-9999-pvc-ccc
# G: garage-data, listed in scripts/pvc-backup-policy.sh with its snapshot
# kept, so it is in the inventory but never copied.
G=vm-9999-pvc-ggg
TS=$(date +%Y%m%d_%H%M); OLD=20261101_0100
mkdir -p "$E/fix/${A}_snap_$TS/data" "$E/fix/${C}_snap_$OLD"
head -c 10000 /dev/zero >"$E/fix/${A}_snap_$TS/data/blob"
snapshot_db "$E/fix/${A}_snap_$TS/data/db" 300
chmod -R u+w "$E/fix"
chmod 600 "$E/fix/${A}_snap_$TS/data/db/app.db"
echo stale >"$E/fix/${C}_snap_$OLD/old"
inventory() { # <epoch>
  printf '# lvm-pvc-snapshot inventory v1\nrun\t%s\t%s\n' "$TS" "$1"
  printf 'snap\tpve\t%s\t%s_snap_%s\nfailed\tsas\t%s\t-\nend\t2\n' "$A" "$A" "$TS" "$B"
}
cat >"$E/bin/lvs" <<STUB
#!/bin/bash
echo "lvs \$*" >>"$E/calls"
printf '  %s\n' $A ${A}_snap_$TS $C ${C}_snap_$OLD $B
STUB
cat >"$E/bin/vgs" <<STUB
#!/bin/bash
echo "vgs \$*" >>"$E/calls"
STUB
cat >"$E/bin/kubectl" <<STUB
#!/bin/bash
echo "kubectl \$*" >>"$E/calls"
pv() { printf '{"spec":{"csi":{"volumeHandle":"pve/pve/local-lvm/%s"},"claimRef":{"namespace":"%s","name":"%s"}}}' "\$1" "\$2" "\$3"; }
echo "{\"items\":[\$(pv $A demo a),\$(pv $B demo b),\$(pv $C renovate renovate-apps-cache),\$(pv $G garage garage-data-encrypted)]}"
STUB
cat >"$E/bin/mount" <<STUB
#!/bin/bash
echo "mount \$*" >>"$E/calls"
dev=\${@: -2:1}; mnt=\${@: -1}
case "\$dev" in /dev/mapper/*) dev=luks ;; esac
[ -d "$E/fix/\$(basename "\$dev")" ] || exit 32
cp -a "$E/fix/\$(basename "\$dev")/." "\$mnt/"
# A file written just before the snapshot: unreadable when the ext4 journal
# is not replayed (noload), fine once it is. "bad" is unreadable either way.
case " \$* " in *noload*) [ ! -e "\$mnt/torn" ] || chmod 000 "\$mnt/torn" ;; esac
[ ! -e "\$mnt/bad" ] || chmod 000 "\$mnt/bad"
STUB
cat >"$E/bin/umount" <<STUB
#!/bin/bash
echo "umount \$*" >>"$E/calls"
mnt=\${@: -1}; chmod -R u+w "\$mnt"; find "\$mnt" -mindepth 1 -delete
STUB
cat >"$E/bin/mountpoint" <<STUB
#!/bin/bash
[ "\${@: -1}" = "$E/root" ]
STUB
cat >"$E/bin/curl" <<STUB
#!/bin/bash
cat >>"$E/metrics.\$(basename "\${@: -1}")"
STUB
cat >"$E/bin/rsync" <<'STUB'
#!/bin/bash
case " $* " in *" /etc/pve/ "*) exit 0 ;; esac
exec /usr/bin/rsync "$@"
STUB
printf '#!/bin/bash\n[ -n "${LUKS:-}" ] && echo crypto_LUKS\n' >"$E/bin/blkid"
printf '#!/bin/bash\nexit 1\n' >"$E/bin/scp"
for c in systemctl lvm-pvc-snapshot; do printf '#!/bin/bash\nexit 0\n' >"$E/bin/$c"; done
# cryptsetup: logs every call. A LUKS header's UUID is fixed; luksDump writes
# the volume key "VK" to a file that must not exist yet, and an open with a
# volume key file succeeds only for "VK", as the real one checks the key
# against the header.
cat >"$E/bin/cryptsetup" <<STUB
#!/bin/bash
echo "cryptsetup \$*" >>"$E/calls"
vk=\$(sed -n -E 's/.*--volume-key-file ([^ ]+).*/\1/p' <<<"\$*")
case "\$1" in
  luksUUID) echo 0e9a8f3c-1111-4222-8333-444455556666 ;;
  luksDump) [ ! -e "\$vk" ] || exit 1; echo VK >"\$vk" ;;
  open) [ -z "\$vk" ] || [ "\$(cat "\$vk")" = VK ] || { echo "Volume key does not match the volume." >&2; exit 2; } ;;
esac
exit 0
STUB
printf '#!/bin/bash\necho /srv/nfs\n' >"$E/bin/exportfs"
chmod +x "$E/bin"/*

backup() { # runs daily-backup; leaves its log in $E/log
  : >"$E/calls"; rm -f "$E"/metrics.*
  PATH="$E/bin:$PATH" DAILY_BACKUP_ROOT="$E/root" DAILY_BACKUP_PVC_MOUNT="$E/mnt" \
    DAILY_BACKUP_LOCKFILE="$E/lock" PVC_SNAP_INVENTORY="$E/inventory" \
    LVM_SNAP_BIN="$E/bin/lvm-pvc-snapshot" KUBECONFIG=/dev/null DAILY_BACKUP_LUKS_KEY="$E/key" DAILY_BACKUP_VOLUME_KEYS="$E/vkeys" \
    bash "$HERE/daily-backup.sh" >"$E/log" 2>&1
}
metric() { sed -n "s/^$1 //p" "$E/metrics.daily-backup" | tail -1; }
WEEK=$(date +%Y-%W)
# The checked export takes the raw database's place in the volume's copy.
X=$E/root/pvc-data/$WEEK/demo/a/data/db/app.db

inventory "$(date +%s)" >"$E/inventory"
backup; rc=$?
[ -f "$E/root/pvc-data/$WEEK/demo/a/data/blob" ] && ok "e2e: this run's snapshot is copied" || bad "e2e: A not copied: $(tail -20 "$E/log")"
grep -q "mount .*${C}_snap_$OLD" "$E/calls" && bad "e2e: an earlier run's snapshot was read" || ok "e2e: no snapshot from an earlier run is read"
grep -q '^lvs ' "$E/calls" && bad "e2e: lvs ran $(grep -c '^lvs ' "$E/calls") times" || ok "e2e: no lvs calls, the inventory names every snapshot"
grep -q "missing.*demo/b" "$E/log" && ok "e2e: the volume whose snapshot failed is reported missing" || bad "e2e: B not reported: $(cat "$E/log")"
[ "$(metric daily_backup_pvc_missing)" = 1 ] && ok "e2e: missing count pushed" || bad "e2e: daily_backup_pvc_missing=$(metric daily_backup_pvc_missing)"
[ "$(metric daily_backup_last_status)" = 1 ] && [ "$rc" = 1 ] && ok "e2e: a missing volume fails the run" || bad "e2e: status=$(metric daily_backup_last_status) rc=$rc"
db_rows=$(rows "$X")
[ "$db_rows" = 2300 ] && ok "e2e: the SQLite export has the WAL rows" || bad "e2e: sqlite rows=$db_rows"
# Until 2026-12-30 rsync copied the raw database too, with its -wal and
# -shm, and the export went to sqlite-backup/: the database twice a night.
[ ! -e "$X-wal" ] && [ ! -e "$X-shm" ] && [ ! -e "$E/root/sqlite-backup" ] \
  && ok "e2e: the export alone is kept, no raw -wal, -shm or sqlite-backup/" || bad "e2e: raw copies: $(cd "$E/root" && find . -name 'app.db*')"
[ "$(stat -c %u:%g:%a "$X")" = "$(stat -c %u:%g:%a "$E/fix/${A}_snap_$TS/data/db/app.db")" ] \
  && ok "e2e: the export has the raw file's owner and mode" || bad "e2e: export $(stat -c %u:%g:%a "$X")"
want=$(find "$E/fix/${A}_snap_$TS" -type f ! -path '*/data/db/app.db*' -printf '%s\n' | awk '{s+=$1} END {print s}')
sq=$(stat -c %s "$X")
grep -q -E "pvc demo/a: result=ok seconds=[0-9]+ rsync_bytes=$want sqlite_bytes=$sq" "$E/log" \
  && ok "e2e: per-volume seconds and bytes logged" || bad "e2e: per-volume line: $(grep 'pvc demo/a' "$E/log") want rsync_bytes=$want sqlite_bytes=$sq"
[ "$(metric daily_backup_bytes_synced)" = $((want + sq)) ] && ok "e2e: run bytes are rsync plus SQLite bytes" || bad "e2e: bytes=$(metric daily_backup_bytes_synced) want $((want + sq))"
[ -n "$(metric daily_backup_duration_seconds)" ] && ok "e2e: run duration pushed" || bad "e2e: no duration"
grep -qx "pvc-data/$WEEK/demo/a/data/blob" "$E/root/.changed-files" && [ "$(grep -c "demo/a/data/db/app.db" "$E/root/.changed-files")" = 1 ] && grep -qx "pvc-data/$WEEK/demo/a/data/db/app.db" "$E/root/.changed-files" \
  && ok "e2e: manifest lists the copied file and the SQLite export" || bad "e2e: manifest: $(cat "$E/root/.changed-files")"

# The first run of a week no longer asks offsite-sync for a full walk:
# offsite-sync links the new week on the Synology itself (2026-12-28).
[ ! -e "$E/root/.force-full-sync" ] && ok "e2e: a new week sets no .force-full-sync" || bad "e2e: a new week set .force-full-sync"

# Same snapshot again: nothing changed, so rsync moves no bytes and the
# database, unchanged since its export this week, is not exported again.
# On 2026-12-28 166-291 MB of the 436 MB of exports a night came from
# volumes where rsync wrote 0 bytes.
backup
grep -q -E "pvc demo/a: result=ok seconds=[0-9]+ rsync_bytes=0 " "$E/log" && ok "e2e: an unchanged volume transfers 0 bytes" || bad "e2e: rerun: $(grep 'pvc demo/a' "$E/log")"
grep -q -E "pvc demo/a: .* sqlite_bytes=0" "$E/log" && ! grep -q "SQLite.*: demo/a/" "$E/log" \
  && ok "e2e: an unchanged database is not exported again" || bad "e2e: unchanged db exported: $(grep -E 'demo/a' "$E/log")"
[ "$(metric daily_backup_sqlite_unchanged)" = 1 ] && [ "$(metric daily_backup_sqlite_ok)" = 0 ] \
  && ok "e2e: unchanged database counted" || bad "e2e: unchanged=$(metric daily_backup_sqlite_unchanged) ok=$(metric daily_backup_sqlite_ok)"
[ "$(rows "$X")" = 2300 ] && ok "e2e: the week's export stays" || bad "e2e: export gone"

# The database changes: it is exported again, with the new row.
sqlite3 "$E/fix/${A}_snap_$TS/data/db/app.db" "insert into t values ('z')"
backup
[ "$(rows "$X")" = 2301 ] && grep -q "SQLite: demo/a/data/db/app.db" "$E/log" \
  && ok "e2e: a changed database is exported again" || bad "e2e: changed db: rows=$(rows "$X") $(grep 'demo/a' "$E/log")"

# A new week starts with an empty pvc-data/<week>/: every database is
# exported, changed or not. sqlite-backup/, the exports until 2026-12-30,
# keeps a week while pvc-data keeps it.
mv "$E/root/pvc-data/$WEEK" "$E/root/pvc-data/2000-01"
mkdir -p "$E/root/sqlite-backup/1999-52/demo" "$E/root/sqlite-backup/2000-01/demo"
backup
[ "$(rows "$X")" = 2301 ] && [ "$(metric daily_backup_sqlite_ok)" = 1 ] \
  && ok "e2e: a new week exports every database" || bad "e2e: new week: $(grep 'demo/a' "$E/log")"
[ ! -e "$E/root/sqlite-backup/1999-52" ] && [ -d "$E/root/sqlite-backup/2000-01" ] \
  && ok "e2e: sqlite-backup weeks go with their pvc-data week" || bad "e2e: sqlite-backup: $(ls "$E/root/sqlite-backup")"

# A database no export can read: rsync copies its raw file as before, and
# the run fails.
{ printf 'SQLite format 3\0'; head -c 8000 /dev/urandom; } >"$E/fix/${A}_snap_$TS/data/bad.db"
backup
cmp -s "$E/fix/${A}_snap_$TS/data/bad.db" "$E/root/pvc-data/$WEEK/demo/a/data/bad.db" && [ "$(metric daily_backup_sqlite_failed)" = 1 ] \
  && ok "e2e: a failed export copies the raw file" || bad "e2e: failed export: failed=$(metric daily_backup_sqlite_failed) $(grep 'bad.db' "$E/log")"
rm -f "$E/fix/${A}_snap_$TS/data/bad.db"

# An inventory from yesterday's run is refused: nothing is mounted, the
# earlier copies stay, and the run fails.
inventory "$(( $(date +%s) - 90000 ))" >"$E/inventory"
backup; rc=$?
grep -q "^mount " "$E/calls" && bad "e2e: a stale inventory was read: $(grep "^mount " "$E/calls")" || ok "e2e: a stale inventory reads nothing"
grep -q -i 'inventory.*old\|stale' "$E/log" && [ "$rc" = 1 ] && ok "e2e: a stale inventory fails the run and says why" || bad "e2e: stale: rc=$rc $(grep -i inventory "$E/log")"
[ -f "$E/root/pvc-data/$WEEK/demo/a/data/blob" ] && ok "e2e: earlier copies are kept" || bad "e2e: earlier copy gone"

# An inventory with no volumes (the snapshot run found none) copies
# nothing and fails the run.
printf '# lvm-pvc-snapshot inventory v1\nrun\t%s\t%s\nend\t0\n' "$TS" "$(date +%s)" >"$E/inventory"
backup; rc=$?
[ "$rc" = 1 ] && grep -q 'no volumes' "$E/log" && ok "e2e: an empty inventory fails the run" || bad "e2e: empty inventory rc=$rc $(grep -i -E 'inventory|volume' "$E/log")"

# A LUKS volume with a file written just before the snapshot. Opened
# read-only and mounted noload, the journal was not replayed and rsync could
# not read the file: Redis's acl/users.acl, "Structure needs cleaning",
# partial on 12-13, 12-16, 12-18, 12-24 and 12-28. Opened read-write, the
# mount replays the journal, as it does for the unencrypted volumes.
mkdir -p "$E/fix/luks"; echo ok >"$E/fix/luks/fine"; echo x >"$E/fix/luks/torn"
: >"$E/key"
inventory "$(date +%s)" >"$E/inventory"
LUKS=1 backup
grep -q -E "pvc demo/a: result=ok " "$E/log" && ok "e2e: a LUKS file written before the snapshot is copied" || bad "e2e: torn LUKS file: $(grep 'demo/a' "$E/log")"
grep '^cryptsetup open' "$E/calls" | grep -q -- --readonly && bad "e2e: LUKS snapshot opened read-only" || ok "e2e: LUKS snapshot opened read-write"
grep '^mount ' "$E/calls" | grep -q noload && bad "e2e: mounted noload: $(grep '^mount ' "$E/calls")" || ok "e2e: the mount replays the journal"

# A LUKS volume with a file rsync cannot read at all (rc 23): the copy is
# partial, not OK. Until 2026-12-27 it counted as OK.
rm "$E/fix/luks/torn"; echo x >"$E/fix/luks/bad"
LUKS=1 backup; rc=$?
[ "$(metric daily_backup_pvc_partial)" = 1 ] && [ "$(metric daily_backup_pvc_ok)" = 0 ] \
  && ok "e2e: a partial LUKS copy counts as partial, not OK" || bad "e2e: partial=$(metric daily_backup_pvc_partial) ok=$(metric daily_backup_pvc_ok) $(grep 'pvc demo/a' "$E/log")"
grep -q -E "pvc demo/a: result=partial seconds=[0-9]+ rsync_bytes=[0-9]+ " "$E/log" && [ "$rc" = 1 ] \
  && ok "e2e: the partial copy is logged and fails the run" || bad "e2e: partial rc=$rc $(grep 'demo/a' "$E/log")"

# The backup key's keyslot costs 2.5 s of argon2id per open, about 80 s a
# night over 33 encrypted volumes (2026-12-29). The first open of a volume
# caches its volume key, readable by root only; later opens use it.
rm -f "$E/fix/luks/bad"; rm -rf "$E/vkeys"
VK="$E/vkeys/0e9a8f3c-1111-4222-8333-444455556666"
LUKS=1 backup
[ "$(grep -c -- '^cryptsetup open .*--key-file' "$E/calls")" = 1 ] && [ "$(cat "$VK" 2>/dev/null)" = VK ] \
  && [ "$(stat -c %a "$VK")" = 600 ] && [ "$(stat -c %a "$E/vkeys")" = 700 ] \
  && ok "e2e: the first open caches the volume key, root only" || bad "e2e: no volume key cached: $(ls -la "$E/vkeys" 2>&1) $(grep cryptsetup "$E/calls")"
LUKS=1 backup
! grep -q -- '^cryptsetup open .*--key-file' "$E/calls" && grep -q -- '^cryptsetup open .*--volume-key-file' "$E/calls" \
  && grep -q -E "pvc demo/a: result=ok " "$E/log" \
  && ok "e2e: a cached volume key opens the snapshot without the backup key" || bad "e2e: cache unused: $(grep cryptsetup "$E/calls")"
# A volume key that no longer matches (the volume was re-encrypted): the
# backup key opens it and the cache is replaced.
echo stale >"$VK"
LUKS=1 backup
grep -q -- '^cryptsetup open .*--key-file' "$E/calls" && [ "$(cat "$VK")" = VK ] && grep -q -E "pvc demo/a: result=ok " "$E/log" \
  && ok "e2e: a stale volume key falls back to the backup key and is replaced" || bad "e2e: stale key: $(cat "$VK") $(grep -E 'cryptsetup|demo/a' "$E/calls" "$E/log")"

# A volume in scripts/pvc-backup-policy.sh is snapshotted (Garage keeps its
# snapshots) but not copied; the run says why and is not failed by it.
mkdir -p "$E/fix/${G}_snap_$TS"; echo obj >"$E/fix/${G}_snap_$TS/block"
printf '# lvm-pvc-snapshot inventory v1\nrun\t%s\t%s\nsnap\tpve\t%s\t%s_snap_%s\nsnap\tpve\t%s\t%s_snap_%s\nend\t2\n' \
  "$TS" "$(date +%s)" "$A" "$A" "$TS" "$G" "$G" "$TS" >"$E/inventory"
backup; rc=$?
grep -q "mount .*${G}_snap_" "$E/calls" && bad "policy: a listed volume was mounted: $(grep "^mount " "$E/calls")" || ok "policy: a listed volume is not copied"
grep -q "skip garage/garage-data-encrypted (covered by garage/garage-backup)" "$E/log" \
  && ok "policy: the log names the volume and its covering job" || bad "policy: no skip line: $(grep -i garage "$E/log")"
grep -q -E "pvc demo/a: result=ok " "$E/log" && [ "$rc" = 0 ] && ok "policy: the other volume is copied and the run passes" || bad "policy: rc=$rc $(grep 'demo/a' "$E/log")"

# Without the list file the run copies nothing and fails, rather than copy
# the volumes it lists (raw Garage blocks hit the rsync timeout in 12-03..05).
PVC_BACKUP_POLICY=$E/no-such-file backup; rc=$?
grep -q '^mount ' "$E/calls" && bad "policy: copied without the list file: $(grep '^mount ' "$E/calls")" || ok "policy: no list file copies nothing"
[ "$rc" = 1 ] && grep -q 'pvc-backup-policy' "$E/log" && ok "policy: no list file fails the run and says why" || bad "policy: missing list rc=$rc $(tail -3 "$E/log")"

# No inventory at all (the snapshot run died before finishing).
rm -f "$E/inventory"
backup; rc=$?
grep -q '^mount ' "$E/calls" && bad "e2e: read snapshots without an inventory" || ok "e2e: no inventory reads nothing"
[ "$rc" = 1 ] && ok "e2e: no inventory fails the run" || bad "e2e: no inventory rc=$rc"

echo
[ "$fails" = 0 ] && echo "all passed" || echo "$fails failed"
[ "$fails" = 0 ]
