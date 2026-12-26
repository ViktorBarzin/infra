#!/usr/bin/env bash
# daily-backup — 3-2-1 backup: PVC file copy + SQLite + OPNsense + PVE config to sda
# Deploy to PVE host at /usr/local/bin/daily-backup
# Schedule: Daily 05:00 via systemd timer
set -euo pipefail

# --- Configuration ---
BACKUP_ROOT="/mnt/backup"
PVC_MOUNT="/tmp/pvc-mount"
PUSHGATEWAY="${DAILY_BACKUP_PUSHGATEWAY:-http://10.0.20.100:30091}"
PUSHGATEWAY_JOB="daily-backup"
LOCKFILE="/run/daily-backup.lock"
MANIFEST="${BACKUP_ROOT}/.changed-files"
MAPPING_CACHE="${BACKUP_ROOT}/.lv-pvc-mapping.json"
KUBECONFIG="${KUBECONFIG:-/root/.kube/config}"
export KUBECONFIG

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
# read-only snapshot, to <dest>, with the rows still in its -wal.
#
# VACUUM INTO, not `.backup`: on a read-only snapshot of a WAL database the
# app had open, `.backup` copies 100 pages per step, sees the -shm as changed
# at each step and starts again from page 1, forever. Until 2026-12-26 that
# hit the 300 s timeout every night for calibre app.db, navidrome and
# immich-memories (20 of daily-backup's 30 minutes), and the cp fallback then
# copied the .db without its -wal. VACUUM INTO reads in one transaction.
# It refuses an existing <dest>, so last night's copy and any -wal or
# -journal left beside it go first.
sqlite_copy() {
    local src=$1 dest=$2
    rm -f "${dest}" "${dest}-wal" "${dest}-shm" "${dest}-journal"
    timeout "${SQLITE_TIMEOUT:-300}" sqlite3 "file://${src}?mode=ro" \
        "VACUUM INTO '${dest//\'/\'\'}'" 2>/dev/null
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
push_metrics() {
    local status="${1:-0}" bytes="${2:-0}"
    cat <<EOF | curl -s --connect-timeout 5 --max-time 10 --data-binary @- "${PUSHGATEWAY}/metrics/job/${PUSHGATEWAY_JOB}" 2>/dev/null || true
daily_backup_last_run_timestamp $(date +%s)
daily_backup_last_status ${status}
daily_backup_bytes_synced ${bytes}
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
# change list below, so that night offsite-sync must walk everything with -H
# to rebuild them on the Synology; see the end of this step.
NEW_WEEK=""
[ -d "${BACKUP_ROOT}/pvc-data/${WEEK}" ] || NEW_WEEK=1
# Files this run actually wrote, relative to BACKUP_ROOT, for the sync
# manifest. Filled per PVC from rsync's own report.
CHANGED_LIST=$(mktemp)
RSYNC_OUT=$(mktemp)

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
    PVC_COUNT=0
    PVC_FAIL=0

    # Iterate origin LVs (not snapshots) across every VG that holds Proxmox-CSI
    # PVCs, and find the latest snapshot for each. Since 2026-11-03 there can be
    # more than one such VG (pve on sdc, sas on the 600GB SAS pair); a VG that
    # does not exist is skipped, so the list can name a pool before it is built.
    # The VG must also be in lvm-pvc-snapshot's LVM_SNAP_VGS, or its PVCs have
    # no snapshot to copy from.
    PVC_VGS="${PVC_VGS:-pve sas}"
    PVC_ORIGINS=$(for vg in ${PVC_VGS}; do
        vgs "${vg}" >/dev/null 2>&1 || continue
        # `|| true`: a VG with no PVCs yet makes grep exit 1, and under
        # pipefail + errexit that status would abort the whole backup here.
        lvs --noheadings -o lv_name "${vg}" 2>/dev/null | grep 'vm-9999-pvc-' | grep -v '_snap_' | tr -d ' ' | sed "s|^|${vg}/|" || true
    done)
    for origin in ${PVC_ORIGINS}; do
        vg="${origin%%/*}"
        origin_lv="${origin#*/}"
        # Find latest snapshot for this origin
        snap=$(lvs --noheadings -o lv_name "${vg}" 2>/dev/null | tr -d ' ' | grep "^${origin_lv}_snap_" | sort | tail -1 || true)
        [ -z "${snap}" ] && continue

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
                # claude-sessions/clickhouse-backup: ClickHouse native BACKUP,
                # weekly full plus daily incrementals, to
                # /srv/nfs/claude-sessions-backup/. It leaves out the raw
                # netsec tables on purpose (Viktor, 2026-11-11; files/backup.sh
                # in stacks/claude-sessions), so they now have no copy here
                # either.
                log "  skip ${ns_pvc} (covered by claude-sessions/clickhouse-backup)"
                continue ;;
            mailserver/mailserver-data-encrypted)
                # mailserver/mailserver-backup: rsync --link-dest of the mail
                # and its state to /srv/nfs/mailserver-backup/<week>/. Only
                # the container logs are left out of that copy.
                log "  skip ${ns_pvc} (covered by mailserver/mailserver-backup)"
                continue ;;
        esac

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
            LUKS_KEY="/root/.luks-backup-key"
            LUKS_NAME="pvc-snap-$(echo "${snap}" | md5sum | cut -c1-12)"
            if [ -f "${LUKS_KEY}" ] && cryptsetup open --type luks --key-file "${LUKS_KEY}" --readonly "/dev/${vg}/${snap}" "${LUKS_NAME}" 2>&1; then
                MOUNT_DEV="/dev/mapper/${LUKS_NAME}"
                MOUNT_OPTS="ro,noload"  # noload skips ext4 journal replay on read-only LUKS
                log "  LUKS: decrypted ${snap} → ${LUKS_NAME}"
            else
                warn "Failed to decrypt LUKS snapshot ${snap}"
                PVC_FAIL=$((PVC_FAIL + 1))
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
            for rsync_attempt in 1 2; do
                rsync_rc=0
                timeout 1800 rsync -aH --delete \
                    ${PREV:+--link-dest="${PREV}/${ns_pvc}/"} \
                    --out-format='%i %n' \
                    "${PVC_MOUNT}/" "${dst}/" > "${RSYNC_OUT}" || rsync_rc=$?
                # Listed even after a timeout or partial run: what was written is on sda.
                sed -n -E 's/^(>f|hf|cL).{9} //p' "${RSYNC_OUT}" | \
                    sed "s|^|pvc-data/${WEEK}/${ns_pvc}/|" >> "${CHANGED_LIST}"
                if [ "$rsync_rc" -ne 124 ] || [ "$rsync_attempt" -eq 2 ]; then
                    break
                fi
                log "  rsync timed out for ${ns_pvc} after 30 min — retrying once"
            done
            if [ "$rsync_rc" -eq 0 ]; then
                PVC_COUNT=$((PVC_COUNT + 1))
            elif [ "$rsync_rc" -eq 23 ] && [ -n "${LUKS_NAME}" ]; then
                # rsync 23 = partial transfer; expected for LUKS noload mounts
                # (in-flight writes have corrupt metadata from skipped journal replay)
                PVC_COUNT=$((PVC_COUNT + 1))
                log "  partial rsync (LUKS noload) for ${ns_pvc} — OK"
            elif [ "$rsync_rc" -eq 124 ]; then
                # `timeout` exit 124 = wall-clock killed the rsync. Track
                # separately so the next run still produces a metric and
                # doesn't pretend nothing happened.
                warn "rsync timed out twice for ${ns_pvc} (30 min each) — moving on"
                PVC_FAIL=$((PVC_FAIL + 1))
            else
                warn "rsync failed for ${ns_pvc} (rc=$rsync_rc)"
                PVC_FAIL=$((PVC_FAIL + 1))
            fi

            # Auto-detect and safely backup SQLite databases from snapshot
            if command -v sqlite3 &>/dev/null; then
                find "${PVC_MOUNT}" -maxdepth 3 \
                    \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) \
                    -size +0 -type f 2>/dev/null | while read -r dbfile; do
                    # Verify it's actually SQLite (magic number check)
                    if head -c 15 "$dbfile" 2>/dev/null | grep -q 'SQLite format 3'; then
                        relpath="${dbfile#${PVC_MOUNT}/}"
                        dest_file="${BACKUP_ROOT}/sqlite-backup/${WEEK}/${ns_pvc}/${relpath}"
                        mkdir -p "$(dirname "${dest_file}")"
                        # sqlite_copy caps each database at 5 minutes, the
                        # same hang guard as the rsync above; a corrupt one
                        # falls back to a raw copy.
                        if sqlite_copy "${dbfile}" "${dest_file}"; then
                            log "    SQLite: ${ns_pvc}/${relpath}"
                            echo "${dest_file#"${BACKUP_ROOT}"/}" >> "${CHANGED_LIST}"
                        elif cp "${dbfile}" "${dest_file}" 2>/dev/null; then
                            log "    SQLite (raw copy, VACUUM INTO failed): ${ns_pvc}/${relpath}"
                            echo "${dest_file#"${BACKUP_ROOT}"/}" >> "${CHANGED_LIST}"
                        fi
                    fi
                done
            fi

            umount "${PVC_MOUNT}" 2>/dev/null || umount -l "${PVC_MOUNT}" 2>/dev/null || true
        else
            warn "Failed to mount snapshot ${snap}"
            PVC_FAIL=$((PVC_FAIL + 1))
        fi

        # Close LUKS device if we opened one
        if [ -n "${LUKS_NAME}" ]; then
            cryptsetup close "${LUKS_NAME}" 2>/dev/null || true
        fi
    done

    log "  PVC copy: ${PVC_COUNT} OK, ${PVC_FAIL} failed"
    [ "${PVC_FAIL}" -gt 0 ] && STATUS=1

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

    # Weekly full Synology walk: see NEW_WEEK above. It also carries this
    # week's deletions and the prune below to the Synology.
    if [ -n "${NEW_WEEK}" ] && [ -d "${BACKUP_ROOT}/pvc-data/${WEEK}" ]; then
        log "  new week ${WEEK}: flagging next offsite-sync as full"
        touch "${BACKUP_ROOT}/.force-full-sync"
    fi

    # Prune old weekly versions (keep 4)
    ls -1d "${BACKUP_ROOT}/pvc-data"/????-?? 2>/dev/null | head -n -4 | xargs rm -rf 2>/dev/null || true
    ls -1d "${BACKUP_ROOT}/sqlite-backup"/????-?? 2>/dev/null | head -n -4 | xargs rm -rf 2>/dev/null || true

    PVC_BYTES=$(du -sb "${BACKUP_ROOT}/pvc-data/${WEEK}" 2>/dev/null | cut -f1 || true)
    TOTAL_BYTES=$((TOTAL_BYTES + ${PVC_BYTES:-0}))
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
/usr/local/bin/lvm-pvc-snapshot prune 2>&1 || { warn "Snapshot prune failed"; STATUS=1; }

# ============================================================
# Done
# ============================================================
MANIFEST_LINES=$(wc -l < "${MANIFEST}" 2>/dev/null || echo 0)
log "=== daily-backup complete (status=${STATUS}, ${TOTAL_BYTES} bytes, ${MANIFEST_LINES} files in manifest) ==="
push_metrics "${STATUS}" "${TOTAL_BYTES}"
exit "${STATUS}"
