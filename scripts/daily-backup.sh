#!/usr/bin/env bash
# daily-backup — 3-2-1 backup: PVC file copy + SQLite + OPNsense + PVE config to sda
# Deploy to PVE host at /usr/local/bin/daily-backup
# Schedule: Daily 05:00 via systemd timer
set -euo pipefail

# --- Configuration ---
BACKUP_ROOT="${DAILY_BACKUP_ROOT:-/mnt/backup}"
PVC_MOUNT="${DAILY_BACKUP_PVC_MOUNT:-/tmp/pvc-mount}"
PUSHGATEWAY="${DAILY_BACKUP_PUSHGATEWAY:-http://10.0.20.100:30091}"
PUSHGATEWAY_JOB="daily-backup"
LOCKFILE="${DAILY_BACKUP_LOCKFILE:-/run/daily-backup.lock}"
MANIFEST="${BACKUP_ROOT}/.changed-files"
MAPPING_CACHE="${BACKUP_ROOT}/.lv-pvc-mapping.json"
KUBECONFIG="${KUBECONFIG:-/root/.kube/config}"
export KUBECONFIG
# The snapshot run's inventory (format in lvm-pvc-snapshot). Step 1 copies
# exactly the snapshots it lists, and nothing from an older run.
SNAP_INVENTORY="${PVC_SNAP_INVENTORY:-/var/lib/lvm-pvc-snapshot/inventory}"
# 20 h: a daytime rerun still copies last night's snapshots, but the next
# night never copies the night before's when its own snapshot run failed.
SNAP_MAX_AGE="${DAILY_BACKUP_SNAP_MAX_AGE:-72000}"
# LUKS: the backup key opens every encrypted volume through its own keyslot.
# Each volume's key, cached after its first open (see luks_open).
LUKS_KEY="${DAILY_BACKUP_LUKS_KEY:-/root/.luks-backup-key}"
LUKS_VOLUME_KEYS="${DAILY_BACKUP_VOLUME_KEYS:-/root/.luks-volume-keys}"
RUN_START=$(date +%s)

# --- Logging ---
log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
warn() { log "WARN: $*" >&2; }
die()  { log "FATAL: $*" >&2; push_metrics 1 0; exit 1; }

# --- Manifest append helper ---
# Both daily-backup and nfs-mirror append to /mnt/backup/.changed-files.
# If their runs overlap (e.g. nfs-mirror Mon 04:11 still running when
# daily-backup starts Mon 05:00) the appends can interleave mid-line.
# `flock -x` on a sibling lock file makes appends atomic across processes.
MANIFEST_LOCK="${MANIFEST}.lock"
manifest_append() {
    (
        flock -x 200
        cat >> "${MANIFEST}"
    ) 200>"${MANIFEST_LOCK}"
}

# Cap manifest size to prevent unbounded growth (e.g. Synology unreachable
# for many days, every daily-backup keeps appending). At >500k lines,
# `--files-from=` rsync becomes pathological — fall back to a full Step 1
# sync by signalling offsite-sync to ignore the manifest this round.
MANIFEST_MAX_LINES=500000
check_manifest_size() {
    [ -f "${MANIFEST}" ] || return 0
    local lines
    lines=$(wc -l < "${MANIFEST}" 2>/dev/null || echo 0)
    if [ "${lines:-0}" -gt "${MANIFEST_MAX_LINES}" ]; then
        warn "manifest at ${lines} lines (>${MANIFEST_MAX_LINES}) — flagging next offsite-sync as full"
        touch "${BACKUP_ROOT}/.force-full-sync"
    fi
}

# sqlite_copy <src> <dest>: copy the SQLite database <src>, which sits on a
# read-only snapshot, to <dest>, with the rows still in its -wal. Sets
# SQLITE_METHOD (vacuum or raw+wal) and SQLITE_ERROR, the text of each
# failed attempt. Returns 1 when no checked copy could be made; <dest>, the
# last checked copy, is then left as it was.
#
# VACUUM INTO, not `.backup`: on a read-only snapshot of a WAL database the
# app had open, `.backup` copies 100 pages per step, sees the -shm as changed
# at each step and starts again from page 1, forever. Until 2026-12-26 that
# hit the 300 s timeout every night for calibre app.db, navidrome and
# immich-memories (20 of daily-backup's 30 minutes). VACUUM INTO reads in one
# transaction.
#
# When VACUUM INTO fails, the fallback copies the .db with its -wal and
# -journal: the snapshot is one instant, so the three are the state a power
# cut leaves. Opening the copy read-write replays the committed WAL rows and
# rolls back a hot journal, and journal_mode=DELETE folds them into the .db.
# Until 2026-12-27 the fallback published the bare .db, without the rows in
# its -wal, and its error text was thrown away (nine databases that night).
#
# Each copy is built in <dest>.partial and passes PRAGMA quick_check before
# it replaces <dest>. Any -wal, -shm or -journal beside <dest> goes first: a
# stale -wal would be replayed into the new file.
sqlite_copy() {
    local src=$1 dest=$2 stage="$2.partial" t=${SQLITE_TIMEOUT:-300} out rc=0 sfx uri
    SQLITE_METHOD="" SQLITE_ERROR=""
    rm -f "${stage}" "${stage}-wal" "${stage}-shm" "${stage}-journal"
    # With no -wal beside it, every committed row is in the .db, and the
    # snapshot does not change: open it immutable. Otherwise SQLite needs to
    # create the -shm of a WAL-mode database, which the read-only snapshot
    # refuses ("unable to open database file", 7 databases on 2026-12-28).
    # A non-empty -wal must be read, so those keep the plain read-only open.
    uri="file://${src}?mode=ro"
    [ -s "${src}-wal" ] || [ -e "${src}-journal" ] || uri+="&immutable=1"
    out=$(timeout "$t" sqlite3 "${uri}" \
        "VACUUM INTO '${stage//\'/\'\'}'" 2>&1 >/dev/null) || rc=$?
    if [ "$rc" = 0 ]; then
        SQLITE_METHOD=vacuum
    else
        SQLITE_ERROR="VACUUM INTO rc=${rc}: $(tr '\n' ' ' <<<"${out}" | head -c 300)"
        rm -f "${stage}" "${stage}-wal" "${stage}-shm" "${stage}-journal"
        rc=0 out=""
        cp -- "${src}" "${stage}" || rc=$?
        for sfx in -wal -journal; do
            if [ "$rc" = 0 ] && [ -s "${src}${sfx}" ]; then
                cp -- "${src}${sfx}" "${stage}${sfx}" || rc=$?
            fi
        done
        # The copies keep the source's mode, which may be read-only.
        [ "$rc" = 0 ] && { chmod u+w -- "${stage}"* || rc=$?; }
        if [ "$rc" = 0 ]; then
            out=$(timeout "$t" sqlite3 "${stage}" 'PRAGMA journal_mode=DELETE;' 2>&1) || rc=$?
        fi
        if [ "$rc" != 0 ] || [ "${out}" != delete ]; then
            SQLITE_ERROR+="; raw copy rc=${rc}: $(tr '\n' ' ' <<<"${out}" | head -c 300)"
            rm -f "${stage}" "${stage}-wal" "${stage}-shm" "${stage}-journal"
            return 1
        fi
        SQLITE_METHOD=raw+wal
    fi
    rc=0
    out=$(timeout "$t" sqlite3 "file://${stage}?mode=ro" 'PRAGMA quick_check;' 2>&1) || rc=$?
    rm -f "${stage}-wal" "${stage}-shm" "${stage}-journal"
    if [ "$rc" != 0 ] || [ "${out}" != ok ]; then
        SQLITE_ERROR+="${SQLITE_ERROR:+; }quick_check of the ${SQLITE_METHOD} copy rc=${rc}: $(tr '\n' ' ' <<<"${out}" | head -c 300)"
        SQLITE_METHOD=""
        rm -f "${stage}"
        return 1
    fi
    rm -f "${dest}-wal" "${dest}-shm" "${dest}-journal"
    mv -f -- "${stage}" "${dest}"
}

