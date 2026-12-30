#!/usr/bin/env bash
# nfs-mirror — local 2nd copy of /srv/nfs (selective) → /mnt/backup
#
# Deploy to PVE host at /usr/local/bin/nfs-mirror.
# Schedule: nightly, a step of nightly-chain (scripts/nightly-chain.sh) after
#           the DB dumps. Its own nfs-mirror.timer stays disabled.
#
# Usage: nfs-mirror [--full]
#
# TWO MODES (2026-12-26). On 2026-12-25 a full pass took 31.5 min: rsync
# walked 1,756,271 entries (426k directories) on two HDDs to copy about 8-9k
# files (15.7 GB). The walk, not the copy, is the cost. So:
#   incremental (nightly)  rsync only the top-level trees of /srv/nfs that
#       nfs-change-tracker saw change since the last successful run. About
#       35 of 132 trees change on a given day. Each tree is a source of the
#       form /srv/nfs/./<tree> with --relative, so paths on /mnt/backup and
#       the root-anchored excludes below are the same as in a full walk, and
#       --delete reaches only inside the listed trees. Proved on rsync 3.2.8
#       and the host's 3.5.0: an unlisted tree, a file at the /mnt/backup root
#       and the excluded receiver dirs (/pvc-data/, /vzdump/, ...) are not
#       touched. Working by tree, not by file, is deliberate: the tracker
#       ignores *-wal/-shm/-journal files, and a new directory's first files
#       land before inotify watches it, but both still mark their tree.
#   full walk  the whole of /srv/nfs, as every night before. Runs on Sunday,
#       with --full, when the state below is missing or unreadable, when the
#       change log cannot be taken, and when the tracker is not running or
#       started after the last successful run (a reboot or crash, whose gap
#       the log does not cover). It catches whatever inotify missed (queue
#       overflow) and removes trees deleted from /srv/nfs, which incremental
#       mode skips.
# The trees come from nfs-changes-take (scripts/nfs-changes-take.sh), the one
# reader of /mnt/backup/.nfs-changes.log: offsite-sync-backup empties that log
# about an hour after this step, so this script cannot read it directly.
# State, in STATE_DIR (/var/lib/nfs-mirror):
#   changed-trees  trees nfs-changes-take recorded and nobody claimed yet
#   claimed-trees  trees this script took for a run; removed only after a
#                  run succeeds, so a failed run's trees come back next night
#   last-success   start time (epoch) of the last successful run, either mode
#
# ROLE in the 3-2-1 strategy:
#   Copy 1 (sdc):       /srv/nfs/* (live PVE NFS)
#   Copy 2 (sda, this): /mnt/backup/<svc>/  ← this script
#   Copy 3 (Synology):  /Backup/Viki/nfs/  (via offsite-sync-backup + inotify)
#   The Synology is in Sofia with the R730, so Copy 3 is an On-site copy;
#   "offsite-sync-backup" is a legacy name for the job that writes it.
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
# 2026-06-01 carve-out: the Synology (5.3T) hit 97% and the
# `Backup` share had grown +670G in a week — traced to the 2026-05-26
# change that started mirroring large *regenerable* services to sda and
# thence to Synology pve-backup/. These are now re-excluded because they
# cost Synology capacity for data we can rebuild on demand:
#   ollama          (20G) — LLM model blobs, re-pullable
#   prometheus-backup (64G) — metrics TSDB snapshots; was excluded from the Synology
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

