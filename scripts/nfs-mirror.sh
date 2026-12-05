#!/usr/bin/env bash
# nfs-mirror — local 2nd copy of /srv/nfs (selective) → /mnt/backup
#
# Deploy to PVE host at /usr/local/bin/nfs-mirror.
# Schedule: daily 02:00 via nfs-mirror.timer (OnCalendar=*-*-* 02:00:00,
#           Persistent=true). The header used to say weekly Mon 04:00; the
#           unit on the host disagreed, checked 2026-08-22.
#
# ROLE in the 3-2-1 strategy:
#   Copy 1 (sdc):       /srv/nfs/* (live PVE NFS)
#   Copy 2 (sda, this): /mnt/backup/<svc>/  ← this script
#   Copy 3 (Synology):  /Backup/Viki/nfs/  (via offsite-sync-backup + inotify)
#
# Replaces the dedicated anca-elements-mirror script; same disk, same
# destination layout (anca-elements lives at /mnt/backup/anca-elements/),
# but now covers every other critical NFS subtree in one pass.
#
# SKIP-LIST rationale (2026-05-26 simplification; REGENERABLE-SERVICE
# CARVE-OUT added 2026-06-01 — see below):
#   immich  — 1.5T, doesn't fit on sda; offsite-sync ships it direct to Synology
#   frigate — camera ring buffer; intentionally NOT backed up anywhere
#   temp    — scratch; intentionally NOT backed up
#
# 2026-06-01 carve-out: the offsite Synology (5.3T) hit 97% and the
# `Backup` share had grown +670G in a week — traced to the 2026-05-26
# change that started mirroring large *regenerable* services to sda and
# thence to Synology pve-backup/. These are now re-excluded because they
# cost offsite capacity for data we can rebuild on demand:
#   ollama          (20G) — LLM model blobs, re-pullable
#   prometheus-backup (64G) — metrics TSDB snapshots; was offsite-excluded
#                             pre-2026-05-26 by original intent
#   audiblez        (24G) — generated audiobooks, re-derivable from ebooks
#   ebook2audiobook (11G) — same, generation output
# Their live copy stays on sdc (/srv/nfs); only the sda + Synology copies
# are dropped. `*-backup` DB dumps (sqlite-backup et al.) are intentionally
# KEPT — they are real database safety copies, not regenerable.
#
# Note: /srv/nfs-ssd is intentionally NOT mirrored — its dirs (immich,
# ollama, llamacpp) go direct to Synology nfs-ssd/ via offsite-sync
# Step 2, which (also 2026-06-01) was narrowed to immich-only so ollama
# + llamacpp on the SSD stop reaching Synology too.

set -euo pipefail

SRC=/srv/nfs/
DST=/mnt/backup/
LOG=/var/log/nfs-mirror.log
LOCKFILE=/run/nfs-mirror.lock
# Manifest of files changed under /mnt/backup since the last offsite-sync.
# offsite-sync-backup Step 1 reads this and rsyncs the listed files to Synology
# pve-backup/ on its next daily run. Without populating it, nfs-mirror's writes
# would only reach Synology via the monthly full sync (1st-7th of month), and
# the monthly --delete pass would also wipe any pre-positioned data.
MANIFEST=/mnt/backup/.changed-files
PUSHGATEWAY="${NFS_MIRROR_PUSHGATEWAY:-http://10.0.20.100:30091}"
PUSHGATEWAY_JOB=nfs-mirror

