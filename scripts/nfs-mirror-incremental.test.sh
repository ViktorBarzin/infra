#!/bin/bash
# Tests for nfs-mirror's nightly incremental mode and for nfs-changes-take,
# the shared hand-off of nfs-change-tracker's log. Local directories stand in
# for /srv/nfs (SRC) and /mnt/backup (DST); the test appends to the change log
# the way the tracker does. mountpoint, curl and systemctl are stubs, and an
# rsync wrapper can be told to fail. No host access.
# Run: bash scripts/nfs-mirror-incremental.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
check() { # <label> <command...>
  local label=$1; shift
  if "$@"; then ok "$label"; else bad "$label"; fi
}

SRC=$WORK/nfs
DST=$WORK/backup
STATE=$WORK/state
CHANGES=$DST/.nfs-changes.log
OFFSITE_PENDING=$WORK/offsite/nfs-changes.pending
mkdir -p "$WORK/bin" "$SRC" "$DST" "$STATE"

REAL_RSYNC=$(command -v rsync)
cat >"$WORK/bin/rsync" <<STUB
#!/bin/bash
[ -e "$WORK/rsync-fail" ] && exit 12
exec "$REAL_RSYNC" "\$@"
STUB
cat >"$WORK/bin/mountpoint" <<'STUB'
#!/bin/bash
exit 0
STUB
cat >"$WORK/bin/curl" <<'STUB'
#!/bin/bash
cat >"$NFS_MIRROR_LOG.metrics"
exit 0
STUB
# The tracker unit: TRACKER_ACTIVE=0 makes it inactive, TRACKER_SINCE is the
# epoch it last started at.
cat >"$WORK/bin/systemctl" <<'STUB'
#!/bin/bash
case "$*" in
  is-active*) [ "${TRACKER_ACTIVE:-1}" = 1 ] ;;
  *ActiveEnterTimestamp*) echo "@${TRACKER_SINCE:-1}" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$WORK/bin/"*

# Weekday 3 (a Wednesday) unless the test says otherwise.
run_mirror() { # [args] -> rc of nfs-mirror; its log is in $WORK/log
  : >"$WORK/log"
  (
    export PATH="$WORK/bin:$PATH" LC_ALL=C
    export NFS_MIRROR_SRC="$SRC/" NFS_MIRROR_DST="$DST/"
    export NFS_MIRROR_LOG="$WORK/log" NFS_MIRROR_LOCKFILE="$WORK/lock"
    export NFS_MIRROR_PUSHGATEWAY=http://stub NFS_MIRROR_STATE="$STATE"
    export NFS_MIRROR_TODAY="${TODAY:-3}"
    export NFS_CHANGES_TAKE="$HERE/nfs-changes-take.sh"
    export NFS_CHANGES_INBOX="$WORK/take/inbox" NFS_CHANGES_LOCK="$WORK/take/lock"
    export OFFSITE_NFS_PENDING="$OFFSITE_PENDING"
    bash "$HERE/nfs-mirror.sh" "$@"
  ) >/dev/null 2>&1
}
# offsite-sync-backup's call: no arguments.
run_take() {
  (
    export NFS_CHANGES_LOG="$CHANGES" NFS_CHANGES_ROOT="$SRC"
    export NFS_CHANGES_INBOX="$WORK/take/inbox" NFS_CHANGES_LOCK="$WORK/take/lock"
    export OFFSITE_NFS_PENDING="$OFFSITE_PENDING" NFS_MIRROR_TREES_PENDING="$STATE/changed-trees"
    bash "$HERE/nfs-changes-take.sh"
  )
}
changed() { local p; for p in "$@"; do echo "$SRC/$p" >>"$CHANGES"; done; } # what the tracker logs
on_dst() { [ -e "$DST/$1" ]; }
not_on_dst() { [ ! -e "$DST/$1" ]; }
full_walk_logged() { grep -q 'full walk' "$WORK/log"; }

# --- the NFS trees, and /mnt/backup dirs owned by other jobs ---
mkdir -p "$SRC/a/sub" "$SRC/b" "$SRC/c" "$SRC/d" "$SRC/vzdump" \
  "$SRC/servarr/downloads/f1-replays" "$SRC/servarr/keep" "$SRC/poison-fountain/cache"
echo a >"$SRC/a/old"; echo g >"$SRC/a/sub/g"; echo b >"$SRC/b/f"; echo c >"$SRC/c/f"; echo d >"$SRC/d/f"
echo k >"$SRC/servarr/keep/k"; echo race >"$SRC/servarr/downloads/f1-replays/r1.mkv"
echo "not an image" >"$SRC/vzdump/x"
echo filler >"$SRC/poison-fountain/cache/p1.txt"
mkdir -p "$DST/pvc-data" "$DST/vzdump" "$DST/sqlite-backup"
echo pvc >"$DST/pvc-data/p"; echo img >"$DST/vzdump/img"; echo db >"$DST/sqlite-backup/s"