# Overridable so scripts/nfs-mirror.test.sh can run it against temp dirs.
SRC="${NFS_MIRROR_SRC:-/srv/nfs/}"
DST="${NFS_MIRROR_DST:-/mnt/backup/}"
LOG="${NFS_MIRROR_LOG:-/var/log/nfs-mirror.log}"
LOCKFILE="${NFS_MIRROR_LOCKFILE:-/run/nfs-mirror.lock}"
STATE_DIR="${NFS_MIRROR_STATE:-/var/lib/nfs-mirror}"
TREES_PENDING="${STATE_DIR}/changed-trees"
CLAIMED="${STATE_DIR}/claimed-trees"
LAST_SUCCESS="${STATE_DIR}/last-success"
NFS_CHANGES_TAKE="${NFS_CHANGES_TAKE:-/usr/local/bin/nfs-changes-take}"
TRACKER_UNIT=nfs-change-tracker.service
# Day of the weekly full walk, as date +%u (7 = Sunday, host local time).
FULL_WEEKDAY=7
TODAY="${NFS_MIRROR_TODAY:-$(date +%u)}"
# Manifest of files changed under /mnt/backup since the last offsite-sync.
# offsite-sync-backup Step 1 reads this and rsyncs the listed files to Synology
# pve-backup/ on its next daily run. Without populating it, nfs-mirror's writes
# would only reach Synology via the monthly full sync (1st-7th of month), and
# the monthly --delete pass would also wipe any pre-positioned data.
MANIFEST="${DST}.changed-files"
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
    # VM 300's restic repository, written by its rest-server (playbooks/pve-host.yml,
    # ADR-0056; added 2026-12-23, exclude in the same commit).
    --exclude='/vm300-restic/'
    # VM 300's installers, read by playbooks/vm300.yml on a rebuild (2026-12-23).
    --exclude='/vm300-installers/'
    # Hand-made pre-upgrade backups (manual-upgrade-YYYYMMDD/<item>/), written
    # straight to /mnt/backup by upgrade runs. The 2026-10-15 run created
    # manual-upgrade-20261015/ without this line, and the 23:20 UTC mirror
    # deleted it the same night. Clean these up by hand once the upgrade is
    # settled; an exclude also keeps rsync from ever removing them.
    --exclude='/manual-upgrade-*/'
    --exclude='/lost+found/'

    # ---- state files used by other backup jobs ----
    --exclude='/.changed-files'
    --exclude='/.changed-files.lock'
    # garage-backup's record of the Wrongmove photos it has confirmed on
    # NFS (stacks/garage/files/backup_sync.sh). It describes that one copy;
    # restored anywhere else it would vouch for files it never checked.
    --exclude='/cloud-buckets/.wrongmove-images'
    --exclude='/cloud-buckets/.wrongmove-images.new'
    --exclude='/.force-full-sync'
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
    --exclude='/immich-synology-copy/' # monthly pull of the Synology's own copy, for the Immich restore test

    # ---- regenerable services: live-only on sdc, no Synology copy (2026-06-01) ----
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
    # back these up. Excluding here covers the Synology leg too, since everything
    # except immich reaches Synology through this mirror. It does NOT remove
    # anything already copied — see the correction above.
    --exclude='/servarr/downloads/f1-replays/'

    # ---- Stremio "Our server" downloads: live-only, never backed up (2026-11-23) ----
    # Films and episodes qBittorrent fetched for the stremio-library addon
    # (stacks/stremio/library.tf). Re-downloadable from the swarm, and watched
    # once. Viktor's call: do not back these up. Covers the Synology leg too.
    --exclude='/servarr/downloads/stremio/'

    # ---- Lidarr music library and soulseek downloads: never backed up (2026-12-28) ----
    # Re-downloadable through Lidarr. Viktor's call: do not back them up
    # (5,374 MiB and 1,653 MiB on sda that day). Lidarr's database, config and
    # Backups/ in /servarr/lidarr/ are still mirrored. Covers the Synology leg
    # too. The copies already on sda and the Synology stay until deleted by
    # hand: see the correction above.
    --exclude='/servarr/lidarr/music/'
    --exclude='/servarr/lidarr/soulseek/'

    # ---- bite-to-watch camera video: live-only, never backed up (2026-12-13) ----
    # Every frame of the Child's meals for 90 days, deleted by the app's nightly
    # sweep (stacks/bite-to-watch). Viktor's call: no backup. The landmark files
    # in /bite-to-watch/ are backed up as usual. Covers the Synology leg too.
    --exclude='/bite-to-watch-video/'

    # ---- poison-fountain cache: live-only, never backed up (2026-12-26) ----
    # Filler text the poison-fountain CronJob fetches and refills on its own
    # (stacks/poison-fountain, /data/cache), served to AI scrapers. Viktor's
    # call: no backup. The copies already on sda and the Synology (580M each)
    # were deleted by hand the same day. Covers the Synology leg too.
    --exclude='/poison-fountain/cache/'

    # ---- speedtest-tracker logs: live-only, never backed up (2026-12-30) ----
    # Laravel's laravel.log grows all day (75 MB on 2026-12-30), so every
    # night copied the whole file again. Its results are in Postgres. Viktor's
    # call: drop the log copies. The copy already on sda was deleted by hand
    # the same day (see the correction above).
    --exclude='/speedtest/log/'

    # ---- f1-stream CONVERTED library: same call, a path the 2026-08-22 exclude
    # above did not cover (added 2026-09-11). That line named the torrent cache
    # (/srv/nfs/servarr/downloads/f1-replays, mounted /replay-cache); the
    # CONVERTED library is a different NFS export, /srv/nfs/f1-stream, mounted
    # /data. Measured 2026-09-11: 54G on sda under
    # /mnt/backup/f1-stream/replays-mp4 AND another 54G already on the Synology at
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
    # The pattern also matches directories: until 2026-12-28 it dropped the
    # main Postgres WAL archive, cloud-buckets/current/pg-cluster-v18-wal, so
    # it reached neither sda nor the Synology. A rule ending in / matches only
    # directories, so these keep every directory and exclude only the files.
    --include='*-wal/'
    --include='*-shm/'
    --include='*-journal/'
    --exclude='*-wal'
    --exclude='*-shm'
    --exclude='*-journal'

    # ---- database dumps still being written (added 2026-12-27) ----
    # The postgresql-backup and mysql-backup Jobs (stacks/dbaas) write each
    # dump as <name>.part and rename it when it is complete, so a .part is a
    # dump still being written or one whose Job died. On 2026-12-27 this step
    # started while pg_dump still wrote a 4.5 GB dump in place. Anchored to
    # those two trees: a global *.part would also shield every other .part
    # already on sda from --delete.
    --exclude='/postgresql-backup/**.part'
    --exclude='/mysql-backup/**.part'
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

