#!/usr/bin/env bash
# offsite-sync-backup — Sync backups to Synology NAS
# The name is a legacy one: the Synology is in Sofia with the R730, so this job
# makes an On-site copy, not an Off-site copy. The script, unit, Pushgateway job
# and alert names keep "offsite" so metric history and alerts carry on.
# Deploy to PVE host at /usr/local/bin/offsite-sync-backup
# Schedule: Daily 06:00 via systemd timer (After=daily-backup.service)
#
# Two sync paths:
#   Step 1: sda (/mnt/backup) → Synology pve-backup/ (PVC snapshots, pfsense, pve-config, sqlite)
#   Step 2: NFS (/srv/nfs, /srv/nfs-ssd) → Synology nfs/, nfs-ssd/ (inotify change-tracked)
set -euo pipefail

# --- Configuration ---
BACKUP_ROOT="/mnt/backup"
SYNOLOGY="Administrator@192.168.1.13"
PVE_BACKUP_PATH="/volume1/Backup/Viki/pve-backup"
PVE_BACKUP_DEST="${SYNOLOGY}:${PVE_BACKUP_PATH}"
NFS_DEST="${SYNOLOGY}:/volume1/Backup/Viki/nfs"
NFS_SSD_DEST="${SYNOLOGY}:/volume1/Backup/Viki/nfs-ssd"
MANIFEST="${BACKUP_ROOT}/.changed-files"
NFS_CHANGE_LOG="${BACKUP_ROOT}/.nfs-changes.log"
# Change-log entries taken out of NFS_CHANGE_LOG and not yet synced (Step 2).
# Outside /mnt/backup so nfs-mirror's --delete and Step 1 never see it.
# nfs-changes-take writes it; keep its OFFSITE_NFS_PENDING default the same.
NFS_PENDING="${OFFSITE_NFS_PENDING:-/var/lib/offsite-sync-backup/nfs-changes.pending}"
PUSHGATEWAY="${OFFSITE_SYNC_PUSHGATEWAY:-http://10.0.20.100:30091}"
PUSHGATEWAY_JOB="offsite-backup-sync"
LOCKFILE="/run/offsite-sync-backup.lock"

# --- Logging ---
log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
warn() { log "WARN: $*" >&2; }

# --- Locking ---
cleanup() { rm -f "${LOCKFILE}"; }
trap cleanup EXIT
if ! ( set -o noclobber; echo $$ > "${LOCKFILE}" ) 2>/dev/null; then
    log "FATAL: Another instance running"; exit 1
fi

# --- Main ---
log "=== Offsite sync starting ==="
STATUS=0

if ! mountpoint -q "${BACKUP_ROOT}"; then
    log "FATAL: ${BACKUP_ROOT} is not mounted"; exit 1
fi

if ! timeout 10 ssh -o BatchMode=yes -o ConnectTimeout=5 "${SYNOLOGY}" true 2>/dev/null; then
    log "FATAL: Cannot SSH to Synology"
    echo "backup_last_success_timestamp 0" | \
        curl -s --connect-timeout 5 --max-time 10 --data-binary @- \
        "${PUSHGATEWAY}/metrics/job/${PUSHGATEWAY_JOB}" 2>/dev/null || true
    exit 1
fi

DAY_OF_MONTH=$(date +%d)

# ============================================================
# STEP 1: sda → Synology pve-backup/ (PVC snapshots, pfsense, pve-config)
# ============================================================
log "--- Step 1: sda → Synology pve-backup/ ---"