# pvc_rsync_filters <ns/pvc>: rsync options, one per line, that leave out
# what a volume's app rebuilds by itself.
#   nextcloud-data-encrypted: html/ is the app code, which the image's
#   entrypoint reinstalls; custom_apps/ the apps installed from the app
#   store, which `occ app:install` downloads again; data/appdata_*/preview/
#   the thumbnails, which Nextcloud regenerates. They were 11,286 + 136k of
#   the volume's 155k files: on 2026-12-28 walking html/ and the previews
#   took 406 s for 0 changed bytes. This copy is Nextcloud's only one since
#   the nextcloud-backup CronJob was retired on 2026-12-28. --delete-excluded
#   removes them from this week's copy too; earlier weeks keep theirs.
pvc_rsync_filters() {
    case "$1" in
        nextcloud/nextcloud-data-encrypted)
            printf '%s\n' --exclude=/html/ --exclude=/custom_apps/ '--exclude=/data/appdata_*/preview/' --delete-excluded ;;
    esac
}

# sqlite_export_wanted <ns/pvc> <path in the volume>: returns 1 for the
# databases of a Chromium profile (the proxy's browser profiles, chrome-emo,
# chrome-service). A browser profile is restored as a whole from pvc-data,
# which has their raw files, never one database at a time. They were 19 of
# the 54 exports on 2026-12-28.
sqlite_export_wanted() {
    case "$1" in
        proxy/proxy-profile-*|chrome-emo/*|chrome-service/*)
            case "$2" in
                chromium-data/*|Default/*|*/Default/*|.pki/nssdb/*|first_party_sets.db|*/first_party_sets.db|\
                *heavy_ad_intervention_opt_out.db|*declarative_performance_observer.db)
                    return 1 ;;
            esac ;;
    esac
    return 0
}

# sqlite_signature <db>: size and modification time (to the nanosecond) of
# the database and of its -wal and -journal, the files an export reads. The
# same signature on a later snapshot means the same database.
sqlite_signature() {
    local f sig=""
    for f in "$1" "$1-wal" "$1-journal"; do
        sig+="$(stat -c '%s %y' -- "${f}" 2>/dev/null || echo -);"
    done
    printf '%s\n' "${sig}"
}

# luks_open <device> <name>: open the LUKS snapshot <device> as <name>,
# read-write (see the caller). The backup key's keyslot costs 2.5 s of
# argon2id per open, about 80 s a night over 33 volumes (2026-12-29), so the
# first open of a volume caches its volume key in ${LUKS_VOLUME_KEYS}/<LUKS
# UUID> and later opens use that (0.2 s). A snapshot has its origin's UUID
# and volume key. The cache gives no access the host lacks: the backup key
# beside it opens the same volumes, and their copies on sda are plain files.
# cryptsetup checks a volume key against the header, so a key that no longer
# matches (a re-encrypted volume) fails, and the backup key opens the volume
# and replaces it.
luks_open() {
    local dev=$1 name=$2 uuid vk
    uuid=$(cryptsetup luksUUID "${dev}" 2>/dev/null) || uuid=""
    [[ "${uuid}" =~ ^[0-9a-f-]{36}$ ]] || uuid=""
    vk="${LUKS_VOLUME_KEYS}/${uuid}"
    if [ -n "${uuid}" ] && [ -f "${vk}" ]; then
        if cryptsetup open --type luks --volume-key-file "${vk}" "${dev}" "${name}" 2>/dev/null; then
            touch "${vk}"
            return 0
        fi
        log "  LUKS: the cached volume key of ${uuid} does not open ${dev}; using the backup key"
    fi
    [ -f "${LUKS_KEY}" ] || return 1
    cryptsetup open --type luks --key-file "${LUKS_KEY}" "${dev}" "${name}" || return 1
    [ -n "${uuid}" ] || return 0
    # Written to .new and renamed, so a killed run never leaves half a key.
    if ! ( umask 077 && mkdir -p "${LUKS_VOLUME_KEYS}" && rm -f "${vk}.new" \
            && cryptsetup luksDump --dump-volume-key --volume-key-file "${vk}.new" \
                --batch-mode --key-file "${LUKS_KEY}" "${dev}" >/dev/null \
            && mv "${vk}.new" "${vk}" ); then
        rm -f "${vk}.new"
        warn "could not cache the volume key of ${dev}; the next run uses the backup key again"
    fi
    return 0
}

# rsync_literal_bytes <rsync output>: the bytes rsync wrote, from --stats.
# Prints nothing when the output has no stats (rsync was killed).
rsync_literal_bytes() {
    sed -n -E 's/^Literal data: ([0-9,]+) bytes.*/\1/p' "$1" | tr -d , | tail -1
}