EXCLUDES=(
    # ---- /mnt/backup subtrees owned by OTHER backup jobs — leave alone ----
    # Without these, the top-level `rsync --delete /srv/nfs/ → /mnt/backup/` below
    # reaps any /mnt/backup dir that has no /srv/nfs counterpart.
    --exclude='/pvc-data/'
    --exclude='/sqlite-backup/'
    # daily-backup's OPNsense config.xml copies (14 kept). Added 2026-11-22: the
    # 2026-11-10 cutover moved that step from /pfsense/ to /opnsense/ without
    # this line, so every night this mirror deleted all but the newest copy.
    --exclude='/opnsense/'
    --exclude='/pve-config/'
    --exclude='/vzdump/'       # VM images from vzdump-vms — NOT a /srv/nfs svc (else --delete reaps them nightly)
    # devvm-home-backup's hardlink generations, added 2026-08-16 with no
    # matching exclude here. Measured 2026-09-04: every generation older than
    # the current night was empty of user data — 0 entries under wizard/ in
    # 2026-08-31 through 2026-09-03 against 87 in 2026-09-04, and their mtimes
    # (02:05-02:11) sat right after this job's 02:00 slot. Retention was
    # effectively 1 day, not 14. Same failure that reaped the first two vzdump
    # images on 2026-06-10, on a directory added after that exclude was written.
    --exclude='/devvm-home/'
    # router-config-backup's weekly site-router archives (added 2026-10-05,
    # with this exclude in the same commit so the third such job is not reaped).
    --exclude='/routers/'
    # t3-state-pull's per-user T3 snapshots (added 2026-11-11, exclude in the
    # same commit).
    --exclude='/t3-state/'
    # Hand-made pre-upgrade backups (manual-upgrade-YYYYMMDD/<item>/), written
    # straight to /mnt/backup by upgrade runs. The 2026-10-15 run created
    # manual-upgrade-20261015/ without this line, and the 23:20 UTC mirror
    # deleted it the same night. Clean these up by hand once the upgrade is
    # settled; an exclude also keeps rsync from ever removing them.
    --exclude='/manual-upgrade-*/'
    --exclude='/lost+found/'

    # ---- state files used by other backup jobs ----
    --exclude='/.changed-files'
    --exclude='/.last-offsite-sync'
    --exclude='/.lv-pvc-mapping.json'
    --exclude='/.nfs-changes.log'

    # ---- anca-elements: now in Immich (canonical), /mnt/backup copy deleted
    # 2026-05-26. Kept in excludes so nfs-mirror doesn't re-populate from sdc
    # if /srv/nfs/anca-elements is ever re-attached.
    --exclude='/anca-elements/'

    # ---- NFS paths intentionally NOT backed up ----
    --exclude='/immich/'   # 1.5T — ships sdc → Synology direct (Step 2)
    --exclude='/frigate/'  # ring buffer — no backup anywhere
    --exclude='/temp/'     # scratch — no backup anywhere

    # ---- regenerable services: live-only on sdc, no offsite (2026-06-01) ----
    # See header carve-out. A one-off direct delete cleared the existing copies
    # from sda and from Synology.
    #
    # CORRECTION 2026-09-11: this block used to say "--delete reaps any existing
    # copies from sda on the next run". It does NOT. rsync PROTECTS an excluded
    # path on the receiver from --delete, and this job passes --exclude without
    # --delete-excluded. Proved by dry-running the deployed script's own exclude
    # list against a /mnt/backup holding 54G of a freshly-excluded path: 0
    # deleting lines, exit 0, no errors. So an exclude added here stops NEW data
    # arriving and leaves whatever is already there forever. Every entry in this
    # section needed a manual delete, on sda as well as on Synology.
    --exclude='/ollama/'           # LLM models — re-pullable
    --exclude='/prometheus-backup/' # metrics TSDB snapshots
    --exclude='/audiblez/'         # generated audiobooks
    --exclude='/ebook2audiobook/'  # generated audiobooks

    # ---- f1-stream replay cache: live-only, never backed up (2026-08-22) ----
    # Torrented race replays the f1-stream backend fetches on demand so they can
    # be streamed in the browser. Regenerable from the swarm, capped at 150G and
    # evicted least-recently-played, so a backup would carry gigabytes of
    # transient media that the app deletes on its own. Viktor's call: do not
    # back these up. Excluding here covers the offsite leg too, since everything
    # except immich reaches Synology through this mirror. It does NOT remove
    # anything already copied — see the correction above.
    --exclude='/servarr/downloads/f1-replays/'

    # ---- Stremio "Our server" downloads: live-only, never backed up (2026-11-23) ----
    # Films and episodes qBittorrent fetched for the stremio-library addon
    # (stacks/stremio/library.tf). Re-downloadable from the swarm, and watched
    # once. Viktor's call: do not back these up. Covers the offsite leg too.
    --exclude='/servarr/downloads/stremio/'

    # ---- f1-stream CONVERTED library: same call, a path the 2026-08-22 exclude
    # above did not cover (added 2026-09-11). That line named the torrent cache
    # (/srv/nfs/servarr/downloads/f1-replays, mounted /replay-cache); the
    # CONVERTED library is a different NFS export, /srv/nfs/f1-stream, mounted
    # /data. Measured 2026-09-11: 54G on sda under
    # /mnt/backup/f1-stream/replays-mp4 AND another 54G already offsite at
    # Viki/pve-backup/f1-stream/replays-mp4, on a Synology volume that hit 100%
    # full in July. Both deleted by hand the same day, since an exclude does not
    # reap what is already there.
    #
    # Every byte of it is regenerable, in two steps that both already exist: the
    # mp4 is a container rewrap of a torrent the swarm still has, and the .hls
    # ladder is rebuilt from that mp4 by one ffmpeg run (~17 min). Since
    # 2026-09-11 the ladder is even built automatically once a session converts,
    # so a restore needs no human action at all.
    #
    # NOT the whole directory: the JSON beside it is real state worth keeping and
    # totals ~52K (schedule.json 28K, plus health_state / replay_plays /
    # scraped_links / sessions / source_state / streams at 4K each). So this
    # excludes the media subtree only.
    --exclude='/f1-stream/replays-mp4/'
    # The same library under the project's new name, /srv/nfs/tv (f1-stream
    # plan 2026-11-01-tv-rebrand). Both stay until /srv/nfs/f1-stream is gone.
    --exclude='/tv/replays-mp4/'

    # ---- tv recordings (added 2026-11-08): the Recorder's Archives of TV
    # Channels (tv docs/design/2026-11-08-recordings.md). Each segment is kept
    # 1 to 7 days under a 150 GB cap, so a nightly copy would write up to
    # 150 GB to sda and then to the Synology for files gone within days, and
    # the Synology keeps them until its monthly full sync. Recordings are
    # broadcast television; losing them costs nothing that matters.
    --exclude='/tv/recordings/'

    # ---- Synology / Windows / macOS cruft ----
    --exclude='/@eaDir/'
    --exclude='*@synoeastream'
    --exclude='/.DS_Store'
    --exclude='/Thumbs.db'

    # ---- transient SQLite sidecars (WAL mode) ----
    # Created/checkpointed/deleted constantly, so they vanish mid-rsync and trip
    # exit code 24 (root cause of NfsMirrorFailing on calibre-web-automated's
    # queue.db, 2026-05/06). They must NEVER be in a raw mirror anyway: a -wal/-shm
    # without an atomic .db snapshot is useless to restore from. Consistent SQLite
    # copies are made separately by daily-backup (SQLite backup API).
    --exclude='*-wal'
    --exclude='*-shm'
    --exclude='*-journal'
)