# Cloud bucket backups: garage-backup (stacks/garage) MOVES each object it
# overwrites or deletes from cloud-buckets/current/ into a new
# cloud-buckets/<YYYY-MM-DD>/. rsync has no rename detection, so it would send
# every moved object again although the Synology holds the same bytes under
# current/ from last night (~2.5 GB, 30k objects, on 2026-12-05). So a dated
# directory the Synology does not have yet is first filled with hard links to
# its own current/ copies: --link-dest=../current links a file whose size and
# mtime match. The pass below then finds those files up to date, whichever
# mode it runs in. nfs-mirror does the same on sda. Runs before the pass below,
# while the Synology's current/ still holds last night's versions.
GB_LOCAL="${BACKUP_ROOT}/cloud-buckets"
GB_REMOTE="${PVE_BACKUP_PATH}/cloud-buckets"
if [ -d "${GB_LOCAL}/current" ]; then
    GB_REMOTE_DIRS=$(ssh -o BatchMode=yes "${SYNOLOGY}" "ls -1 '${GB_REMOTE}' 2>/dev/null" || true)
    if printf '%s\n' "${GB_REMOTE_DIRS}" | grep -qx current; then
        for d in "${GB_LOCAL}"/????-??-??/; do
            [ -d "${d}" ] || continue
            day=$(basename "${d}")
            printf '%s\n' "${GB_REMOTE_DIRS}" | grep -qxF "${day}" && continue
            log "cloud-buckets/${day} is new on the Synology: linking it to current/ first"
            rsync -rlt --chmod=Du=rwx,Dgo=rx,Fu=rw,Fog=r --link-dest=../current --info=stats1 \
                "${d}" "${SYNOLOGY}:${GB_REMOTE}/${day}/" 2>&1 \
                || warn "linking cloud-buckets/${day} failed; the pass below copies it"
        done
    fi
fi

# Trigger: monthly cleanup window (days 1-7) OR daily-backup set the flag. It
# does so on the first run of each week, whose new pvc-data/<week>/ is mostly
# hard links that only a full -H walk rebuilds on the Synology (the weekly
# full walk), and when the manifest grows past its cap (Synology unreachable
# for days).
FORCE_FULL_FLAG="${BACKUP_ROOT}/.force-full-sync"
FORCE_FULL=""
[ -f "${FORCE_FULL_FLAG}" ] && FORCE_FULL=1
if [ "${DAY_OF_MONTH}" -le 7 ] || [ -n "${FORCE_FULL}" ]; then
    [ -n "${FORCE_FULL}" ] && log "Forced full sync (.force-full-sync set by daily-backup)..." || log "Monthly full sync (days 1-7)..."
    # No -z on LAN: gigabit hop to 192.168.1.13 doesn't benefit from compression
    # and burns CPU on the PVE host that's already busy with cluster IO.
    #
    # -H IS LOAD-BEARING (added 2026-08-06): daily-backup versions the weekly
    # generations under pvc-data/<YYYY-WW>/ with `rsync --link-dest`, so the 4
    # retained weeks are HARDLINKS and cost ~1x on sda. Without -H rsync breaks
    # every link in transit and each week lands on the Synology as an
    # INDEPENDENT FULL COPY (~4x). That silently filled /volume1 to 99% (103 GiB
    # left, ~100 GiB/day) — the Synology leg was ~1 day from stopping. -H makes
    # rsync rebuild the link farm remotely, collapsing the 4 weeks back to ~1x.
    # Costs an in-memory inode map on the PVE host (267 GiB RAM — affordable).
    rsync -rltH --delete --chmod=Du=rwx,Dgo=rx,Fu=rw,Fog=r \
        --exclude='.changed-files' \
        --exclude='.changed-files.lock' \
        --exclude='.last-offsite-sync' \
        --exclude='.lv-pvc-mapping.json' \
        --exclude='.nfs-changes.log' \
        --exclude='.force-full-sync' \
        --exclude='/anca-elements/' \
        --exclude='/f1-stream/replays-mp4/' \
        --exclude='/tv/replays-mp4/' \
        --exclude='/tv/recordings/' \
        --exclude='/poison-fountain/cache/' \
        "${BACKUP_ROOT}/" "${PVE_BACKUP_DEST}/" 2>&1 || FULL_RC=$?
    if [ "${FULL_RC:-0}" -eq 0 ]; then
        rm -f "${FORCE_FULL_FLAG}"
    else
        warn "full sync failed (rc=${FULL_RC}); .force-full-sync kept for the next run"
        STATUS=1
    fi
