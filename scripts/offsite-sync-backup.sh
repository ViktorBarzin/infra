#!/usr/bin/env bash
# offsite-sync-backup — Sync backups to Synology NAS
# The name is a legacy one: the Synology is in Sofia with the R730, so this job
# makes an On-site copy, not an Off-site copy. The script, unit, Pushgateway job
# and alert names keep "offsite" so metric history and alerts carry on.
# Deploy to PVE host at /usr/local/bin/offsite-sync-backup
# Started by nightly-chain after the mirror and again after all writers.
#
# Two sync paths:
#   Step 1: sda (/mnt/backup) → Synology pve-backup/ (PVC snapshots, pfsense, pve-config, sqlite)
#   Step 2: NFS (/srv/nfs, /srv/nfs-ssd) → Synology nfs/, nfs-ssd/ (inotify change-tracked)
set -euo pipefail
export LC_ALL=C

# --- Configuration ---
# The OFFSITE_* overrides exist for scripts/offsite-sync-backup.test.sh.
BACKUP_ROOT="${OFFSITE_BACKUP_ROOT:-/mnt/backup}"
NFS_ROOT="${OFFSITE_NFS_ROOT:-/srv/nfs}"
NFS_SSD_ROOT="${OFFSITE_NFS_SSD_ROOT:-/srv/nfs-ssd}"
SYNOLOGY="Administrator@192.168.1.13"
PVE_BACKUP_PATH="/volume1/Backup/Viki/pve-backup"
PVE_BACKUP_DEST="${SYNOLOGY}:${PVE_BACKUP_PATH}"
NFS_DEST="${SYNOLOGY}:/volume1/Backup/Viki/nfs"
NFS_SSD_DEST="${SYNOLOGY}:/volume1/Backup/Viki/nfs-ssd"
MANIFEST="${BACKUP_ROOT}/.changed-files"
NFS_CHANGE_LOG="${BACKUP_ROOT}/.nfs-changes.log"
# Local state, outside /mnt/backup so nfs-mirror's --delete and Step 1 never
# see it: full-month.sda and full-month.nfs hold the month (YYYY-MM) of the
# last successful full pass of Step 1 and Step 2.
STATE_DIR="${OFFSITE_STATE_DIR:-/var/lib/offsite-sync-backup}"
# Change-log entries taken out of NFS_CHANGE_LOG and not yet synced (Step 2).
# nfs-changes-take writes it; keep its OFFSITE_NFS_PENDING default the same.
NFS_PENDING="${OFFSITE_NFS_PENDING:-${STATE_DIR}/nfs-changes.pending}"
PUSHGATEWAY="${OFFSITE_SYNC_PUSHGATEWAY:-http://10.0.20.100:30091}"
PUSHGATEWAY_JOB="offsite-backup-sync"
LOCKFILE="${OFFSITE_LOCKFILE:-/run/offsite-sync-backup.lock}"

# --- Logging ---
log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
warn() { log "WARN: $*" >&2; }

# --- Locking ---
WORKDIR=""
cleanup() { [ -z "${WORKDIR}" ] || rm -rf "${WORKDIR}"; }
trap cleanup EXIT
exec 9>"$LOCKFILE"
exec 8>"${NFS_MIRROR_LOCKFILE:-/run/nfs-mirror.lock}"
if ! flock -n 9 || ! flock -n 8; then
    log "FATAL: Another instance running"; exit 1
fi
WORKDIR=$(mktemp -d /tmp/offsite-sync-backup.XXXXXX)
RUN_START=${EPOCHREALTIME}

# --- Per-leg measurement ---
# Every rsync to the Synology runs through run_leg, which adds --stats and
# reads rsync's own counters: elapsed time, regular files transferred and
# literal data (bytes actually sent, after delta and hard-link matching).
# A leg that runs more than once (preseed, one call per new dated
# directory) adds up. All legs are pushed every night, ran=0 for those that
# did not run, so a leg's numbers never linger from an earlier night.
LEGS=(preseed prelink sda_full sda_incremental nfs_full nfs_ssd_full nfs_incremental nfs_ssd_incremental immich_pg_archive)
declare -A LEG_RAN=() LEG_SECONDS=() LEG_FILES=() LEG_BYTES=() LEG_RC=()
for l in "${LEGS[@]}"; do
    LEG_RAN[$l]=0; LEG_SECONDS[$l]=0; LEG_FILES[$l]=0; LEG_BYTES[$l]=0; LEG_RC[$l]=0