log()  { echo "[$(date -u '+%Y-%m-%dT%H:%M:%SZ')] $*" | tee -a "$LOG"; }
warn() { log "WARN: $*"; }

# Locked manifest append (shared with daily-backup) — see daily-backup.sh
# for the rationale. flock prevents interleaved appends when nfs-mirror
# (Mon 04:11) overruns into daily-backup (Mon 05:00).
MANIFEST_LOCK="${MANIFEST}.lock"
manifest_append() {
    (
        flock -x 200
        cat >> "${MANIFEST}"
    ) 200>"${MANIFEST_LOCK}"
}

push_metrics() {
    local status="${1:-0}" bytes="${2:-0}"
    cat <<EOF | curl -s --connect-timeout 5 --max-time 10 --data-binary @- "${PUSHGATEWAY}/metrics/job/${PUSHGATEWAY_JOB}" 2>/dev/null || true
nfs_mirror_last_run_timestamp $(date +%s)
nfs_mirror_last_status ${status}
nfs_mirror_bytes ${bytes}
EOF
}

KILLED=""
STAMP=""
cleanup() {
    rm -f "$LOCKFILE"
    [ -n "$STAMP" ] && rm -f "$STAMP"
    if [ -n "$KILLED" ]; then
        push_metrics 2 0  # status=2 = aborted
    fi
}
trap cleanup EXIT
trap 'KILLED=1; exit 143' TERM INT

if ! ( set -o noclobber; echo $$ > "$LOCKFILE" ) 2>/dev/null; then
    log "FATAL: another instance running (pid $(cat "$LOCKFILE" 2>/dev/null || echo unknown))"
    exit 1
fi

mountpoint -q /mnt/backup || { log "FATAL: /mnt/backup not mounted"; push_metrics 1 0; exit 1; }
[ -d "$SRC" ]              || { log "FATAL: source $SRC missing"; push_metrics 1 0; exit 1; }