elif [ -s "${MANIFEST}" ]; then
    # A failed night keeps the manifest, so a line naming a path that is not on
    # sda fails every later run with rsync 23 (link_stat: No such file) until
    # a full walk. Such a line has nothing to send: drop it. Paths go missing
    # when a kept manifest outlives a pruned week, and, until 2026-12-15, when
    # daily-backup wrote an unchanged hard link ("hf" + 9 spaces) with 9
    # leading spaces after pvc-data/<week>/<namespace>/<pvc>/; those are
    # repaired to the real path first (the first version of this regex had
    # one directory level too few and dropped them instead). The manifest lock keeps daily-backup and nfs-mirror
    # from appending while it is rewritten.
    (
        flock -w 600 200 || exit 0
        CLEAN="${MANIFEST}.clean"
        DROPPED=0
        : > "${CLEAN}"
        while IFS= read -r p; do
            [[ "${p}" =~ ^(pvc-data/[^/]+/[^/]+/[^/]+/)\ {9}(.+)$ ]] && p="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
            if [ -e "${BACKUP_ROOT}/${p}" ] || [ -L "${BACKUP_ROOT}/${p}" ]; then
                printf '%s\n' "${p}" >> "${CLEAN}"
            else
                DROPPED=$((DROPPED + 1))
            fi
        done < "${MANIFEST}"
        mv "${CLEAN}" "${MANIFEST}"
        [ "${DROPPED}" -eq 0 ] || log "Dropped ${DROPPED} manifest lines whose path is not on sda"
    ) 200>"${MANIFEST}.lock" || warn "manifest clean-up failed; syncing it as it is"
    MANIFEST_LINES=$(wc -l < "${MANIFEST}")
    log "Incremental sync (${MANIFEST_LINES} files from manifest)..."
    # anca-elements: now in Immich (canonical); /mnt/backup copy deleted
    # 2026-05-26. Exclude retained as a safety belt in case it re-appears.
    #
    # f1-stream/replays-mp4: regenerable race media, excluded at the nfs-mirror
    # source since 2026-09-11 so it should never reach BACKUP_ROOT. Belt and
    # braces here for the same reason as anca-elements, and because 54G of it
    # was already on the Synology when the exclude was written. tv/replays-mp4 is the
    # same library after the project's rename to tv (2026-11-01). tv/recordings
    # is excluded at the nfs-mirror source too (2026-11-08), and so is
    # poison-fountain/cache (2026-12-26, regenerable filler); same belt here.
    # An exclude here also keeps a full pass's --delete from removing that
    # path on the Synology, so its copy there was deleted by hand.
    #
    # -H here only links files WITHIN this manifest batch (rsync can't see the
    # generations it isn't transferring), so it limits new breakage rather than
    # repairing old — the full pass above is what actually collapses the farm.
    #
    # --force (added 2026-12-20): when a directory on sda becomes a symlink or
    # a file, the Synology still holds the old directory, and rsync without
    # --delete refuses to remove a non-empty one ("cannot delete non-empty
    # directory", "could not make way for new symlink"), exit 23. The kept
    # manifest then failed every night until the monthly --delete pass. Seen
    # when infra's .claude/skills/<name> dirs became links inside the renovate
    # cache. --force only removes a destination directory that the source has
    # replaced with a non-directory, which is what a mirror should do.
    rsync -rltH --force --chmod=Du=rwx,Dgo=rx,Fu=rw,Fog=r --files-from="${MANIFEST}" \
        --exclude='anca-elements/' \
        --exclude='f1-stream/replays-mp4/' \
        --exclude='tv/replays-mp4/' \
        --exclude='tv/recordings/' \
        --exclude='poison-fountain/cache/' \
        "${BACKUP_ROOT}/" "${PVE_BACKUP_DEST}/" 2>&1 || STATUS=1
else
    log "No changed files in manifest, nothing to sync"
fi

# ============================================================
# STEP 2: NFS → Synology nfs/ + nfs-ssd/ (inotify change-tracked, FILTERED)
# ============================================================
#
# DESIGN: Step 2 only carries paths that BYPASS the sda mirror. As of
# 2026-05-26 that's just /srv/nfs/immich/ (1.5T, doesn't fit on sda).
# Everything else under /srv/nfs/ now flows through sda via nfs-mirror,
# reaching Synology via Step 1 (sda → pve-backup/). frigate and temp are
# excluded from both legs — intentionally NOT backed up.
#
# nfs-ssd: as of 2026-06-01 this leg is ALSO immich-only. ollama (59G) and
# llamacpp (26G) on the SSD were filling the Synology (5.3T hit 97%)
# for re-pullable model blobs, so they're dropped — live copy stays on the
# SSD, no Synology copy. The monthly --delete pass below reaps them from Synology
# nfs-ssd/; a one-off direct delete cleared the bulk on 2026-06-01.
#
# Keep this aligned with /usr/local/bin/nfs-mirror's EXCLUDES. Both legs now
# carry immich only; everything else is either curated through sda (Step 1)
# or intentionally live-only (frigate, temp, ollama, llamacpp, audiblez,
# ebook2audiobook, prometheus-backup).
log "--- Step 2: NFS → Synology (immich-only on both nfs/ and nfs-ssd/) ---"