# read_inventory <file> <max-age-seconds>: load the snapshot run's inventory
# into INV_RUN, INV_AGE and INV_ENTRIES ("<state> <vg> <origin> <snap>").
# Returns 1 with the reason in INV_ERROR, and INV_ENTRIES empty, when it is
# missing, cut short, malformed or older than <max-age-seconds>.
read_inventory() {
    local file=$1 max_age=$2 body kind a b c n=0 end="" epoch="" e entries=()
    INV_RUN="" INV_AGE="" INV_ERROR="" INV_ENTRIES=()
    if ! body=$(cat -- "${file}" 2>/dev/null); then
        INV_ERROR="no snapshot inventory at ${file}: the snapshot run did not finish"
        return 1
    fi
    while IFS=$'\t' read -r kind a b c; do
        case "${kind}" in
            '#'*|'') ;;
            run) INV_RUN=$a epoch=$b ;;
            snap|failed|nospace) entries+=("${kind} ${a} ${b} ${c}"); n=$((n + 1)) ;;
            end) end=$a ;;
            *) INV_ERROR="unknown line '${kind}' in ${file}"; return 1 ;;
        esac
    done <<<"${body}"
    if ! [[ "${epoch}" =~ ^[0-9]+$ ]] || [ -z "${INV_RUN}" ]; then
        INV_ERROR="${file} has no run line"
        return 1
    fi
    if [ "${end}" != "${n}" ]; then
        INV_ERROR="${file} is cut short: ${n} entries, its end line says '${end}'"
        return 1
    fi
    INV_AGE=$(( $(date +%s) - epoch ))
    if [ "${INV_AGE}" -gt "${max_age}" ]; then
        INV_ERROR="the snapshot inventory of run ${INV_RUN} is ${INV_AGE} s old, stale past ${max_age} s"
        return 1
    fi
    for e in "${entries[@]}"; do
        read -r kind a b c <<<"${e}"
        if [ "${kind}" = snap ] && [ "${c}" != "${b}_snap_${INV_RUN}" ]; then
            INV_ERROR="${file} lists ${a}/${c}, which is not from run ${INV_RUN}"
            return 1
        fi
    done
    INV_ENTRIES=("${entries[@]}")
}

# Tests source the functions above without running a backup.
[ "${DAILY_BACKUP_SOURCE_ONLY:-0}" = 1 ] && return 0

# --- Locking ---
# Track whether we got SIGTERM/SIGINT so cleanup can push a non-success metric.
# Without this, a systemd timeout-kill leaves WeeklyBackupFailing alerts blind:
# the script never reaches the success push at the end and the metric goes stale
# silently. (Root cause of 2026-04-30 → 2026-05-09 silent-failure run.)
KILLED=""

cleanup() {
    # Recursively unmount /tmp/pvc-mount: previous SIGTERM'd runs left snapshot
    # mounts stacked here, which made every subsequent run start with an
    # already-occupied mountpoint and time out before reaching its own umount.
    while mountpoint -q "${PVC_MOUNT}" 2>/dev/null; do
        umount "${PVC_MOUNT}" 2>/dev/null || umount -l "${PVC_MOUNT}" 2>/dev/null || break
    done
    # Close any LUKS mappers we opened (or that were left over from a prior crash).
    for m in /dev/mapper/pvc-snap-*; do
        [ -e "$m" ] || continue
        cryptsetup close "$(basename "$m")" 2>/dev/null || true
    done
    rm -f "${LOCKFILE}" "${CHANGED_LIST:-}" "${RSYNC_OUT:-}"
    if [ -n "${KILLED}" ]; then
        # status=2 = aborted (matches lvm-pvc-snapshot's convention)
        push_metrics 2 "${TOTAL_BYTES:-0}"
    fi
}
trap cleanup EXIT
trap 'KILLED=1; exit 143' TERM INT

if ! ( set -o noclobber; echo $$ > "${LOCKFILE}" ) 2>/dev/null; then
    die "Another instance is running (PID $(cat "${LOCKFILE}" 2>/dev/null || echo unknown))"
fi

# Belt-and-braces: if a previous run was SIGTERM'd before its trap completed,
# /tmp/pvc-mount may have stacked mounts and stale LUKS mappers. The lock above
# guarantees we're alone, so it's safe to clean these up now.
while mountpoint -q "${PVC_MOUNT}" 2>/dev/null; do
    umount "${PVC_MOUNT}" 2>/dev/null || umount -l "${PVC_MOUNT}" 2>/dev/null || break
done
for m in /dev/mapper/pvc-snap-*; do
    [ -e "$m" ] || continue
    cryptsetup close "$(basename "$m")" 2>/dev/null || true
done

# --- Metrics ---
# daily_backup_bytes_synced is what this run wrote: rsync's literal bytes
# for the PVC copies plus the size of each SQLite export it published.
# Until 2026-12-27 it was `du -sb` of the whole week's pvc-data folder, a
# walk of every file (103.86 GB reported against 7.54 GB written that night).
push_metrics() {
    local status="${1:-0}" bytes="${2:-0}"
    cat <<EOF | curl -s --connect-timeout 5 --max-time 10 --data-binary @- "${PUSHGATEWAY}/metrics/job/${PUSHGATEWAY_JOB}" 2>/dev/null || true
daily_backup_last_run_timestamp $(date +%s)
daily_backup_last_status ${status}
daily_backup_bytes_synced ${bytes}
daily_backup_duration_seconds $(( $(date +%s) - RUN_START ))
daily_backup_rsync_bytes ${RSYNC_BYTES:-0}
daily_backup_sqlite_bytes ${SQLITE_BYTES:-0}
daily_backup_pvc_ok ${PVC_COUNT:-0}
daily_backup_pvc_partial ${PVC_PARTIAL:-0}
daily_backup_pvc_failed ${PVC_FAIL:-0}
daily_backup_pvc_missing ${PVC_MISSING:-0}
daily_backup_sqlite_ok ${SQLITE_OK:-0}
daily_backup_sqlite_raw_wal ${SQLITE_RAW:-0}
daily_backup_sqlite_unchanged ${SQLITE_UNCHANGED:-0}
daily_backup_sqlite_failed ${SQLITE_FAIL:-0}
EOF
}