log "=== mirror starting: $SRC → $DST ==="
log "skip: immich (Synology direct), frigate/temp (no backup), anca-elements, ollama/prometheus-backup/audiblez/ebook2audiobook (regenerable, live-only)"

# Marker file used to identify files written by this rsync run, so we can append
# their paths to the offsite-sync manifest. Touch BEFORE rsync; `find -newer` AFTER.
STAMP=$(mktemp)

# Cloud bucket backups: garage-backup (stacks/garage) MOVES each object it
# overwrites or deletes from cloud-buckets/current/ into a new
# cloud-buckets/<YYYY-MM-DD>/. rsync has no rename detection, so the pass
# below would copy every moved object again although sda holds the same bytes
# under current/ from last night (~2.5 GB, 30k objects, on 2026-12-05). So a
# dated directory that sda does not have yet is first filled with hard links
# to sda's current/ copies: --link-dest=../current links a file whose size and
# mtime match. The pass below then finds it up to date, and its -H keeps the
# links. Runs first, while sda's current/ still holds last night's versions.
# offsite-sync-backup does the same on the Synology.
GB_SRC="${SRC}cloud-buckets"
GB_DST="${DST}cloud-buckets"
if [ -d "$GB_SRC/current" ] && [ -d "$GB_DST/current" ]; then
    for d in "$GB_SRC"/????-??-??/; do
        [ -d "$d" ] || continue
        day=$(basename "$d")
        [ -e "$GB_DST/$day" ] && continue
        log "cloud-buckets/$day is new: linking it to current/ first"
        rsync -rlt --no-perms --no-owner --no-group --link-dest=../current \
            --info=stats1 "$d" "$GB_DST/$day/" 2>&1 | tee -a "$LOG" \
            || warn "linking cloud-buckets/$day failed; the pass below copies it"
    done
fi

RSYNC_RC=0
rsync \
    -rlt --delete -H \
    --no-perms --no-owner --no-group \
    --info=stats2 \
    "${EXCLUDES[@]}" \
    "$SRC" "$DST" 2>&1 | tee -a "$LOG" || RSYNC_RC=${PIPESTATUS[0]}

DST_BYTES=$(df -B1 --output=used /mnt/backup | tail -1)

# rsync exit 24 = "some source files vanished before transfer" — benign for a
# backup mirror: everything else copied; the vanished files are transient (e.g.
# SQLite WAL/SHM, now mostly caught by the excludes above). Treat as success so
# the offsite manifest still updates and NfsMirrorFailing doesn't false-fire.
if [ "$RSYNC_RC" -eq 0 ] || [ "$RSYNC_RC" -eq 24 ]; then
    [ "$RSYNC_RC" -eq 24 ] && warn "rsync exited 24 (source files vanished mid-transfer) — treating as success"
    # Capture files that rsync created/modified and feed them to the offsite-sync
    # manifest so daily Step 1 incremental picks them up tomorrow morning.
    # Use -cnewer (ctime), not -newer (mtime): rsync -t preserves SOURCE mtime
    # on the dest, so freshly-written files with old source mtime look "older"
    # than $STAMP and -newer misses them. ctime is set when the inode is written,
    # regardless of -t, so it correctly identifies what this run created.
    # (Bug hit 2026-05-26 full bypass-list mirror: 800k files copied, manifest
    # captured only 2 entries → forced a .force-full-sync to recover.)
    NEW_COUNT=$(find /mnt/backup -cnewer "$STAMP" -type f \
        ! -path '/mnt/backup/.changed-files' \
        ! -path '/mnt/backup/.changed-files.lock' \
        ! -path '/mnt/backup/.lv-pvc-mapping.json' \
        ! -path '/mnt/backup/.nfs-changes.log' \
        ! -path '/mnt/backup/.last-offsite-sync' \
        ! -path '/mnt/backup/.force-full-sync' \
        -printf '%P\n' 2>/dev/null | tee >(manifest_append) | wc -l)
    log "=== mirror complete; ${NEW_COUNT} files added to offsite manifest ==="
    log "/mnt/backup used: $(df -h --output=used /mnt/backup | tail -1 | tr -d ' ')"
    push_metrics 0 "$DST_BYTES"
else
    log "=== mirror failed: rsync exited $RSYNC_RC ==="
    push_metrics 1 "$DST_BYTES"
    exit "$RSYNC_RC"
fi