# === 1. No state yet: a full walk ===
mkdir -p "$DST/b"; echo stale >"$DST/b/stale"
run_mirror; rc=$?
check "no state: exits 0 (rc=$rc)" [ "$rc" -eq 0 ]
check "no state: full walk is logged" full_walk_logged
check "no state: full walk removes a stale file in a tree nobody logged" not_on_dst b/stale
check "no state: full walk copies every tree" on_dst d/f
check "poison-fountain/cache is not mirrored" not_on_dst poison-fountain/cache/p1.txt
check "no state: other jobs' dirs survive" on_dst pvc-data/p
check "no state: vzdump images survive" on_dst vzdump/img
check "no state: last-success written" [ -s "$STATE/last-success" ]

# === 2. Incremental: only logged trees are walked ===
echo new >"$SRC/a/new"; rm "$SRC/a/old" "$SRC/a/sub/g"
echo k2 >"$SRC/servarr/keep/k2"; echo race2 >"$SRC/servarr/downloads/f1-replays/r2.mkv"
echo "src vz" >"$SRC/vzdump/y"
changed a/new a/old a/sub/g servarr/keep/k2 servarr/downloads/f1-replays/r2.mkv vzdump/y
echo unlogged >"$SRC/b/unlogged"           # inotify missed it
echo stale >"$DST/b/stale2"                # only a full walk removes it
echo "/srv/nfs-ssd/immich/x.jpg" >>"$CHANGES"
lines_before=$(wc -l <"$CHANGES")
: >"$DST/.changed-files"   # offsite-sync empties it after each run
run_mirror; rc=$?
check "incremental: exits 0 (rc=$rc)" [ "$rc" -eq 0 ]
check "incremental: no full walk logged" bash -c "! grep -q 'full walk' '$WORK/log'"
check "incremental: new file in a changed tree is copied" on_dst a/new
check "incremental: a deleted file in a changed tree is deleted" not_on_dst a/old
check "incremental: a deleted file in a subdir of a changed tree is deleted" not_on_dst a/sub/g
check "incremental: an untouched tree is not walked (unlogged file not copied)" not_on_dst b/unlogged
check "incremental: an untouched tree keeps its stale file" on_dst b/stale2
check "incremental: root-anchored nested exclude still holds" not_on_dst servarr/downloads/f1-replays/r2.mkv
check "incremental: sibling of the nested exclude is copied" on_dst servarr/keep/k2
check "incremental: excluded receiver dir vzdump untouched" on_dst vzdump/img
check "incremental: excluded tree vzdump not copied from the source" not_on_dst vzdump/y
check "incremental: pvc-data survives" on_dst pvc-data/p
check "incremental: sqlite-backup survives" on_dst sqlite-backup/s
check "incremental: manifest lists the new file" grep -qx a/new "$DST/.changed-files"
check "incremental: manifest skips the unwalked tree" bash -c "! grep -q '^b/' '$DST/.changed-files'"
check "incremental: change log emptied" [ ! -s "$CHANGES" ]
check "incremental: claimed trees cleared after success" [ ! -s "$STATE/claimed-trees" ]
n=$(wc -l <"$OFFSITE_PENDING" 2>/dev/null || echo 0)
check "take: every log line reached offsite's pending file ($n of $lines_before)" [ "$n" -eq "$lines_before" ]

# === 3. The take hands every line to both readers ===
: >"$OFFSITE_PENDING"
changed c/f d/f
echo "/srv/nfs-ssd/immich/y.jpg" >>"$CHANGES"
run_take; rc=$?
check "take (offsite's call): exits 0 (rc=$rc)" [ "$rc" -eq 0 ]
check "take: log emptied" [ ! -s "$CHANGES" ]
check "take: offsite pending holds all 3 lines" [ "$(wc -l <"$OFFSITE_PENDING")" -eq 3 ]
check "take: tree set holds c and d, not the SSD path" [ "$(cat "$STATE/changed-trees" | tr '\n' ' ')" = "c d " ]
# More events after offsite's take; nfs-mirror's own take adds them.
echo c2 >"$SRC/c/f2"; changed c/f2
run_mirror; rc=$?
check "mirror after offsite's take: exits 0" [ "$rc" -eq 0 ]
check "mirror syncs the trees offsite's take recorded" on_dst c/f2
check "offsite pending now holds both batches (4 lines)" [ "$(wc -l <"$OFFSITE_PENDING")" -eq 4 ]
check "tree set empty after the run" [ ! -s "$STATE/changed-trees" ]

# === 4. A failed run keeps its claimed trees for the next run ===
echo c3 >"$SRC/c/f3"; changed c/f3
touch "$WORK/rsync-fail"
run_mirror; rc=$?
rm -f "$WORK/rsync-fail"
check "failed run: exits non-zero (rc=$rc)" [ "$rc" -ne 0 ]
check "failed run: tree c kept as claimed" grep -qx c "$STATE/claimed-trees"
run_mirror; rc=$?
check "next run: exits 0" [ "$rc" -eq 0 ]
check "next run: syncs the tree the failed run claimed" on_dst c/f3
check "next run: claimed trees cleared" [ ! -s "$STATE/claimed-trees" ]