# --- PVC name resolution ---
resolve_pvc_name() {
    local lv="$1"
    jq -r --arg lv "${lv}" '
        .items[] |
        select(.spec.csi.volumeHandle // "" | endswith($lv)) |
        "\(.spec.claimRef.namespace)/\(.spec.claimRef.name)"
    ' "${MAPPING_CACHE}" 2>/dev/null
}

# --- NFS Export Health Check ---
# Verify NFS exports are healthy before starting backup.
# Detects: missing /etc/exports, incorrect fsid=0 flag, unexpected exports.
# Added 2026-04-14 [PM-2026-04-14]: backup script accessed NFS causing stale handle
# propagation during the fsid=0 outage. Early check prevents cascading failures.
check_nfs_exports() {
    local exports_file="/etc/exports"
    local status=0

    if [ ! -f "${exports_file}" ]; then
        log "WARN: ${exports_file} does not exist — NFS exports may be unconfigured"
        return 1
    fi

    # Check for dangerous fsid=0 on /srv/nfs (breaks NFSv4 subdirectory path resolution)
    if grep -E '^/srv/nfs[[:space:]].*fsid=0' "${exports_file}" 2>/dev/null; then
        log "ERROR: /etc/exports contains fsid=0 on /srv/nfs — this will break all k8s NFS mounts!"
        log "ERROR: Remove fsid=0 and run: exportfs -ra && systemctl restart nfs-server"
        return 1
    fi

    # Verify NFS server is active
    if ! systemctl is-active --quiet nfs-server 2>/dev/null; then
        log "WARN: nfs-server is not running — NFS mounts will fail"
        return 1
    fi

    # Verify exports are actually loaded (exportfs -s lists active exports)
    local active_exports
    active_exports=$(exportfs -s 2>/dev/null | grep -c '/srv/nfs' || true)
    if [ "${active_exports:-0}" -eq 0 ]; then
        log "WARN: No /srv/nfs exports active in kernel — run: exportfs -ra"
        return 1
    fi

    log "NFS export health check passed (${active_exports} /srv/nfs export(s) active)"
    return 0
}

# --- Main ---
log "=== daily-backup starting ==="

if ! mountpoint -q "${BACKUP_ROOT}"; then
    die "${BACKUP_ROOT} is not mounted"
fi

# NFS export health check — warn but don't abort (backup can proceed with block storage PVCs)
check_nfs_exports || {
    log "WARN: NFS export health check failed — NFS-backed PVC backups may fail"
    STATUS=1
}

STATUS=0
TOTAL_BYTES=0
RSYNC_BYTES=0 SQLITE_BYTES=0 RSYNC_NO_STATS=""
PVC_COUNT=0 PVC_PARTIAL=0 PVC_FAIL=0 PVC_MISSING=0
SQLITE_OK=0 SQLITE_RAW=0 SQLITE_FAIL=0 SQLITE_UNCHANGED=0

# DO NOT truncate the manifest here.
#
# Truncation lives in offsite-sync-backup (only on successful sync). If
# offsite-sync failed yesterday — Synology unreachable, transient error —
# the manifest holds yesterday's unconsumed file list. Truncating at the
# start of today's daily-backup would silently lose those entries; they'd
# only reach Synology on the next monthly full sync.
#
# Appending duplicates across multiple runs is harmless — rsync transfers
# each file once. If the manifest grows pathologically (Synology down for
# weeks), the OffsiteBackupSync{Stale,Failing} alerts catch it.

# NFS data is synced to Synology via two paths: nfs-mirror → sda → Step 1
# for the curated subset, and inotify + Step 2 for the sda-bypass list.

# ============================================================
# STEP 1: PVC file-level copy from LVM thin snapshots
# ============================================================
log "--- Step 1: PVC file copy from snapshots ---"
WEEK=$(date +%Y-%W)
PREV=$(ls -1d "${BACKUP_ROOT}/pvc-data"/????-?? 2>/dev/null | tail -1 || true)
# The first run of a week starts a new pvc-data/<week>/ whose unchanged files
# are hard links into last week's (--link-dest). Those links are not in the
# change list below; offsite-sync sees the new week and links it on the
# Synology to its copy of last week before it sends the list.
# Files this run actually wrote, relative to BACKUP_ROOT, for the sync
# manifest. Filled per PVC from rsync's own report.
CHANGED_LIST=$(mktemp)
RSYNC_OUT=$(mktemp)
# The SQLite exports of this week: one line "<ns/pvc>/<path>\t<signature>"
# per export, appended after it is published; the last line for a database
# wins. A database whose signature has not changed since its export this
# week is not exported again: until 2026-12-28 every database was exported
# every night, 436 MB, of which 166-291 MB came from volumes where rsync
# wrote 0 bytes. The file lives in the week's folder, so a new week starts
# with none and exports every database once.
SQLITE_STATE="${BACKUP_ROOT}/sqlite-backup/${WEEK}/.exported"
declare -A SQLITE_EXPORTED=()
if [ -f "${SQLITE_STATE}" ]; then
    while IFS=$'\t' read -r db_key db_sig; do
        SQLITE_EXPORTED["${db_key}"]=${db_sig}
    done < "${SQLITE_STATE}"
fi

# Cache LV→PVC mapping (fallback if kubectl is down next time)
if kubectl get pv -o json > /tmp/pv-list.json 2>/dev/null; then
    cp /tmp/pv-list.json "${MAPPING_CACHE}"
    rm -f /tmp/pv-list.json
fi

if [ ! -f "${MAPPING_CACHE}" ]; then
    warn "No PV mapping cache and kubectl unavailable — skipping PVC copy"
    STATUS=1
else
    mkdir -p "${PVC_MOUNT}"

    # Copy exactly the volumes in the last snapshot run's inventory, every VG
    # it covered (LVM_SNAP_VGS there). Until 2026-12-27 this listed origins
    # with lvs and took each one's newest snapshot, so a volume the snapshot
    # run had stopped covering (the Renovate caches excluded that day) or
    # failed to snapshot was copied from an older run, and no one was told.
    # A volume the run meant to snapshot but could not is now "missing": its
    # earlier copies stay and the run fails. Without a fresh inventory no
    # volume is copied and the run fails.
    if ! read_inventory "${SNAP_INVENTORY}" "${SNAP_MAX_AGE}"; then
        warn "no PVC is copied: ${INV_ERROR}. Earlier copies are kept."
        STATUS=1
    elif [ "${#INV_ENTRIES[@]}" -eq 0 ]; then
        warn "snapshot run ${INV_RUN} lists no volumes, so no PVC is copied"
        STATUS=1
    else
        log "  snapshot run ${INV_RUN} (${INV_AGE} s ago): ${#INV_ENTRIES[@]} volume(s)"
    fi
    # pvc_done <result>: log one volume's time and bytes and add them up.
    pvc_done() {
        log "  pvc ${ns_pvc}: result=$1 seconds=$(( $(date +%s) - pvc_start )) rsync_bytes=${pvc_rsync_bytes} sqlite_bytes=${pvc_sqlite_bytes}${pvc_no_stats:+ rsync_stats=missing}"
        RSYNC_BYTES=$((RSYNC_BYTES + pvc_rsync_bytes))
        SQLITE_BYTES=$((SQLITE_BYTES + pvc_sqlite_bytes))
        TOTAL_BYTES=$((RSYNC_BYTES + SQLITE_BYTES))
        [ -z "${pvc_no_stats}" ] || RSYNC_NO_STATS=$((RSYNC_NO_STATS + 1))
    }
    for entry in "${INV_ENTRIES[@]}"; do
        read -r state vg origin_lv snap <<<"${entry}"
        # Proxmox-CSI dynamic PVCs only, as before the inventory.
        [[ "${origin_lv}" == vm-9999-pvc-* ]] || continue

        # Resolve human-readable name
        ns_pvc=$(resolve_pvc_name "${origin_lv}")
        if [ -z "${ns_pvc}" ] || [ "${ns_pvc}" = "null/null" ]; then
            warn "Cannot resolve PVC name for ${origin_lv}, skipping"
            continue
        fi

        # Skip-list: PVCs we deliberately don't copy to sda or the Synology.
        #   nextcloud-data-proxmox — orphaned pre-encryption PV (Released,
        #   Retain). Nextcloud moved to nextcloud-data-encrypted on 2026-04-13;
        #   this old unencrypted PV lingers (Retain) and was still being backed
        #   up weekly, filling the Synology. Stop copying it (2026-06-01).
        #   repowise/repowise-workspace — the Corpus: git clones of every
        #   Forgejo repo plus their derived SQLite indexes. Entirely
        #   regenerable (the reconciler re-clones and reindexes from scratch),
        #   and every byte of it already lives in Forgejo, which is backed up.
        #   LVM snapshots are kept for 7-day rollback; only the sda and Synology
        #   legs are skipped. Same rationale as ollama / prometheus-backup.
        case "${ns_pvc}" in
            nextcloud/nextcloud-data-proxmox)
                log "  skip ${ns_pvc} (orphaned pre-encryption PVC)"
                continue ;;
            repowise/repowise-workspace)
                log "  skip ${ns_pvc} (regenerable index, live-only)"
                continue ;;
            # Database and object-store volumes whose own backup job already
            # writes a restorable copy to /srv/nfs, which nfs-mirror (or, for
            # Immich, offsite-sync Step 2) carries to sda and the Synology.
            # Copying their raw files here as well sent the same data to the
            # Synology twice: on 2026-12-05 these five were 72.7k of the 75.2k changed
            # files and 11.6 of the 17.5 GB, and garage-data hit the 30-minute
            # rsync timeout three nights running (12-03..12-05), which failed
            # the whole backup. Raw database files copied from a live snapshot
            # are also a worse restore source than the dumps. Before each was
            # added (2026-12-05) its job had succeeded on the two previous
            # nights and its newest copy was on the Synology. Their LVM
            # snapshots (lvm-pvc-snapshot, 3 days) are unchanged. Copies
            # already in pvc-data/<week>/ age out with the 4-week prune.
            immich/immich-postgresql-data-encrypted)
                # immich/postgresql-backup: pg_dumpall to
                # /srv/nfs/immich/postgresql/dump_<date>.sql.gz, 14 kept;
                # to the Synology by Step 2 (immich bypasses sda).
                log "  skip ${ns_pvc} (covered by immich/postgresql-backup dumps)"
                continue ;;
            rybbit/rybbit-clickhouse-data-proxmox)
                # rybbit/clickhouse-backup: chunked native export to
                # /srv/nfs/clickhouse-backup/<date>/.
                log "  skip ${ns_pvc} (covered by rybbit/clickhouse-backup)"
                continue ;;
            garage/garage-data-encrypted)
                # garage/garage-backup: rclone sync of every bucket to
                # /srv/nfs/cloud-buckets/{current,<date>}/, 7 nights. The
                # data blocks are useless without garage-meta anyway, and
                # garage-meta stays in this backup.
                log "  skip ${ns_pvc} (covered by garage/garage-backup)"
                continue ;;
            agent-pool/agent-pool-data-encrypted)
                # agent-pool/agent-pool-auths-backup: the Pool's sign-ins go to
                # Vault secret/agent-pool-auths every hour. A plaintext copy on
                # sda and the Synology would hold live refresh tokens, and a
                # restored stale Codex token signs the account out (spec 003,
                # sub.backup). The config is rebuilt from Vault on each start.
                log "  skip ${ns_pvc} (covered by agent-pool/agent-pool-auths-backup to Vault)"
                continue ;;
            claude-sessions/claude-sessions-data-encrypted)
                # claude-sessions/clickhouse-backup: a nightly clickhouse-backup
                # snapshot of every table, raw netsec included, to
                # /srv/nfs/claude-sessions-backup/snap-* (files/snapshot.sh in
                # stacks/claude-sessions, ADR-0063).
                log "  skip ${ns_pvc} (covered by claude-sessions/clickhouse-backup)"
                continue ;;
            garage/garage-meta-encrypted)
                # Garage's metadata indexes the data blocks of
                # garage-data-encrypted, which no copy outside the host holds
                # (skipped above), so a copy of it restores nothing. A Garage
                # restore re-uploads the objects from garage-backup's bucket
                # copies (docs/runbooks/garage.md). Its LMDB file is rewritten
                # all day: 4.3 GB and 357 s a night on 2026-12-28. The LVM
                # snapshots keep it together with the data for 3 days.
                log "  skip ${ns_pvc} (its data blocks are not copied; covered by garage/garage-backup)"
                continue ;;
            mailserver/mailserver-data-encrypted)
                # mailserver/mailserver-backup: rsync --link-dest of the mail
                # and its state to /srv/nfs/mailserver-backup/<week>/. Only
                # the container logs are left out of that copy.
                log "  skip ${ns_pvc} (covered by mailserver/mailserver-backup)"
                continue ;;
            # Volumes that hold a second copy of data another backup already
            # covers (added 2026-12-28; each claim was checked live that day).
            # Their LVM snapshots are unchanged.
            vault/audit-vault-0|vault/audit-vault-1|vault/audit-vault-2)
                # Vault's audit log. The audit-tail sidecar ships every line
                # to Loki ({job="vault/audit-tail"}, 26 weeks), and
                # vault-audit-rotate gzips the log to
                # /srv/nfs/vault-backup/audit/ (30 days) before truncating it.
                log "  skip ${ns_pvc} (audit log is in Loki and vault-audit-rotate's archives)"
                continue ;;
            vault/data-vault-1|vault/data-vault-2)
                # Raft followers: the same data as data-vault-0, which stays
                # in this backup (all three voters at one index on
                # 2026-12-28). A restore uses a raft snapshot from
                # vault-raft-backup (/srv/nfs/vault-backup, 30 days) or
                # data-vault-0; the followers rejoin and replicate.
                log "  skip ${ns_pvc} (Raft follower of data-vault-0; covered by vault-raft-backup)"
                continue ;;
            technitium/technitium-secondary-config-encrypted|technitium/technitium-tertiary-config-encrypted)
                # Replicas: their zones come from the primary by catalog
                # zone and AXFR, and the technitium-config Job sets their
                # per-instance settings again on a rebuilt volume
                # (stacks/technitium, config.tf). The primary's volume stays
                # in this backup.
                log "  skip ${ns_pvc} (replica of technitium-primary-config-encrypted)"
                continue ;;
            chrome-service/chrome-service-profile-encrypted)
                # chrome-service/chrome-service-backup: rsync --link-dest of
                # the profile to /srv/nfs/chrome-service-backup/<date>/ daily,
                # 14 generations, which nfs-mirror carries to sda.
                log "  skip ${ns_pvc} (covered by chrome-service/chrome-service-backup)"
                continue ;;
        esac

        if [ "${state}" != snap ]; then
            warn "missing: ${ns_pvc} (${vg}/${origin_lv}) has no snapshot from run ${INV_RUN} (${state}); its earlier copies are kept"
            PVC_MISSING=$((PVC_MISSING + 1))
            continue
        fi
        pvc_start=$(date +%s) pvc_rsync_bytes=0 pvc_sqlite_bytes=0 pvc_no_stats=""

        # Detect LUKS-encrypted volumes and set up mount device
        LUKS_NAME=""
        MOUNT_DEV="/dev/${vg}/${snap}"
        MOUNT_OPTS="ro"
        if blkid -o value -s TYPE "/dev/${vg}/${snap}" 2>/dev/null | grep -q 'crypto_LUKS'; then
            # Clean up any stale LUKS mapping for this snapshot from a previous crashed run
            STALE_LUKS="pvc-snap-$(echo "${snap}" | md5sum | cut -c1-12)"
            if [ -e "/dev/mapper/${STALE_LUKS}" ]; then
                umount "/dev/mapper/${STALE_LUKS}" 2>/dev/null || true
                cryptsetup close "${STALE_LUKS}" 2>/dev/null || true
            fi
            LUKS_NAME="pvc-snap-$(echo "${snap}" | md5sum | cut -c1-12)"
            # Read-write, so that the read-only mount below replays the ext4
            # journal into the snapshot, as it does for the unencrypted
            # volumes (a thin snapshot is a writable LV). Until 2026-12-28
            # the mapping was --readonly and the mount noload: the journal was
            # skipped, and a file written just before the snapshot could not
            # be read ("Structure needs cleaning", Redis's acl/users.acl
            # partial on 12-13, 12-16, 12-18, 12-24 and 12-28). The replay
            # writes the state a restore of this snapshot would mount anyway.
            if luks_open "/dev/${vg}/${snap}" "${LUKS_NAME}" 2>&1; then
                MOUNT_DEV="/dev/mapper/${LUKS_NAME}"
                log "  LUKS: decrypted ${snap} → ${LUKS_NAME}"
            else
                warn "Failed to decrypt LUKS snapshot ${snap}"
                PVC_FAIL=$((PVC_FAIL + 1))
                pvc_done decrypt-failed
                continue
            fi
        fi

        # Mount snapshot read-only, rsync files.
        #
        # 120s, retried once, since 2026-08-16 (was a single 30s attempt).
        # freshrss was skipped on 2026-08-16 with a bare "Failed to mount
        # snapshot" and no error text from mount itself — the signature of
        # `timeout` SIGTERM-ing it rather than mount reporting a problem. That
        # run's PVC phase took 50 minutes against 17 the day before for the
        # same 77 PVCs, so the spindle was heavily contended; both `ro` and
        # `ro,noload` mount the same snapshot fine when it is not.
        #
        # 30s was also the tightest budget in the script by a wide margin
        # (rsync 1800s, sqlite 300s, /etc/pve rsync 300s) while being the step
        # that has to activate a thin snapshot on the contended disk. One
        # missed PVC costs a day of history for that volume AND marks the whole
        # backup failed, which is a poor trade against waiting another 90s.
        mount_ok=0
        for attempt in 1 2; do
            if timeout 120 mount -o "${MOUNT_OPTS}" "${MOUNT_DEV}" "${PVC_MOUNT}" 2>&1; then
                mount_ok=1
                [ "${attempt}" -eq 2 ] && log "  mount of ${snap} succeeded on retry"
                break
            fi
            # A partial mount would make the retry fail with EBUSY; clear it.
            umount "${PVC_MOUNT}" 2>/dev/null || true
            [ "${attempt}" -eq 1 ] && sleep 5
        done
        if [ "${mount_ok}" -eq 1 ]; then
            dst="${BACKUP_ROOT}/pvc-data/${WEEK}/${ns_pvc}"
            mkdir -p "${dst}"
            rsync_rc=0
            # Per-PVC rsync timeout (30 min). Without this, a single hung
            # PVC blocks the entire backup until systemd's TimeoutStartSec
            # kills the script (4h ceiling), leaving every later PVC
            # unbacked and silently triggering WeeklyBackupFailing. Picked
            # 30 min as well above the largest PVC's normal copy time
            # (immich-postgres ~10 GiB, ~3 min on local ext4) and well
            # below the unit-level budget so we still have headroom to
            # finish the rest.
            # --out-format lists what rsync wrote (">f" new or changed file,
            # "hf" new hard link, "cL" new symlink); files it hard-linked
            # from --link-dest are not listed. Only those go to the sync
            # manifest. -H keeps hard links inside a volume as links.
            # %i is always 11 characters, and an item whose attributes are all
            # unchanged prints spaces in place of the dots ("hf" + 9 spaces).
            # The sed skips exactly 11 + the separator: until 2026-12-15 it
            # stopped at the first space, so such a hard link went into the
            # manifest with 9 leading spaces, offsite-sync Step 1 failed on the
            # missing path (rsync 23) and kept failing on the kept manifest.
            # A timed-out copy is retried once. The second rsync skips what the
            # first one wrote, so it finishes a slow night instead of starting
            # over (2026-12-08: nextcloud-data-encrypted, normally 3-4 min, hit
            # the 30 min limit once on a contended disk).
            # --stats adds rsync's totals after the item lines; "Literal data"
            # is the bytes it wrote, counted per volume. A killed rsync prints
            # no totals, and the volume's bytes are then marked incomplete.
            mapfile -t pvc_filters < <(pvc_rsync_filters "${ns_pvc}")
            for rsync_attempt in 1 2; do
                rsync_rc=0
                timeout 1800 rsync -aH --delete --stats "${pvc_filters[@]}" \
                    ${PREV:+--link-dest="${PREV}/${ns_pvc}/"} \
                    --out-format='%i %n' \
                    "${PVC_MOUNT}/" "${dst}/" > "${RSYNC_OUT}" || rsync_rc=$?
                # Listed even after a timeout or partial run: what was written is on sda.
                sed -n -E 's/^(>f|hf|cL).{9} //p' "${RSYNC_OUT}" | \
                    sed "s|^|pvc-data/${WEEK}/${ns_pvc}/|" >> "${CHANGED_LIST}"
                attempt_bytes=$(rsync_literal_bytes "${RSYNC_OUT}")
                if [ -n "${attempt_bytes}" ]; then
                    pvc_rsync_bytes=$((pvc_rsync_bytes + attempt_bytes))
                else
                    pvc_no_stats=1
                fi
                if [ "$rsync_rc" -ne 124 ] || [ "$rsync_attempt" -eq 2 ]; then
                    break
                fi
                log "  rsync timed out for ${ns_pvc} after 30 min — retrying once"
            done
            if [ "$rsync_rc" -eq 0 ]; then
                PVC_COUNT=$((PVC_COUNT + 1))
                pvc_result=ok
            elif [ "$rsync_rc" -eq 23 ] && [ -n "${LUKS_NAME}" ]; then
                # rsync 23 = partial transfer: rsync could not read some
                # files (until 2026-12-28 mostly on noload mounts, which
                # skipped the journal). The files rsync could not read keep their earlier
                # copy (rsync deletes nothing after an I/O error), so the copy
                # is incomplete. Until 2026-12-27 it counted as OK (redis on
                # 12-13, 12-16, 12-18 and 12-24). rsync's own error lines,
                # on stderr, name the files.
                PVC_PARTIAL=$((PVC_PARTIAL + 1))
                pvc_result=partial
                warn "partial rsync (rc=23) for ${ns_pvc}: some files keep an earlier copy"
            elif [ "$rsync_rc" -eq 124 ]; then
                # `timeout` exit 124 = wall-clock killed the rsync. Track
                # separately so the next run still produces a metric and
                # doesn't pretend nothing happened.
                warn "rsync timed out twice for ${ns_pvc} (30 min each) — moving on"
                PVC_FAIL=$((PVC_FAIL + 1))
                pvc_result=timeout
            else
                warn "rsync failed for ${ns_pvc} (rc=$rsync_rc)"
                PVC_FAIL=$((PVC_FAIL + 1))
                pvc_result=failed
            fi

            # Auto-detect and safely backup SQLite databases from snapshot
            if command -v sqlite3 &>/dev/null; then
                # Process substitution, not a pipe: the loop's counters must
                # outlive it.
                while read -r dbfile; do
                    relpath="${dbfile#${PVC_MOUNT}/}"
                    sqlite_export_wanted "${ns_pvc}" "${relpath}" || continue
                    # Verify it's actually SQLite (magic number check)
                    if head -c 15 "$dbfile" 2>/dev/null | grep -q 'SQLite format 3'; then
                        dest_file="${BACKUP_ROOT}/sqlite-backup/${WEEK}/${ns_pvc}/${relpath}"
                        db_key="${ns_pvc}/${relpath}"
                        db_sig=$(sqlite_signature "${dbfile}")
                        if [ -f "${dest_file}" ] && [ "${SQLITE_EXPORTED["${db_key}"]:-}" = "${db_sig}" ]; then
                            SQLITE_UNCHANGED=$((SQLITE_UNCHANGED + 1))
                            continue
                        fi
                        mkdir -p "$(dirname "${dest_file}")"
                        # sqlite_copy caps each step at 5 minutes, the same
                        # hang guard as the rsync above, and publishes only a
                        # copy that passed quick_check. A database it cannot
                        # copy keeps its last checked copy and fails the run;
                        # the raw files are in pvc-data either way.
                        if sqlite_copy "${dbfile}" "${dest_file}"; then
                            pvc_sqlite_bytes=$((pvc_sqlite_bytes + $(stat -c %s "${dest_file}")))
                            SQLITE_OK=$((SQLITE_OK + 1))
                            if [ "${SQLITE_METHOD}" = vacuum ]; then
                                log "    SQLite: ${ns_pvc}/${relpath}"
                            else
                                SQLITE_RAW=$((SQLITE_RAW + 1))
                                log "    SQLite (raw copy with its WAL replayed, checked; ${SQLITE_ERROR}): ${ns_pvc}/${relpath}"
                            fi
                            echo "${dest_file#"${BACKUP_ROOT}"/}" >> "${CHANGED_LIST}"
                            printf '%s\t%s\n' "${db_key}" "${db_sig}" >> "${SQLITE_STATE}"
                            SQLITE_EXPORTED["${db_key}"]=${db_sig}
                        else
                            SQLITE_FAIL=$((SQLITE_FAIL + 1))
                            if [ -f "${dest_file}" ]; then
                                kept="kept the checked copy of $(date -r "${dest_file}" '+%Y-%m-%d %H:%M')"
                            else
                                kept="no copy this week; earlier weeks keep theirs"
                            fi
                            warn "SQLite copy failed for ${ns_pvc}/${relpath}: ${SQLITE_ERROR}; ${kept}"
                        fi
                    fi
                done < <(find "${PVC_MOUNT}" -maxdepth 3 \
                    \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) \
                    -size +0 -type f 2>/dev/null)
            fi

            umount "${PVC_MOUNT}" 2>/dev/null || umount -l "${PVC_MOUNT}" 2>/dev/null || true
        else
            warn "Failed to mount snapshot ${snap}"
            PVC_FAIL=$((PVC_FAIL + 1))
            pvc_result=mount-failed
        fi

        # Close LUKS device if we opened one
        if [ -n "${LUKS_NAME}" ]; then
            cryptsetup close "${LUKS_NAME}" 2>/dev/null || true
        fi
        pvc_done "${pvc_result}"
    done

    # A volume's cached key is touched at each open; a key unused for 35
    # days belongs to a deleted volume, whose copies have aged out of sda.
    find "${LUKS_VOLUME_KEYS}" -maxdepth 1 -type f -mtime +35 -delete 2>/dev/null || true
    log "  PVC copy: ${PVC_COUNT} OK, ${PVC_PARTIAL} partial, ${PVC_FAIL} failed, ${PVC_MISSING} missing; rsync wrote ${RSYNC_BYTES} bytes${RSYNC_NO_STATS:+ (+ ${RSYNC_NO_STATS} volume(s) without stats)}; SQLite: ${SQLITE_OK} copied (${SQLITE_RAW} raw+wal), ${SQLITE_UNCHANGED} unchanged since this week's export, ${SQLITE_FAIL} failed, ${SQLITE_BYTES} bytes; $(( $(date +%s) - RUN_START )) s"
    if [ $((PVC_FAIL + PVC_PARTIAL + PVC_MISSING + SQLITE_FAIL)) -gt 0 ]; then
        STATUS=1
    fi

    # Add what this run wrote to the manifest (locked append). Until
    # 2026-12-05 this added EVERY file of the week's folder (570k-870k lines a
    # night), which tripped the 500k cap below every night, so offsite-sync
    # Step 1 never used the list and walked all of /mnt/backup instead.
    # sqlite-backup/ was in no list at all and reached the Synology only on
    # those full walks; its fresh copies are listed now too.
    CHANGED_COUNT=$(wc -l < "${CHANGED_LIST}")
    manifest_append < "${CHANGED_LIST}"
    log "  ${CHANGED_COUNT} written files added to the offsite manifest"
    rm -f "${CHANGED_LIST}" "${RSYNC_OUT}"

    # Prune old weekly versions (keep 4)
    ls -1d "${BACKUP_ROOT}/pvc-data"/????-?? 2>/dev/null | head -n -4 | xargs rm -rf 2>/dev/null || true
    ls -1d "${BACKUP_ROOT}/sqlite-backup"/????-?? 2>/dev/null | head -n -4 | xargs rm -rf 2>/dev/null || true