FULL_WALK=1   # until the mode is chosen
TREE_COUNT=0
# Bytes the main rsync sent, from its "Literal data" line. nfs_mirror_bytes
# is the size of all of sda, so it says nothing about one night's copy.
LITERAL_BYTES=0
push_metrics() {
    local status="${1:-0}" bytes="${2:-0}"
    cat <<EOF | curl -s --connect-timeout 5 --max-time 10 --data-binary @- "${PUSHGATEWAY}/metrics/job/${PUSHGATEWAY_JOB}" 2>/dev/null || true
nfs_mirror_last_run_timestamp $(date +%s)
nfs_mirror_last_status ${status}
nfs_mirror_bytes ${bytes}
nfs_mirror_full_walk ${FULL_WALK}
nfs_mirror_trees ${TREE_COUNT}
nfs_mirror_literal_bytes ${LITERAL_BYTES}
EOF
}

KILLED=""
ITEMS=""
WRITTEN=""
cleanup() {
    [ -n "$ITEMS" ] && rm -f "$ITEMS"
    [ -n "$WRITTEN" ] && rm -f "$WRITTEN"
    if [ -n "$KILLED" ]; then
        push_metrics 2 0  # status=2 = aborted
    fi
}
trap cleanup EXIT
trap 'KILLED=1; exit 143' TERM INT

FORCE_FULL=""
case "${1:-}" in
    "") ;;
    --full) FORCE_FULL=1 ;;
    *) echo "usage: nfs-mirror [--full]" >&2; exit 2 ;;
esac

exec 9>"$LOCKFILE"
if ! flock -n 9; then
    log "FATAL: another instance running"
    exit 1
fi

mountpoint -q "$DST" || { log "FATAL: $DST not mounted"; push_metrics 1 0; exit 1; }
[ -d "$SRC" ]              || { log "FATAL: source $SRC missing"; push_metrics 1 0; exit 1; }

log "=== mirror starting: $SRC → $DST ==="
log "skip: immich (Synology direct), frigate/temp (no backup), anca-elements, ollama/prometheus-backup/audiblez/ebook2audiobook (regenerable, live-only)"

# Take the change log and claim every changed tree, in either mode: a full
# walk covers the claimed trees too, and clears them when it succeeds.
mkdir -p "$STATE_DIR" || warn "cannot create $STATE_DIR; this run walks everything"
# Recorded as last-success, so a tracker restart during this run makes the
# next run a full walk.
RUN_START=$(date +%s)
TAKE_OK=1
NFS_CHANGES_LOG="${DST}.nfs-changes.log" NFS_CHANGES_ROOT="${SRC%/}" \
    NFS_MIRROR_TREES_PENDING="$TREES_PENDING" \
    "$NFS_CHANGES_TAKE" --claim-trees "$CLAIMED" 2>&1 | tee -a "$LOG" || TAKE_OK=""

# Full walk or incremental: the first reason found wins.
FULL_REASON=""
LAST=$(cat "$LAST_SUCCESS" 2>/dev/null || true)
if [ -n "$FORCE_FULL" ]; then
    FULL_REASON="--full given"