# Regex matching paths NOT on sda (must reach Synology directly).
NFS_SDA_BYPASS_RE='^/srv/nfs/immich/'

# Take the change log's entries out before syncing them, and keep them in
# NFS_PENDING until a sync succeeds. Until 2026-12-05 the log was emptied
# after the sync whatever its result, so a failed night dropped its entries
# and those files waited for the next monthly full pass, up to a month for
# Immich. Moving them out first also keeps events that arrive while this step
# runs in the log for tomorrow; before, they were emptied with the rest.
# Since 2026-12-26 nfs-changes-take does the taking, for this script and for
# nfs-mirror, which reads the same log earlier in the chain: it appends every
# line to NFS_PENDING as this script did, and records the changed /srv/nfs
# trees for nfs-mirror's next run. A failed take leaves the lines in the log.
STEP2_STATUS=0
if ! OFFSITE_NFS_PENDING="${NFS_PENDING}" NFS_CHANGES_LOG="${NFS_CHANGE_LOG}" \
        "${NFS_CHANGES_TAKE:-/usr/local/bin/nfs-changes-take}"; then
    warn "nfs-changes-take failed; the change-log lines stay in ${NFS_CHANGE_LOG} for the next run"
    STEP2_STATUS=1
fi

# rsync include/exclude args for the monthly full sync (HDD).
NFS_FULL_INCLUDES=(
    --include='/immich/'  --include='/immich/***'
    --exclude='*'
)

if [ "${DAY_OF_MONTH}" -le 7 ]; then
    # Monthly: full sync with --delete for cleanup, restricted to bypass-list.
    # --delete here will reap legacy dirs on Synology (frigate, ollama,
    # audiblez, ebook2audiobook, *-backup, prometheus, loki, temp,
    # alertmanager) since they're no longer in NFS_FULL_INCLUDES.
    log "Monthly full NFS sync (immich-only — reaps legacy bypass dirs)..."
    rsync -rlt --delete "${NFS_FULL_INCLUDES[@]}" /srv/nfs/ "${NFS_DEST}/" 2>&1 \
        && log "  OK: nfs/ full sync (immich-only)" || { warn "nfs/ full sync failed"; STEP2_STATUS=1; }
    # nfs-ssd: immich-only (2026-06-01) — --delete reaps legacy ollama/llamacpp.
    rsync -rlt --delete "${NFS_FULL_INCLUDES[@]}" /srv/nfs-ssd/ "${NFS_SSD_DEST}/" 2>&1 \
        && log "  OK: nfs-ssd/ full sync (immich-only)" || { warn "nfs-ssd/ full sync failed"; STEP2_STATUS=1; }