fi

# ============================================================
# STEP 3: OPNsense backup (config.xml) — ADR-0038
# ============================================================
# The edge firewall (pfSense until the 2026-11-10 cutover; its step is gone).
# Root on this host logs in with the dedicated Ed25519 key
# /root/.ssh/id_opnsense_backup (authorized by playbooks/opnsense.yml --tags
# users). Metrics go to the opnsense-backup job in both paths, so
# OpnsenseBackupStale fires when the copy stops working.
log "--- Step 3: OPNsense backup ---"
OPNSENSE_HOST="${OPNSENSE_HOST:-10.0.20.1}"
OPNSENSE_SSH_KEY="${OPNSENSE_SSH_KEY:-/root/.ssh/id_opnsense_backup}"
OPNSENSE_DEST="${BACKUP_ROOT}/opnsense"
DATE=$(date +%Y%m%d)
OPNSENSE_STATUS=0
mkdir -p "${OPNSENSE_DEST}"
if scp -i "${OPNSENSE_SSH_KEY}" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 \
    "root@${OPNSENSE_HOST}:/conf/config.xml" \
    "${OPNSENSE_DEST}/config-${DATE}.xml" 2>/dev/null; then
    log "  OK: opnsense config.xml"
    echo "opnsense/config-${DATE}.xml" | manifest_append
    ls -t "${OPNSENSE_DEST}"/config-*.xml 2>/dev/null | tail -n +15 | xargs rm -f 2>/dev/null || true