done

# stat_value <file> <label>: the number after "<label>: " in rsync --stats
# output, digit separators removed; 0 when the line is missing (rsync
# stopped before printing its stats).
stat_value() {
    awk -v k="$2: " 'index($0, k) == 1 { v = substr($0, length(k) + 1); sub(/ .*/, "", v); gsub(/[^0-9]/, "", v); print v; exit }' "$1" \
        | grep . || echo 0
}

# run_leg <leg> <rsync args...>: returns rsync's exit code. The output still
# goes to the journal.
run_leg() {
    local leg="$1" out="${WORKDIR}/rsync.out" start rc files
    shift
    start=${EPOCHREALTIME}
    set +e
    rsync --stats "$@" 2>&1 | tee "${out}"
    rc=${PIPESTATUS[0]}
    set -e
    files=$(stat_value "${out}" "Number of regular files transferred")
    # rsync before 3.1 counts every transferred entry under this name.
    [ "${files}" != 0 ] || files=$(stat_value "${out}" "Number of files transferred")
    LEG_RAN[$leg]=1
    LEG_SECONDS[$leg]=$(awk -v a="${LEG_SECONDS[$leg]}" -v s="${start}" -v e="${EPOCHREALTIME}" 'BEGIN { printf "%.3f", a + e - s }')
    LEG_FILES[$leg]=$(( LEG_FILES[$leg] + files ))
    LEG_BYTES[$leg]=$(( LEG_BYTES[$leg] + $(stat_value "${out}" "Literal data") ))
    [ "${rc}" -eq 0 ] || LEG_RC[$leg]=${rc}
    log "leg ${leg}: rc=${rc} elapsed=${LEG_SECONDS[$leg]}s files=${LEG_FILES[$leg]} literal_bytes=${LEG_BYTES[$leg]}"
    return "${rc}"
}