elif [ "$TODAY" = "$FULL_WEEKDAY" ]; then
    FULL_REASON="weekly, day $TODAY"
elif ! [[ "$LAST" =~ ^[0-9]+$ ]]; then
    FULL_REASON="no readable $LAST_SUCCESS"
elif [ -z "$TAKE_OK" ] || ! [ -r "$CLAIMED" ]; then
    FULL_REASON="could not take the change log"
elif ! systemctl is-active --quiet "$TRACKER_UNIT"; then
    FULL_REASON="$TRACKER_UNIT is not running"
else
    SINCE=$(systemctl show --timestamp=unix "$TRACKER_UNIT" -p ActiveEnterTimestamp --value 2>/dev/null || true)
    SINCE="${SINCE#@}"
    if ! [[ "$SINCE" =~ ^[0-9]+$ ]] || [ "$SINCE" -ge "$LAST" ]; then
        FULL_REASON="$TRACKER_UNIT started after the last successful run"
    fi
fi

# rsync sources: the whole of SRC, or one /srv/nfs/./<tree> per claimed tree.
SOURCES=()
RELATIVE=()
if [ -n "$FULL_REASON" ]; then
    log "mode: full walk ($FULL_REASON)"
    SOURCES=("$SRC")
else
    FULL_WALK=0
    while IFS= read -r tree; do
        case "$tree" in ""|.|..|*/*) continue ;; esac
        if [ -e "${SRC}${tree}" ] || [ -L "${SRC}${tree}" ]; then
            SOURCES+=("${SRC}./${tree}")
        else
            log "tree $tree changed but is gone from $SRC; the next full walk removes its copy"
        fi
    done <"$CLAIMED"
    TREE_COUNT=${#SOURCES[@]}
    log "mode: incremental, $TREE_COUNT changed trees"
    RELATIVE=(--relative)
fi

# The producer publishes timestamped ClickHouse generations by rename.
# Remember the identity of the completed source AND destination from the
# last successful transfer. A missing marker, a replacement or a full walk
# always traverses the directory. Retention is authoritative at the root:
# no exclude is generated for a generation that disappeared.
CH=claude-sessions-backup
CH_STATE="$STATE_DIR/clickhouse-generations"
generation_id() {
    local dir=$1
    [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
    local -a markers=("$dir/.backup")
    if [[ ${dir##*/} == snap-* ]]; then
        markers=("$dir/metadata.json" "$dir/metadata.tar" "$dir/parts.tsv")
    fi
    local m
    for m in "${markers[@]}"; do
        [ -s "$m" ] && [ ! -L "$m" ] || return 1
    done
    stat --printf='%d:%i:%s:%y|' "$dir" "${markers[@]}"
}