elif [ -s "${NFS_PENDING}" ]; then
    # Incremental: only sync changed files matching the bypass leg (immich).
    sort -u "${NFS_PENDING}" > /tmp/nfs-changes-deduped

    # HDD NFS — include only /srv/nfs/immich/ paths.
    # `|| true` is REQUIRED: if the last iteration's `[ -f "$f" ]` is false
    # (file was deleted between inotify capture and now — e.g., immich
    # encoded-video temp file that got cleaned up), the while loop returns
    # 1, pipefail propagates, and `set -e` kills the script silently before
    # reaching the rsync. Matches the SSD section's pattern below.
    grep -E "${NFS_SDA_BYPASS_RE}" /tmp/nfs-changes-deduped | \
        while IFS= read -r f; do [ -f "$f" ] && echo "${f#/srv/nfs/}"; done \
        > /tmp/sync-nfs.list 2>/dev/null || true
    NFS_COUNT=$(wc -l < /tmp/sync-nfs.list 2>/dev/null || echo 0)
    if [ "${NFS_COUNT:-0}" -gt 0 ]; then
        rsync -rlt --files-from=/tmp/sync-nfs.list /srv/nfs/ "${NFS_DEST}/" 2>&1 \
            && log "  OK: nfs/ (${NFS_COUNT} immich files)" \
            || { warn "nfs/ incremental failed"; STEP2_STATUS=1; }
    fi

    # SSD NFS — immich-only (2026-06-01); ollama/llamacpp are live-only, no Synology copy.
    grep '^/srv/nfs-ssd/immich/' /tmp/nfs-changes-deduped | \
        while IFS= read -r f; do [ -f "$f" ] && echo "${f#/srv/nfs-ssd/}"; done \
        > /tmp/sync-nfs-ssd.list 2>/dev/null || true
    SSD_COUNT=$(wc -l < /tmp/sync-nfs-ssd.list 2>/dev/null || echo 0)
    if [ "${SSD_COUNT:-0}" -gt 0 ]; then
        rsync -rlt --files-from=/tmp/sync-nfs-ssd.list /srv/nfs-ssd/ "${NFS_SSD_DEST}/" 2>&1 \
            && log "  OK: nfs-ssd/ (${SSD_COUNT} files)" \
            || { warn "nfs-ssd/ incremental failed"; STEP2_STATUS=1; }
    fi

    TOTAL=$(wc -l < /tmp/nfs-changes-deduped)
    log "  Processed ${TOTAL} change events (${NFS_COUNT} nfs/immich + ${SSD_COUNT} nfs-ssd files synced)"
    rm -f /tmp/nfs-changes-deduped /tmp/sync-nfs.list /tmp/sync-nfs-ssd.list
else
    log "  No NFS changes to sync"
fi
if [ "${STEP2_STATUS}" -eq 0 ]; then
    rm -f "${NFS_PENDING}"
else
    warn "Step 2 had errors: $(wc -l < "${NFS_PENDING}" 2>/dev/null || echo 0) change events kept in ${NFS_PENDING} for the next run"
    STATUS=1
fi

# ============================================================
# Finish
# ============================================================
if [ "${STATUS}" -eq 0 ]; then
    touch "${BACKUP_ROOT}/.last-offsite-sync"
    > "${MANIFEST}"
    log "=== Offsite sync complete (success) ==="
else
    warn "Offsite sync had errors — manifest preserved for retry"
    log "=== Offsite sync complete (with errors) ==="
fi

# --- Destination capacity (added 2026-08-06) ---
#
# NOTHING watched the Synology's own free space. The runbook claimed
# NodeFilesystemFull covered it via a PVE NFS mount at /mnt/synology-backup —
# that mount does NOT exist (the dir is there, unmounted; node_exporter on the
# PVE host exports no nfs4 filesystem at all), so the alert could never fire.
# The volume reached 99% / 103 GiB free on 2026-08-06, ~1 day from stopping the
# Synology leg, and the ONLY reason it surfaced was an unrelated navidrome PVC
# that happens to share /volume1 and gets scraped via kubelet_volume_stats.
#
# We already SSH to the Synology every run, so ask it directly and publish the
# numbers next to the freshness metric. Best-effort: a failure here must never
# fail the backup, hence the ||true and the emit-only-if-numeric guard.
SYNO_AVAIL=""
SYNO_SIZE=""
if SYNO_DF=$(ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no \
        "${SYNOLOGY_SSH:-Administrator@192.168.1.13}" \
        "df -kP /volume1 | tail -1" 2>/dev/null); then
    # df -kP → "<fs> <1K-blocks> <used> <available> <use%> <mount>"
    SYNO_SIZE=$(echo "${SYNO_DF}"  | awk '{print $2 * 1024}')
    SYNO_AVAIL=$(echo "${SYNO_DF}" | awk '{print $4 * 1024}')
fi

{
    echo "backup_last_success_timestamp $(date +%s)"
    echo "offsite_sync_last_status ${STATUS}"
    case "${SYNO_AVAIL}" in
        ''|*[!0-9]*) warn "could not read Synology /volume1 capacity — skipping gauges" ;;
        *) echo "offsite_dest_available_bytes ${SYNO_AVAIL}"
           echo "offsite_dest_size_bytes ${SYNO_SIZE}" ;;
    esac
} | curl -s --connect-timeout 5 --max-time 10 --data-binary @- \
      "${PUSHGATEWAY}/metrics/job/${PUSHGATEWAY_JOB}" 2>/dev/null || true

exit "${STATUS}"