# wal_missing <host WAL dir> <file listing the Synology's copy>: prints
# each segment name (.zst) of the host's newest timeline, from its oldest to
# its newest segment, that the listing lacks. A hole on the host itself (a
# lost archive file) shows here too. Bash arithmetic: the host's awk is mawk,
# which has no hex parsing. 16 MB segments: 256 per log number.
wal_missing() {
    local f name t n tl="" lo=0 hi=-1
    local -A have=()
    while IFS= read -r name; do have[$name]=1; done < "$2"
    for f in "$1"/????????????????????????.zst; do
        [ -e "$f" ] || continue
        name=$(basename "$f" .zst)
        [[ $name =~ ^[0-9A-F]{24}$ ]] || continue
        t=${name:0:8}
        n=$(( 16#${name:8:8} * 256 + 16#${name:16:8} ))
        if [[ -z $tl || $t > $tl ]]; then
            tl=$t; lo=$n; hi=$n
        elif [[ $t == "$tl" ]]; then
            if (( n < lo )); then lo=$n; fi
            if (( n > hi )); then hi=$n; fi
        fi
    done
    for (( n = lo; n <= hi; n++ )); do
        name=$(printf '%s%08X%08X.zst' "$tl" $(( n / 256 )) $(( n % 256 )))
        [ -n "${have[$name]:-}" ] || echo "$name"
    done
}

# push_metrics <lines...>: POST, not PUT. Pushgateway's POST replaces only
# the metric names in the body, so a night that omits
# backup_last_success_timestamp keeps the last real success.
push_metrics() {
    printf '%s\n' "$@" | curl -s -f -X POST --connect-timeout 5 --max-time 10 --data-binary @- \
        "${PUSHGATEWAY}/metrics/job/${PUSHGATEWAY_JOB}" >/dev/null 2>&1 \
        || warn "push to ${PUSHGATEWAY} failed"
}

# --- Main ---
log "=== Offsite sync starting ==="
STATUS=0

# A run that stops before syncing pushes a failed status and leaves
# backup_last_success_timestamp alone. Until 2026-12-27 an unreachable
# Synology pushed it as 0, a false timestamp.
if ! mountpoint -q "${BACKUP_ROOT}"; then
    log "FATAL: ${BACKUP_ROOT} is not mounted"
    push_metrics "offsite_sync_last_status 1"
    exit 1
fi

# The Synology's disks hibernate after 30 min idle (synology-storage.md, "Disk
# hibernation"), and DSM's sshd sends no banner until they have spun up:
# ~10-15 s, ~22 s if deep sleep is ever turned back on. ssh's ConnectTimeout
# also bounds the banner exchange, so the old 5 s probe failed the first night
# the disks slept (2026-12-31, OffsiteBackupSyncFailing). Give one attempt 45 s
# and try 3 times, so a sleeping NAS wakes and a NAS that is really down still
# fails within ~2.5 min.
syno_reachable() {
    local i
    for (( i = 1; i <= ${SYNO_PROBE_TRIES:-3}; i++ )); do
        timeout 50 ssh -o BatchMode=yes -o ConnectTimeout=45 "${SYNOLOGY}" true 2>/dev/null && return 0
        [ "$i" -lt "${SYNO_PROBE_TRIES:-3}" ] || break
        warn "Synology did not answer SSH (try ${i}), retrying in ${SYNO_PROBE_PAUSE:-10}s"
        sleep "${SYNO_PROBE_PAUSE:-10}"
    done
    return 1
}
if ! syno_reachable; then
    log "FATAL: Cannot SSH to Synology"
    push_metrics "offsite_sync_last_status 1"
    exit 1
fi

if [ -e "${NFS_MIRROR_STATE:-/var/lib/nfs-mirror}/manifest-pending" ]; then
    warn "mirror did not finish its manifest, waiting for recovery"
    push_metrics "offsite_sync_last_status 1"
    exit 1
fi

# One full pass with --delete per calendar month and step: due until one
# succeeds this month, so a failed pass is tried again the next night, on any
# day. Until 2026-12-28 every night of days 1-7 walked everything (42-51 min
# each for Step 1), and a month whose days 1-7 all failed got none.
MONTH=$(date +%Y-%m)
full_due() { [ "$(cat "${STATE_DIR}/full-month.$1" 2>/dev/null)" != "${MONTH}" ]; }
# A marker that cannot be written only repeats the pass the next night.
full_done() {
    { mkdir -p "${STATE_DIR}" && echo "${MONTH}" > "${STATE_DIR}/full-month.$1"; } \
        || warn "could not record the $1 full pass; it runs again next night"
}

# A mirror batch owns only completed mirror trees. The mirror lock pins
# those files and their link donors. PVC, config and T3 writers continue
# appending under the manifest lock. No live queue is cleared before a
# successful copy, even on a restart between the transfer and its receipt.
BATCH=${OFFSITE_MIRROR_BATCH:-0}
# The final invocation reports the two passes together. A record left by
# a stopped chain counts work since the last final invocation. Never use
# these counters as evidence of completion.
COUNTERS="$LOCKFILE.batch"
QUEUE=$MANIFEST
MANIFEST="$WORKDIR/selected"
PREFIX="$WORKDIR/prefix"
KEEP="$WORKDIR/keep"
FORCE_FULL_FLAG="${BACKUP_ROOT}/.force-full-sync"
if (( BATCH )) && { full_due sda || [ -e "$FORCE_FULL_FLAG" ]; }; then
    log "Full pass required, leaving all work for the serial sync"
    exit 0
fi
(
    flock -w 600 200
    if [ -e "$QUEUE" ]; then cat "$QUEUE"; fi
) 200>"$QUEUE.lock" >"$PREFIX"
: >"$KEEP"
if (( BATCH )); then
    # Positive list only. The mirror excludes the separate volume and T3
    # trees. A producer-owned path never belongs in the early batch.
    awk -v keep="$KEEP" '
        /^(claude-sessions-backup|cloud-buckets|postgresql-backup|mysql-backup|clickhouse-backup|etcd-backup)\// {print; next}
        {print >keep}
    ' "$PREFIX" >"$MANIFEST"
    [ -s "$MANIFEST" ] || exit 0
else
    cp "$PREFIX" "$MANIFEST"
fi

# Callers test its status, which turns set -e off inside, so every step
# checks its own.
acknowledge() (
    flock -w 600 200 || { warn "manifest lock not taken, nothing acknowledged"; exit 1; }
    size=$(stat -c %s "$PREFIX") || exit 1
    if [ -e "$QUEUE" ]; then
        if ! cmp -s -n "$size" "$PREFIX" "$QUEUE"; then
            warn "manifest changed before acknowledgement"
            exit 1
        fi
        { cat "$KEEP" && tail -c "+$((size + 1))" "$QUEUE"; } >"$QUEUE.new" || exit 1
        mv "$QUEUE.new" "$QUEUE" || exit 1
    elif (( size )); then
        warn "manifest disappeared before acknowledgement"
        exit 1
    fi
) 200>"$QUEUE.lock"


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
            run_leg preseed -rlt --chmod=Du=rwx,Dgo=rx,Fu=rw,Fog=r --link-dest=../current \
                "${d}" "${SYNOLOGY}:${GB_REMOTE}/${day}/" \
                || warn "linking cloud-buckets/${day} failed; the pass below copies it"
        done
    fi
fi

# A full walk runs when this month has had no successful one (full_due), or
# when .force-full-sync is set: by daily-backup when the manifest grows past
# its cap (Synology unreachable for days), by nfs-mirror after an interrupted
# run, by a mirror batch whose link donor expired, and by the new-week step
# below when it cannot link. The flag is removed only by a successful walk.
SDA_FULL=""
if (( !BATCH )); then
    if full_due sda; then SDA_FULL="Monthly full sync (none succeeded yet in ${MONTH})"
    elif [ -f "${FORCE_FULL_FLAG}" ]; then SDA_FULL="Forced full sync (.force-full-sync is set)"
    fi
fi

# New week. daily-backup's first run of a week starts pvc-data/<week>/ with
# rsync --link-dest, so its unchanged files are hard links into last week's
# folder, and only what it wrote is in the manifest. Until 2026-12-28 that
# night walked all of /mnt/backup with -H to rebuild the links on the
# Synology (2,205 s over 3.12M entries, for 28k files sent). Now the Synology
# links the new week to its own copy of last week first (cp -al, all on the
# Synology), and the pass below sends what changed. The link is made under a
# temporary name and renamed, so a killed run leaves no half-linked week. A
# file deleted during the week stays in the Synology's week folder, and a
# week that daily-backup prunes stays on the Synology, until the monthly
# full pass. Linking needs last week's Synology copy complete: when it is
# missing, or the manifest still lists last week's files (a failed night),
# the night walks everything instead, as before.
week_fallback() {
    warn "$1; walking everything instead"
    touch "${FORCE_FULL_FLAG}"
    SDA_FULL="Forced full sync (new week not linked)"
}
if (( !BATCH )) && [ -z "${SDA_FULL}" ]; then
    WEEKS=()
    for d in "${BACKUP_ROOT}"/pvc-data/????-??/; do
        [ -d "${d}" ] || continue
        WEEKS+=("$(basename "${d}")")
    done
    if (( ${#WEEKS[@]} )); then
        NEW_WEEK=${WEEKS[-1]}
        PREV_WEEK=""
        (( ${#WEEKS[@]} < 2 )) || PREV_WEEK=${WEEKS[-2]}
        PVC_REMOTE="${PVE_BACKUP_PATH}/pvc-data"
        if ! SYNO_WEEKS=$(ssh -o BatchMode=yes "${SYNOLOGY}" "if [ -e '${PVC_REMOTE}' ]; then ls -1 '${PVC_REMOTE}'; fi"); then
            week_fallback "could not list the Synology's pvc-data"
        elif ! printf '%s\n' "${SYNO_WEEKS}" | grep -qxF "${NEW_WEEK}"; then
            if [ -z "${PREV_WEEK}" ] || ! printf '%s\n' "${SYNO_WEEKS}" | grep -qxF "${PREV_WEEK}"; then
                week_fallback "pvc-data/${NEW_WEEK} is new and the Synology has no ${PREV_WEEK:-earlier week} to link it to"
            elif grep -q "^pvc-data/${PREV_WEEK}/" "${MANIFEST}"; then
                week_fallback "pvc-data/${NEW_WEEK} is new but pvc-data/${PREV_WEEK} still has queued changes"
            else
                log "pvc-data/${NEW_WEEK} is new on the Synology: linking pvc-data/${PREV_WEEK} to it first"
                start=${EPOCHREALTIME}
                rc=0
                ssh -o BatchMode=yes "${SYNOLOGY}" "cd '${PVC_REMOTE}' && rm -rf '${NEW_WEEK}.prelink' && cp -al '${PREV_WEEK}' '${NEW_WEEK}.prelink' && mv -T '${NEW_WEEK}.prelink' '${NEW_WEEK}'" || rc=$?
                LEG_RAN[prelink]=1
                LEG_SECONDS[prelink]=$(awk -v s="${start}" -v e="${EPOCHREALTIME}" 'BEGIN { printf "%.3f", e - s }')
                LEG_RC[prelink]=${rc}
                log "leg prelink: rc=${rc} elapsed=${LEG_SECONDS[prelink]}s"
                [ "${rc}" -eq 0 ] || week_fallback "linking pvc-data/${NEW_WEEK} failed (rc=${rc})"
            fi
        fi
    fi
fi

if [ -n "${SDA_FULL}" ]; then
    log "${SDA_FULL}..."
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
    FULL_RC=0
    run_leg sda_full -rltH --delete --chmod=Du=rwx,Dgo=rx,Fu=rw,Fog=r \
        --exclude='.changed-files' \
        --exclude='.changed-files.lock' \
        --exclude='.changed-files.new' \
        --exclude='.last-offsite-sync' \
        --exclude='.lv-pvc-mapping.json' \
        --exclude='.nfs-changes.log' \
        --exclude='.force-full-sync' \
        --exclude='/anca-elements/' \
        --exclude='/f1-stream/replays-mp4/' \
        --exclude='/tv/replays-mp4/' \
        --exclude='/tv/recordings/' \
        --exclude='/poison-fountain/cache/' \
        "${BACKUP_ROOT}/" "${PVE_BACKUP_DEST}/" || FULL_RC=$?
    if [ "${FULL_RC}" -eq 0 ]; then
        rm -f "${FORCE_FULL_FLAG}"
        full_done sda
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
    # one directory level too few and dropped them instead). Filter only our private copy.
    (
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
        # A batch path that expired may have been the link donor of a path
        # still listed. Sent without it, those files arrive as copies on the
        # Synology. Only a full -H walk restores the links, so leave the
        # whole queue to the final pass and make that pass a full one.
        if (( BATCH && DROPPED )); then
            touch "${FORCE_FULL_FLAG}"
            log "a batch path expired before its copy: the final pass is a full sync"
        fi
    )
    if (( BATCH )) && [ -e "${FORCE_FULL_FLAG}" ]; then
        exit 0
    fi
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
    run_leg sda_incremental -rltH --force --chmod=Du=rwx,Dgo=rx,Fu=rw,Fog=r --files-from="${MANIFEST}" \
        --exclude='anca-elements/' \
        --exclude='f1-stream/replays-mp4/' \
        --exclude='tv/replays-mp4/' \
        --exclude='tv/recordings/' \
        --exclude='poison-fountain/cache/' \
        "${BACKUP_ROOT}/" "${PVE_BACKUP_DEST}/" || STATUS=1
else
    log "No changed files in manifest, nothing to sync"
fi

if (( BATCH )); then
    for l in preseed sda_incremental; do
        printf '%s %s %s %s %s %s\n' "$l" "${LEG_RAN[$l]}" "${LEG_FILES[$l]}" "${LEG_BYTES[$l]}" "${LEG_SECONDS[$l]}" "${LEG_RC[$l]}"
    done >>"$COUNTERS"
    if (( STATUS == 0 )) && ! acknowledge; then STATUS=1; fi
    log "mirror batch: status=$STATUS literal_bytes=$((LEG_BYTES[preseed] + LEG_BYTES[sda_incremental])) files=$((LEG_FILES[preseed] + LEG_FILES[sda_incremental]))"
    exit "$STATUS"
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

# Path prefixes NOT on sda (must reach Synology directly).
NFS_SDA_BYPASS="${NFS_ROOT}/immich/"
NFS_SSD_BYPASS="${NFS_SSD_ROOT}/immich/"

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

if full_due nfs; then
    # Monthly: full sync with --delete for cleanup, restricted to bypass-list,
    # until both legs succeed once this month (full_due).
    # --delete here will reap legacy dirs on Synology (frigate, ollama,
    # audiblez, ebook2audiobook, *-backup, prometheus, loki, temp,
    # alertmanager) since they're no longer in NFS_FULL_INCLUDES.
    log "Monthly full NFS sync (immich-only — reaps legacy bypass dirs)..."
    NFS_FULL_OK=1
    run_leg nfs_full -rlt --delete "${NFS_FULL_INCLUDES[@]}" "${NFS_ROOT}/" "${NFS_DEST}/" \
        && log "  OK: nfs/ full sync (immich-only)" || { warn "nfs/ full sync failed"; STEP2_STATUS=1; NFS_FULL_OK=0; }
    # nfs-ssd: immich-only (2026-06-01) — --delete reaps legacy ollama/llamacpp.
    run_leg nfs_ssd_full -rlt --delete "${NFS_FULL_INCLUDES[@]}" "${NFS_SSD_ROOT}/" "${NFS_SSD_DEST}/" \
        && log "  OK: nfs-ssd/ full sync (immich-only)" || { warn "nfs-ssd/ full sync failed"; STEP2_STATUS=1; NFS_FULL_OK=0; }
    (( !NFS_FULL_OK )) || full_done nfs
elif [ -s "${NFS_PENDING}" ]; then
    # Incremental: only sync changed files matching the bypass leg (immich).
    DEDUPED="${WORKDIR}/nfs-changes-deduped"
    NFS_LIST="${WORKDIR}/sync-nfs.list"
    SSD_LIST="${WORKDIR}/sync-nfs-ssd.list"
    sort -u "${NFS_PENDING}" > "${DEDUPED}"

    # Keep only files still present under each Immich prefix. A file deleted
    # between inotify capture and now (an Immich encoded-video temp file) is
    # skipped.
    : > "${NFS_LIST}"; : > "${SSD_LIST}"
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        case "$f" in
            "${NFS_SDA_BYPASS}"*) printf '%s\n' "${f#"${NFS_ROOT}"/}" >> "${NFS_LIST}" ;;
            "${NFS_SSD_BYPASS}"*) printf '%s\n' "${f#"${NFS_SSD_ROOT}"/}" >> "${SSD_LIST}" ;;
        esac
    done < "${DEDUPED}"

    # HDD NFS — include only immich/ paths.
    NFS_COUNT=$(wc -l < "${NFS_LIST}")
    if [ "${NFS_COUNT}" -gt 0 ]; then
        run_leg nfs_incremental -rlt --files-from="${NFS_LIST}" "${NFS_ROOT}/" "${NFS_DEST}/" \
            && log "  OK: nfs/ (${NFS_COUNT} immich files)" \
            || { warn "nfs/ incremental failed"; STEP2_STATUS=1; }
    fi

    # SSD NFS — immich-only (2026-06-01); ollama/llamacpp are live-only, no Synology copy.
    SSD_COUNT=$(wc -l < "${SSD_LIST}")
    if [ "${SSD_COUNT}" -gt 0 ]; then
        run_leg nfs_ssd_incremental -rlt --files-from="${SSD_LIST}" "${NFS_SSD_ROOT}/" "${NFS_SSD_DEST}/" \
            && log "  OK: nfs-ssd/ (${SSD_COUNT} files)" \
            || { warn "nfs-ssd/ incremental failed"; STEP2_STATUS=1; }
    fi

    TOTAL=$(wc -l < "${DEDUPED}")
    log "  Processed ${TOTAL} change events (${NFS_COUNT} nfs/immich + ${SSD_COUNT} nfs-ssd files listed)"
else
    log "  No NFS changes to sync"
fi
# Immich Postgres WAL archive and weekly bases (2026-12-27): the whole
# folders every night, whatever the change log holds. One dropped inotify
# event would leave a hole in the WAL, and every restore past a hole fails.
# rsync skips files already there by size and mtime, so a quiet night reads
# two directory listings. No --delete: the restore test prunes the host copy
# after a pass, and the monthly full sync above reaps the Synology's.
WAL_MISSING=0
PG_ARCHIVE_DIRS=()
for d in postgresql-wal postgresql-base; do
    [ -d "${NFS_ROOT}/immich/${d}" ] && PG_ARCHIVE_DIRS+=("${NFS_ROOT}/./immich/${d}")
done
if (( ${#PG_ARCHIVE_DIRS[@]} )); then
    if run_leg immich_pg_archive -rlt --relative "${PG_ARCHIVE_DIRS[@]}" "${NFS_DEST}/"; then
        log "  OK: Immich Postgres archive folders"
    else
        warn "Immich Postgres archive copy failed"; STEP2_STATUS=1
    fi
    # Then list what the Synology holds and count the segments missing there
    # between the host's oldest and newest (ImmichWalOffsiteGap).
    if [ -d "${NFS_ROOT}/immich/postgresql-wal" ]; then
        SYNO_WAL="${WORKDIR}/synology-wal.list"
        if ssh -o BatchMode=yes "${SYNOLOGY}" "ls -1 /volume1/Backup/Viki/nfs/immich/postgresql-wal" > "${SYNO_WAL}"; then
            wal_missing "${NFS_ROOT}/immich/postgresql-wal" "${SYNO_WAL}" > "${WORKDIR}/wal-missing.list"
            WAL_MISSING=$(wc -l < "${WORKDIR}/wal-missing.list")
            head -5 "${WORKDIR}/wal-missing.list" | while IFS= read -r m; do warn "missing WAL segment ${m} on the Synology"; done
            log "  Immich WAL on the Synology: ${WAL_MISSING} segment(s) missing"
        else
            warn "could not list the Synology's Immich WAL copy"; STEP2_STATUS=1; WAL_MISSING=""
        fi
    fi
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
if [ "${STATUS}" -eq 0 ] && ! acknowledge; then
    STATUS=1
fi
if [ "${STATUS}" -eq 0 ]; then
    touch "${BACKUP_ROOT}/.last-offsite-sync"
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

# --- NAS disk health (added 2026-12-30) ---
#
# DSM writes a daily report of each disk's SMART attributes, hibernation count
# and self-test log at 00:00, readable without root. Reading it here, while the
# night's copy keeps the disks spinning anyway, adds no wake-up; a SMART query
# of a sleeping disk would wake it. Alerts: "NAS Disks" in
# alert_rules/nas-disks.yaml. Best-effort like the capacity gauges above.
SYNO_DISK_REPORTS="${SYNO_DISK_REPORTS:-/var/log/diskprediction}"
SYNO_DISK_METRICS=()
if SYNO_DISK_JSON=$(ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no \
        "${SYNOLOGY_SSH:-Administrator@192.168.1.13}" \
        "cat \"\$(ls -1 ${SYNO_DISK_REPORTS}/data-*.json | tail -1)\"" 2>/dev/null); then
    mapfile -t SYNO_DISK_METRICS < <(python3 -I -c '
import json, sys, calendar, time
NAMES = {"9": "power_on_hours", "4": "start_stop_count", "5": "reallocated_sectors",
         "197": "pending_sectors", "198": "offline_uncorrectable", "199": "crc_errors",
         "194": "temperature_celsius"}
for d in json.load(sys.stdin).get("disks", []):
    lab = "{disk=\"%s\",serial=\"%s\"}" % (d["path"].rsplit("/", 1)[-1], d["serial"].strip())
    for a in d.get("smart_attr", []):
        if a[0] in NAMES:
            print("nas_disk_%s%s %d" % (NAMES[a[0]], lab, int(a[-1].split()[0])))
    print("nas_disk_hibernations%s %d" % (lab, int(d["hibernation"]["hibernation"])))
    tests = [calendar.timegm(time.strptime(t["time"], "%Y/%m/%d %H:%M:%S")) for t in d.get("smart_test_log", [])]
    print("nas_disk_last_selftest_timestamp_seconds%s %d" % (lab, max(tests, default=0)))
' <<<"${SYNO_DISK_JSON}" 2>/dev/null) || SYNO_DISK_METRICS=()
fi
[ "${#SYNO_DISK_METRICS[@]}" -gt 0 ] || warn "could not read the NAS disk report — skipping disk gauges"

# backup_last_success_timestamp moves only when every leg that decides
# STATUS succeeded; until 2026-12-27 it moved on failed nights too. A failed
# preseed does not fail the night (the pass after it copies the directory),
# so it shows as a failed leg only.
METRICS=("offsite_sync_last_status ${STATUS}")
[ "${STATUS}" -ne 0 ] || METRICS+=("backup_last_success_timestamp $(date +%s)")
if [ -f "$COUNTERS" ]; then
    while read -r l ran files bytes elapsed code; do
        [[ $l == preseed || $l == sda_incremental ]] || continue
        [[ "$ran $files $bytes $elapsed $code" =~ ^1\ [0-9]+\ [0-9]+\ [0-9.]+\ [0-9]+$ ]] || continue
        LEG_RAN[$l]=1
        LEG_FILES[$l]=$((LEG_FILES[$l] + files))
        LEG_BYTES[$l]=$((LEG_BYTES[$l] + bytes))
        LEG_SECONDS[$l]=$(awk -v a="${LEG_SECONDS[$l]}" -v b="$elapsed" 'BEGIN {printf "%.3f",a+b}')
        if (( code != 0 )); then LEG_RC[$l]=$code; fi
    done <"$COUNTERS"
    rm -f "$COUNTERS"
fi
FAILED_LEGS=0 TOTAL_FILES=0 TOTAL_BYTES=0
for l in "${LEGS[@]}"; do
    failed=0; [ "${LEG_RC[$l]}" -eq 0 ] || failed=1
    FAILED_LEGS=$((FAILED_LEGS + failed))
    TOTAL_FILES=$((TOTAL_FILES + LEG_FILES[$l]))
    TOTAL_BYTES=$((TOTAL_BYTES + LEG_BYTES[$l]))
    METRICS+=(
        "offsite_sync_leg_ran{leg=\"${l}\"} ${LEG_RAN[$l]}"
        "offsite_sync_leg_duration_seconds{leg=\"${l}\"} ${LEG_SECONDS[$l]}"
        "offsite_sync_leg_files_transferred{leg=\"${l}\"} ${LEG_FILES[$l]}"
        "offsite_sync_leg_literal_bytes{leg=\"${l}\"} ${LEG_BYTES[$l]}"
        "offsite_sync_leg_failed{leg=\"${l}\"} ${failed}"
        "offsite_sync_leg_exit_code{leg=\"${l}\"} ${LEG_RC[$l]}"
    )
done
METRICS+=(
    "offsite_sync_duration_seconds $(awk -v s="${RUN_START}" -v e="${EPOCHREALTIME}" 'BEGIN { printf "%.3f", e - s }')"
    "offsite_sync_files_transferred ${TOTAL_FILES}"
    "offsite_sync_literal_bytes ${TOTAL_BYTES}"
    "offsite_sync_failed_legs ${FAILED_LEGS}"
)
[ -z "${WAL_MISSING}" ] || METRICS+=("offsite_immich_wal_missing_segments ${WAL_MISSING}")
case "${SYNO_AVAIL}" in
    ''|*[!0-9]*) warn "could not read Synology /volume1 capacity — skipping gauges" ;;
    *) METRICS+=("offsite_dest_available_bytes ${SYNO_AVAIL}" "offsite_dest_size_bytes ${SYNO_SIZE}") ;;
esac
METRICS+=("${SYNO_DISK_METRICS[@]}")
log "totals: files=${TOTAL_FILES} literal_bytes=${TOTAL_BYTES} failed_legs=${FAILED_LEGS}"
push_metrics "${METRICS[@]}"

exit "${STATUS}"