declare -A BEFORE=() KNOWN=()
ch_selected=0
if (( FULL_WALK )) || grep -Fxq "$CH" "$CLAIMED"; then
    ch_selected=1
    if (( !FULL_WALK )) && [ -f "$CH_STATE" ]; then
        while read -r name proof; do
            if [[ $name =~ ^(full|incr|snap)-[0-9]{8}-[0-9]{6}$ ]]; then
                KNOWN[$name]=$proof
            fi
        done <"$CH_STATE"
    fi
    donor=""
    for dir in "$SRC$CH"/{full,incr,snap}-*; do
        name=${dir##*/}
        [[ $name =~ ^(full|incr|snap)-[0-9]{8}-[0-9]{6}$ ]] || continue
        id=$(generation_id "$dir") || continue
        BEFORE[$name]=$id
        if [[ $name == snap-* && -n ${KNOWN[$name]:-} && $name > $donor ]]; then donor=$name; fi
    done
    # Keep the latest common generation, all new snapshots and unfinished
    # donors in a single -H transfer. A gap in the donor chain costs a scan.
    skipped=0
    for name in "${!BEFORE[@]}"; do
        [[ -n ${KNOWN[$name]:-} ]] || continue
        if [[ $name == snap-* && ! $name < $donor ]]; then continue; fi
        id=$(generation_id "$DST$CH/$name") || continue
        [[ "${BEFORE[$name]}$id" == "${KNOWN[$name]}" ]] || continue
        EXCLUDES+=("--exclude=/$CH/$name/")
        ((++skipped))
    done
    log "skipped $skipped immutable ClickHouse generations"
fi

# Home Assistant Sofia's automatic backups: one a week leaves the host
# (2026-12-30, Viktor). HA writes a full backup of about 1.7 GB to
# /srv/nfs/ha-sofia-backup every night and keeps 3 there. About 95% of it is
# the history database; the config is also pushed hourly to GitHub
# (ViktorBarzin/ha-sofia-config). A nightly copy wrote 1.7 GB to sda and
# again to the Synology for about 1% of change.
# When the newest backup on NFS is 6.5 days or more newer than the newest on
# sda (or sda has none), this run copies that one backup, keeps the previous
# weekly copy (P protects it from --delete) and deletes the other sda copies:
# H hides the older NFS backups from rsync's sender only, so --delete removes
# their sda copies. Any other night excludes them all, which also keeps
# rsync from deleting the sda copies. Hand-made backups (pre_updates_* and
# the like) are copied as before.
HA_TREE=ha-sofia-backup
HA_EVERY_SECONDS=$((13 * 12 * 3600))
newest_ha_backup() { # <dir> -> "<mtime> <name>" of its newest automatic backup
    find "$1" -maxdepth 1 -type f -name 'automatic_backup_*.tar' \
        -printf '%T@ %f\n' 2>/dev/null | sort -n | tail -n 1
}
rsync_literal() { # escape rsync's wildcard characters in a file name
    sed 's/[][*?\\]/\\&/g' <<<"$1"
}
if (( FULL_WALK )) || grep -Fxq "$HA_TREE" "$CLAIMED"; then
    ha_src_time="" ha_src_name="" ha_dst_time="" ha_dst_name=""
    # read returns 1 at the end of empty input: a folder with no backups.
    read -r ha_src_time ha_src_name < <(newest_ha_backup "$SRC$HA_TREE") || true
    read -r ha_dst_time ha_dst_name < <(newest_ha_backup "$DST$HA_TREE") || true
    if [ -z "$ha_src_name" ]; then
        :
    elif [ -n "$ha_dst_name" ] && (( ${ha_src_time%.*} - ${ha_dst_time%.*} < HA_EVERY_SECONDS )); then
        EXCLUDES+=("--exclude=/$HA_TREE/automatic_backup_*")
        log "$HA_TREE: weekly copy not due; sda has $ha_dst_name"
    else
        while IFS= read -r name; do
            [ "$name" = "$ha_src_name" ] && continue
            EXCLUDES+=("--filter=H /$HA_TREE/$(rsync_literal "$name")")
        done < <(find "$SRC$HA_TREE" -maxdepth 1 -type f -name 'automatic_backup_*.tar' -printf '%f\n')
        [ -n "$ha_dst_name" ] && EXCLUDES+=("--filter=P /$HA_TREE/$(rsync_literal "$ha_dst_name")")
        log "$HA_TREE: weekly copy of $ha_src_name${ha_dst_name:+; keeping $ha_dst_name}"
    fi
fi

# A process can die after rsync writes sda but before it publishes the
# manifest. Replaying rsync then emits nothing for already written files.
# Require reconciliation of the second hop in that case.
handoff="$STATE_DIR/manifest-pending"
if [ -e "$handoff" ]; then
    touch "${DST}.force-full-sync"
    log "unfinished mirror handoff: requiring a full Synology sync"
fi
touch "$handoff"

# What this run wrote, for the sync manifest. ITEMS is the main rsync's
# itemized output; WRITTEN collects the paths to list.
ITEMS=$(mktemp)
WRITTEN=$(mktemp)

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
        # List the whole new folder for the sync manifest. rsync does not
        # itemize the files it hard-linked from --link-dest, and the
        # Synology's own pre-seed in offsite-sync Step 1 skips a folder it already
        # has, so a pre-seed that failed there would leave the folder
        # incomplete until the next full walk. Listed files the Synology
        # already linked cost one stat each.
        find "$GB_DST/$day" \( -type f -o -type l \) -printf "cloud-buckets/$day/%P\n" >>"$WRITTEN"
    done
fi

RSYNC_RC=0
# --out-format itemizes every item rsync changes on sda; the manifest is built
# from those lines below. -8 keeps UTF-8 names unescaped in that output.
# With --relative an item is named from the "./" on, as a full walk names it.
if [ "${#SOURCES[@]}" -gt 0 ]; then
    rsync \
        -rlt --delete -H -8 "${RELATIVE[@]}" \
        --no-perms --no-owner --no-group \
        --info=stats2 \
        --out-format='%i %n%L' \
        "${EXCLUDES[@]}" \
        "${SOURCES[@]}" "$DST" >"$ITEMS" 2> >(tee -a "$LOG" >&2) || RSYNC_RC=$?
fi

# The log keeps rsync's summary, not the item lines.
ITEM_RE='^([<>ch.][fdLDS].{9}|\*deleting ) '
grep -v -E "$ITEM_RE" "$ITEMS" | tee -a "$LOG" || true
log "rsync changed $(grep -c -E "$ITEM_RE" "$ITEMS" || true) items"
LITERAL_BYTES=$(awk '/^Literal data: / { gsub(/[^0-9]/, "", $3); print $3; exit }' "$ITEMS")
LITERAL_BYTES=${LITERAL_BYTES:-0}

# Sync manifest: what rsync wrote on sda, from its own item lines, not
# `find -cnewer`. Making a hard link changes the inode's ctime, so find listed
# every path of each file that gained one. chrome-service-backup keeps its
# generations as --link-dest hard links, so each new generation made find
# list every unchanged file in every generation: 135,799 paths (10.6 GB
# apparent) on 2026-12-05 for 4,255 written inodes (0.43 GB).
#   ">f"  new or changed file
#   "cL"  new or changed symlink
#   "hf"/"hL" new hard link, printed as "<path> => <first path of its group>".
#         Both paths are listed: offsite-sync Step 1 runs rsync -H --files-from, and
#         -H links two paths only when both are in the list. With the group's
#         first path listed (already on the Synology and unchanged), the new
#         path becomes a hard link there too instead of a full copy.
# %i is always 11 characters; an item with no changed attributes prints spaces
# for its dots ("hf" + 9 spaces), so the patterns skip exactly 9, not \S*.
# rsync escapes bytes it cannot print as \#ooo; those are decoded, except a
# newline, which a --files-from list cannot hold.
perl -ne '
    sub dec { my $p = shift; $p =~ s/\\#([0-7]{3})/$1 eq "012" ? "\\#012" : chr(oct($1))/ge; return "$p\n" }
    chomp;
    if    (/^>f.{9} (.*)$/)                { print dec($1) }
    elsif (/^cL.{9} (.*?) -> /)            { print dec($1) }
    elsif (/^h[fL].{9} (.*?) => (.*)$/)    { print dec($1), dec($2) }
' "$ITEMS" >>"$WRITTEN"
# Listed even when rsync failed: what it wrote is on sda.
sort -u -o "$WRITTEN" "$WRITTEN"
NEW_COUNT=$(wc -l <"$WRITTEN")
manifest_append <"$WRITTEN"
if (( ch_selected )); then
    # A partial transfer cannot certify a generation. Rebuild proof from
    # both identities only for names seen unchanged before and after rsync.
    : >"$CH_STATE.new"
    if (( RSYNC_RC == 0 )); then
        for name in "${!BEFORE[@]}"; do
            id=$(generation_id "$SRC$CH/$name") || continue
            [[ $id == "${BEFORE[$name]}" ]] || continue
            other=$(generation_id "$DST$CH/$name") || continue
            printf '%s %s%s\n' "$name" "$id" "$other" >>"$CH_STATE.new"
        done
    fi
    mv "$CH_STATE.new" "$CH_STATE"
fi
rm -f "$handoff"

DST_BYTES=$(df -B1 --output=used "$DST" | tail -1)

# rsync exit 24 = "some source files vanished before transfer" — benign for a
# backup mirror: everything else copied; the vanished files are transient (e.g.
# SQLite WAL/SHM, now mostly caught by the excludes above). Treat as success so
# NfsMirrorFailing doesn't false-fire.
if [ "$RSYNC_RC" -eq 0 ] || [ "$RSYNC_RC" -eq 24 ]; then
    [ "$RSYNC_RC" -eq 24 ] && warn "rsync exited 24 (source files vanished mid-transfer) — treating as success"
    { echo "$RUN_START" >"$LAST_SUCCESS" && rm -f "$CLAIMED"; } || warn "could not record this run in $STATE_DIR; the next run walks everything"
    log "=== mirror complete; ${NEW_COUNT} files added to offsite manifest ==="
    log "$DST used: $(df -h --output=used "$DST" | tail -1 | tr -d ' ')"
    push_metrics 0 "$DST_BYTES"
else
    log "=== mirror failed: rsync exited $RSYNC_RC; ${NEW_COUNT} written files added to offsite manifest; claimed trees kept for the next run ==="
    push_metrics 1 "$DST_BYTES"
    exit "$RSYNC_RC"
fi