# === 5. A logged tree that is gone from the source is skipped, not deleted ===
rm -rf "$SRC/d"; changed d
run_mirror; rc=$?
check "vanished tree: exits 0 (rc=$rc)" [ "$rc" -eq 0 ]
check "vanished tree: mirror copy left for the weekly walk" on_dst d/f

# === 6. Full walk triggers ===
TODAY=7 run_mirror; rc=$?
check "Sunday: exits 0" [ "$rc" -eq 0 ]
check "Sunday: full walk logged" full_walk_logged
check "Sunday: full walk copies the file inotify missed" on_dst b/unlogged
check "Sunday: full walk removes the deleted tree" not_on_dst d/f
check "Sunday: pvc-data survives the full walk" on_dst pvc-data/p

echo flagged >"$SRC/b/flagged"
run_mirror --full; rc=$?
check "--full: exits 0" [ "$rc" -eq 0 ]
check "--full: full walk copies an unlogged file" on_dst b/flagged

echo restart >"$SRC/b/restart"
TRACKER_SINCE=$(($(date +%s) + 100)) run_mirror; rc=$?
check "tracker restarted since last success: full walk" on_dst b/restart

echo inactive >"$SRC/b/inactive"
TRACKER_ACTIVE=0 run_mirror; rc=$?
check "tracker not running: full walk" on_dst b/inactive

echo garbage >"$STATE/last-success"; echo unreadable >"$SRC/b/unreadable"
run_mirror; rc=$?
check "unreadable state: full walk" on_dst b/unreadable

rm -f "$STATE/last-success"; echo missing >"$SRC/b/missing"
run_mirror; rc=$?
check "missing state: full walk" on_dst b/missing

echo quiet >"$SRC/b/quiet"
run_mirror; rc=$?
check "nothing logged: exits 0 and walks nothing" [ "$rc" -eq 0 ]
check "nothing logged: unlogged file not copied" not_on_dst b/quiet

# Only published generations are immutable. Retain the newest common snapshot
# in the transfer set as the hard-link source for new and recovered runs.
ch=claude-sessions-backup
old=full-20261206-000001
first=snap-20261223-000001
prev=snap-20261224-000001
next=snap-20261225-000001
mkdir -p "$SRC/$ch/$old"
echo native >"$SRC/$ch/$old/.backup"
for g in "$first" "$prev"; do
    mkdir -p "$SRC/$ch/$g"
    for f in metadata.json metadata.tar parts.tsv; do echo "$g" >"$SRC/$ch/$g/$f"; done
done
echo tar >"$SRC/$ch/$first/a.tar"
ln "$SRC/$ch/$first/a.tar" "$SRC/$ch/$prev/a.tar"
mkdir -p "$SRC/cloud-buckets"
echo receipt > "$SRC/cloud-buckets/.wrongmove-images"
touch "$DST/.force-full-sync"
run_mirror --full
check "inventory cache stays on NFS" not_on_dst cloud-buckets/.wrongmove-images
check "mirror never consumes the NAS reconciliation request" on_dst .force-full-sync
rm -f "$DST/.force-full-sync"
mkdir "$WORK/nas"
rsync -rltH "$DST/$ch" "$WORK/nas/"
mkdir -p "$SRC/$ch/$next"
for f in metadata.json metadata.tar parts.tsv; do echo "$next" >"$SRC/$ch/$next/$f"; done
ln "$SRC/$ch/$prev/a.tar" "$SRC/$ch/$next/a.tar"
echo delta >"$SRC/$ch/$next/b.tar"
: >"$DST/.changed-files"
changed "$ch/$next"
run_mirror
check "only the two confirmed old generations were skipped" grep -q 'skipped 2 immutable' "$WORK/log"
check "snapshot links to its predecessor" test "$DST/$ch/$prev/a.tar" -ef "$DST/$ch/$next/a.tar"
check "manifest keeps donor" grep -Fxq "$ch/$prev/a.tar" "$DST/.changed-files"
check "manifest keeps new file" grep -Fxq "$ch/$next/b.tar" "$DST/.changed-files"
check "mirror reports actual payload" grep -qx "nfs_mirror_literal_bytes $(( 3 * (${#next} + 1) + 6 ))" "$WORK/log.metrics"
rsync -rltH --files-from="$DST/.changed-files" "$DST/" "$WORK/nas/"
check "NAS keeps the same link group" test "$WORK/nas/$ch/$first/a.tar" -ef "$WORK/nas/$ch/$next/a.tar"
check "NAS matches a full pass" test -z "$(rsync -rlHcin --delete "$SRC/$ch/" "$WORK/nas/$ch/")"
rm "$DST/$ch/$old/.backup"
changed "$ch/$old"
run_mirror
check "lost marker invalidates the checkpoint" on_dst "$ch/$old/.backup"
mv "$SRC/$ch/$first" "$WORK/expired"
touch "$STATE/manifest-pending"
changed "$ch/$first"
run_mirror
check "retention still removes expired directories" not_on_dst "$ch/$first"
check "interruption before manifest publication forces NAS reconciliation" on_dst .force-full-sync
check "clean finish closes the handoff" test ! -f "$STATE/manifest-pending"

echo
if [ "$fails" -eq 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