else
    warn "Failed to copy OPNsense config.xml from ${OPNSENSE_HOST}"
    OPNSENSE_STATUS=1
fi
{
    echo "backup_last_run_timestamp $(date +%s)"
    echo "backup_last_status ${OPNSENSE_STATUS}"
    [ "${OPNSENSE_STATUS}" -eq 0 ] && echo "backup_last_success_timestamp $(date +%s)"
} | curl -s --connect-timeout 5 --max-time 10 --data-binary @- \
    "${PUSHGATEWAY}/metrics/job/opnsense-backup" 2>/dev/null || true

# ============================================================
# STEP 4: PVE host config backup
# ============================================================
log "--- Step 4: PVE host config ---"
mkdir -p "${BACKUP_ROOT}/pve-config/scripts"
timeout 300 rsync -a --delete /etc/pve/ "${BACKUP_ROOT}/pve-config/etc-pve/" 2>&1 || { warn "Failed to sync /etc/pve"; STATUS=1; }
for script in /usr/local/bin/lvm-pvc-snapshot /usr/local/bin/daily-backup /usr/local/bin/offsite-sync-backup; do
    [ -f "${script}" ] && cp "${script}" "${BACKUP_ROOT}/pve-config/scripts/" 2>/dev/null || true
done
find "${BACKUP_ROOT}/pve-config" -type f 2>/dev/null | sed "s|^${BACKUP_ROOT}/||" | manifest_append
log "  OK: PVE config"

check_manifest_size

# ============================================================
# STEP 5: Prune LVM snapshots older than 7 days
# ============================================================
log "--- Step 5: Snapshot pruning (7-day retention) ---"
"${LVM_SNAP_BIN:-/usr/local/bin/lvm-pvc-snapshot}" prune 2>&1 || { warn "Snapshot prune failed"; STATUS=1; }

# ============================================================
# Done
# ============================================================
MANIFEST_LINES=$(wc -l < "${MANIFEST}" 2>/dev/null || echo 0)
log "=== daily-backup complete (status=${STATUS}, ${TOTAL_BYTES} bytes, ${MANIFEST_LINES} files in manifest) ==="
push_metrics "${STATUS}" "${TOTAL_BYTES}"
exit "${STATUS}"
