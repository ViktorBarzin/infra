#!/usr/bin/env bash
# lvm-pvc-snapshot — LVM thin snapshot management for Proxmox CSI PVCs
# Deploy to PVE host at /usr/local/bin/lvm-pvc-snapshot
set -euo pipefail

# --- Configuration ---
# Every VG whose thin pool "data" holds Proxmox-CSI PVCs. pve is sdc; sas is
# the 600GB SAS RAID1 added 2026-11-03. A VG that does not exist (or has no
# "data" pool) is skipped, so the list can name a pool before it is built.
# daily-backup copies what the run's inventory (INVENTORY below) lists, so
# every VG here reaches sda. Functions below act on ${VG}; the commands loop
# over active_vgs and set it.
VGS="${LVM_SNAP_VGS:-pve sas}"
VG="pve"
THINPOOL="data"
SNAP_SUFFIX_FORMAT="%Y%m%d_%H%M"
RETENTION_DAYS=3  # 7->3 (2026-06-29, code-oflt): fewer thin snapshots = less tmeta CoW write-IOPS on sdc + ~1TB freed; daily-backup keeps 4wk file-level history
MIN_FREE_PCT=10
PUSHGATEWAY="${LVM_SNAP_PUSHGATEWAY:-http://10.0.20.100:30091}"
PUSHGATEWAY_JOB="lvm-pvc-snapshot"
LOCKFILE="${LVM_SNAP_LOCKFILE:-/run/lvm-pvc-snapshot.lock}"
KUBECONFIG="${KUBECONFIG:-/root/.kube/config}"
export KUBECONFIG
# The snapshot run's inventory, the only list daily-backup copies from. One
# run writes it whole and renames it into place, so a reader sees one run's
# list or none. Tab-separated lines:
#   run <YYYYmmdd_HHMM> <epoch>          the run, once, second line
#   snap <vg> <origin-lv> <snapshot-lv>  a snapshot this run made
#   failed <vg> <origin-lv> -            lvcreate failed
#   nospace <vg> <origin-lv> -           its pool was below MIN_FREE_PCT
#   end <entries>                        last line, the count of the above
# Every PVC LV this run was meant to snapshot has one entry; excluded LVs
# have none. A run that dies leaves no inventory, since the old one is
# removed when the run starts.
INVENTORY="${LVM_SNAP_INVENTORY:-/var/lib/lvm-pvc-snapshot/inventory}"

# Namespaces to exclude from snapshots (high-churn, have app-level dumps)
# These PVCs cause significant CoW write amplification (~36% overhead)
EXCLUDE_NAMESPACES="${LVM_SNAP_EXCLUDE_NS:-dbaas,monitoring}"
# Single PVCs to exclude, as a regex on "<namespace>/<pvc>": rebuildable
# volumes that only churn the thin pool. woodpecker/buildkitd-cache is the
# fallback runner's BuildKit layer cache, and woodpecker/wp-* are pipeline
# workspaces, which live for one pipeline (both on VG sas since 2026-12-26).
# Since 2026-12-27 also Renovate's three caches and immich-memories' cache:
# they rebuild themselves, and copy-on-write after each snapshot made them
# part of the 6 GB/day of sas pool overhead
# (docs/research/2026-12-26-write-sources.md).
EXCLUDE_PVC_RE="${LVM_SNAP_EXCLUDE_PVC_RE:-^(woodpecker/(buildkitd-cache|wp-[a-z0-9-]+)|renovate/renovate(-[a-z-]+)?-cache|immich-memories/immich-memories-cache-encrypted)$}"
# Volumes another backup covers (scripts/pvc-backup-policy.sh, shared with
# daily-backup so the two cannot drift apart): those listed with snapshot
# "no" get no snapshot. Without the file every volume is snapshotted.
PVC_BACKUP_POLICY="${PVC_BACKUP_POLICY:-/usr/local/bin/pvc-backup-policy}"

# Jobs to run just before the snapshots, each "<namespace>/<cronjob>"; the
# CronJob is suspended and only this starts it. redis/redis-aof-compact
# (stacks/redis) rewrites Redis's append-only log: by midnight the log holds
# a day of writes (466 MB against a 32 MB base on 2026-12-30), and
# daily-backup copied all of it every night. Redis must keep its log: with
# appendonly on and no log, it starts empty and ignores dump.rdb.
# A job that fails or takes longer than PRE_JOB_TIMEOUT seconds costs only a
# bigger copy, so the snapshots go ahead and the run logs a warning.
PRE_SNAPSHOT_JOBS="${LVM_SNAP_PRE_JOBS-redis/redis-aof-compact}"
PRE_JOB_TIMEOUT="${LVM_SNAP_PRE_JOB_TIMEOUT:-120}"

# --- Logging ---
log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
warn() { log "WARN: $*" >&2; }
die()  { log "FATAL: $*" >&2; exit 1; }

POLICY_MISSING=""
if [[ -r "${PVC_BACKUP_POLICY}" ]]; then
    # shellcheck source=pvc-backup-policy.sh
    . "${PVC_BACKUP_POLICY}"
else
    POLICY_MISSING=1
fi

# --- Helpers ---

# Proxmox storage id (the third segment of a Proxmox-CSI volumeHandle) per VG.
storage_for_vg() {
    case "$1" in
        pve) echo "local-lvm" ;;
        sas) echo "sas-lvm" ;;
        *)   return 1 ;;
    esac
}

active_vgs() {
    local vg
    for vg in ${VGS}; do
        lvs "${vg}/${THINPOOL}" >/dev/null 2>&1 && echo "${vg}"
    done
    return 0
}

get_thinpool_free_pct() {
    local data_pct
    data_pct=$(lvs --noheadings --nosuffix -o data_percent "${VG}/${THINPOOL}" 2>/dev/null | tr -d ' ')
    echo "scale=2; 100 - ${data_pct}" | bc
}

# pv_map: one line per Proxmox-CSI PV, "<lv>\t<ns>/<pvc>\t<why>", from one
# kubectl call. <why> is empty for a volume that gets snapshotted, else
# "namespace", "cache" or "policy". An LV with no PV has no line, so it is
# snapshotted: the run leaves out only volumes it can name.
pv_map() {
    command -v kubectl &>/dev/null || return 0
    local skip=""
    if [[ -n "${POLICY_MISSING}" ]]; then
        warn "pvc-backup-policy not found at ${PVC_BACKUP_POLICY}: the volumes it lists are snapshotted too"
    else
        skip=$(pvc_snapshot_skip_list)
    fi
    kubectl get pv -o json 2>/dev/null | jq -r --arg ns "${EXCLUDE_NAMESPACES}" --arg re "${EXCLUDE_PVC_RE}" --arg skip "${skip}" '
        ($ns | split(",")) as $excl |
        ($skip | split("\n") | map(select(. != ""))) as $skipped |
        .items[] |
        select(.spec.csi.driver == "csi.proxmox.sinextra.dev") |
        ((.spec.claimRef.namespace // "") + "/" + (.spec.claimRef.name // "")) as $key |
        (if (.spec.claimRef.namespace as $n | $excl | index($n)) then "namespace"
         elif ($re != "" and ($key | test($re))) then "cache"
         elif any($skipped[]; . == $key) then "policy"
         else "" end) as $why |
        [(.spec.csi.volumeHandle | split("/") | last), $key, $why] | @tsv
    ' 2>/dev/null || true
}

# build_exclude_lv_list <pv_map output>: the LVs the run leaves out.
build_exclude_lv_list() {
    awk -F'\t' '$3 != "" { print $1 }' <<<"${1:-}"
}

discover_pvc_lvs() {
    # List thin LVs matching PVC pattern, excluding snapshots, pre-restore backups,
    # and LVs belonging to excluded namespaces (high-churn databases/metrics).
    # $1 is build_exclude_lv_list's output, read once per run.
    local all_lvs exclude_lvs="${1:-}"
    all_lvs=$(lvs --noheadings -o lv_name,pool_lv "${VG}" 2>/dev/null \
        | awk -v pool="${THINPOOL}" '$2 == pool { print $1 }' \
        | grep -E '^vm-[0-9]+-pvc-' \
        | grep -v '_snap_' \
        | grep -v '_pre_restore_')

    if [[ -n "${exclude_lvs}" ]]; then
        # Filter out excluded LVs
        local exclude_pattern
        exclude_pattern=$(echo "${exclude_lvs}" | paste -sd'|' -)
        echo "${all_lvs}" | grep -vE "(${exclude_pattern})" || true
    else
        echo "${all_lvs}"
    fi
}

list_snapshots() {
    lvs --noheadings -o lv_name,pool_lv "${VG}" 2>/dev/null \
        | awk -v pool="${THINPOOL}" '$2 == pool { print $1 }' \
        | grep '_snap_' || true
}

parse_snap_timestamp() {
    # Extract YYYYMMDD_HHMM from snapshot name, convert to epoch
    local snap_name="$1"
    local ts_str
    ts_str=$(echo "${snap_name}" | grep -oE '[0-9]{8}_[0-9]{4}$')
    if [[ -z "${ts_str}" ]]; then
        echo "0"
        return
    fi
    local ymd="${ts_str:0:8}"
    local hm="${ts_str:9:4}"
    date -d "${ymd:0:4}-${ymd:4:2}-${ymd:6:2} ${hm:0:2}:${hm:2:2}" +%s 2>/dev/null || echo "0"
}

get_original_lv_from_snap() {
    # vm-200-pvc-abc_snap_20260403_1200 -> vm-200-pvc-abc
    echo "$1" | sed 's/_snap_[0-9]\{8\}_[0-9]\{4\}$//'
}

push_metrics() {
    local status="$1" created="$2" failed="$3" pruned="$4"
    local free_lines="" vg
    for vg in $(active_vgs); do
        free_lines+="lvm_snapshot_thinpool_free_pct{vg=\"${vg}\"} $(VG="${vg}" get_thinpool_free_pct)"$'\n'
    done
    free_lines="${free_lines%$'\n'}"

    cat <<METRICS | curl -sf --connect-timeout 5 --max-time 10 --data-binary @- \
        "${PUSHGATEWAY}/metrics/job/${PUSHGATEWAY_JOB}" 2>/dev/null || warn "Failed to push metrics to Pushgateway"
# HELP lvm_snapshot_last_run_timestamp Unix timestamp of last snapshot run
# TYPE lvm_snapshot_last_run_timestamp gauge
lvm_snapshot_last_run_timestamp $(date +%s)
# HELP lvm_snapshot_last_status Exit status (0=success, 1=partial failure, 2=aborted)
# TYPE lvm_snapshot_last_status gauge
lvm_snapshot_last_status ${status}
# HELP lvm_snapshot_created_total Number of snapshots created in last run
# TYPE lvm_snapshot_created_total gauge
lvm_snapshot_created_total ${created}
# HELP lvm_snapshot_failed_total Number of snapshot failures in last run
# TYPE lvm_snapshot_failed_total gauge
lvm_snapshot_failed_total ${failed}
# HELP lvm_snapshot_pruned_total Number of snapshots pruned in last run
# TYPE lvm_snapshot_pruned_total gauge
lvm_snapshot_pruned_total ${pruned}
# HELP lvm_snapshot_thinpool_free_pct Thin pool free percentage
# TYPE lvm_snapshot_thinpool_free_pct gauge
${free_lines}
METRICS
}

# run_pre_snapshot_jobs: start each PRE_SNAPSHOT_JOBS CronJob as a Job and
# wait until it succeeds, fails or runs out of time.
run_pre_snapshot_jobs() {
    local item ns cronjob job state waited
    for item in ${PRE_SNAPSHOT_JOBS}; do
        ns=${item%%/*} cronjob=${item#*/}
        job="${cronjob}-$(date +%s)"
        if ! kubectl --request-timeout=30s -n "${ns}" create job --from="cronjob/${cronjob}" "${job}" >/dev/null 2>&1; then
            warn "Could not start ${ns}/${cronjob}; snapshotting without it"
            continue
        fi
        state="" waited=0
        while (( waited < PRE_JOB_TIMEOUT )); do
            state=$(kubectl --request-timeout=30s -n "${ns}" get "job/${job}" \
                -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null) || state=""
            # Done once either count is set: "1/" succeeded, "/1" failed.
            case "${state}" in [1-9]*/* | */[1-9]*) break ;; esac
            sleep 2
            waited=$((waited + 2))
        done
        if [[ "${state}" == [1-9]*/* ]]; then
            log "Pre-snapshot job ${ns}/${job} succeeded"
        else
            warn "Pre-snapshot job ${ns}/${job} did not succeed (succeeded/failed: '${state}', ${waited}s); snapshotting without it"
        fi
    done
}

# --- Subcommands ---

cmd_snapshot() {
    log "Starting PVC LVM thin snapshot run"

    local count=0 failed=0 total=0 skipped_vgs=0 entries=0
    local snap_ts vg inv exclude_lvs
    snap_ts=$(date +"${SNAP_SUFFIX_FORMAT}")

    # The last run's list goes now, with any temporary one a killed run left.
    rm -f "${INVENTORY}" "${INVENTORY}".??????
    mkdir -p "$(dirname "${INVENTORY}")"
    inv=$(mktemp "${INVENTORY}.XXXXXX")
    INVENTORY_TMP=${inv}
    trap 'rm -f "${INVENTORY_TMP}"' EXIT
    printf '# lvm-pvc-snapshot inventory v1\nrun\t%s\t%s\n' "${snap_ts}" "$(date +%s)" >"${inv}"
    exclude_lvs=$(build_exclude_lv_list "$(pv_map)")

    # Prune first, so the space check below counts what the prune frees.
    # On 2026-12-28 the check ran first: the sas pool had 9.93% free, its 6
    # volumes got no snapshot, and the prune after them freed about 9 points.
    log "Pruning expired snapshots..."
    local pruned
    pruned=$(cmd_prune_count)

    # Last before the snapshots, so they catch what the jobs left.
    run_pre_snapshot_jobs

    for vg in $(active_vgs); do
        VG="${vg}"

        # Discover PVC LVs
        local lvs_list vg_total lv
        lvs_list=$(discover_pvc_lvs "${exclude_lvs}")

        # Check thin pool free space. A full pool skips only its own VG, and
        # its volumes go in the inventory as nospace.
        local free_pct
        free_pct=$(get_thinpool_free_pct)
        log "[${VG}] Thin pool free space: ${free_pct}%"
        if (( $(echo "${free_pct} < ${MIN_FREE_PCT}" | bc -l) )); then
            warn "[${VG}] Thin pool has only ${free_pct}% free (minimum: ${MIN_FREE_PCT}%). Skipping this VG."
            skipped_vgs=$((skipped_vgs + 1))
            for lv in ${lvs_list}; do
                printf 'nospace\t%s\t%s\t-\n' "${VG}" "${lv}" >>"${inv}"
                entries=$((entries + 1))
            done
            continue
        fi

        if [[ -z "${lvs_list}" ]]; then
            log "[${VG}] No PVC LVs to snapshot"
            continue
        fi
        vg_total=$(echo "${lvs_list}" | wc -l | tr -d ' ')
        total=$((total + vg_total))
        log "[${VG}] Found ${vg_total} PVC LVs to snapshot"

        # A snapshot must not activate at boot: with autoactivation on, every
        # boot activated all of them, 213 on 2026-12-26 (spec 008,
        # snapshot.no-autoactivate). lvcreate refuses --setautoactivation for
        # a snapshot ("unsupported with snapshots", LVM 2.03.31), so lvchange
        # sets it right after. The new snapshot stays active until the next
        # boot, so daily-backup reads it later in the same night.
        while IFS= read -r lv; do
            local snap_name="${lv}_snap_${snap_ts}"
            entries=$((entries + 1))
            if ! lvcreate -s -kn -n "${snap_name}" "${VG}/${lv}" >/dev/null 2>&1; then
                warn "  Failed to create snapshot for ${VG}/${lv}"
                printf 'failed\t%s\t%s\t-\n' "${VG}" "${lv}" >>"${inv}"
                failed=$((failed + 1))
                continue
            fi
            # Made, so daily-backup copies it, whatever lvchange does next.
            printf 'snap\t%s\t%s\t%s\n' "${VG}" "${lv}" "${snap_name}" >>"${inv}"
            if lvchange --setautoactivation n "${VG}/${snap_name}" >/dev/null 2>&1; then
                log "  Created: ${VG}/${snap_name}"
                count=$((count + 1))
            else
                # The snapshot is good, so it stays, but the run reports a
                # failure: it would activate at the next boot. The playbook
                # turns it off (pve-host.yml, tag host-boot).
                warn "  Created ${VG}/${snap_name}, but could not turn its autoactivation off"
                failed=$((failed + 1))
            fi
        done <<< "${lvs_list}"
    done

    printf 'end\t%s\n' "${entries}" >>"${inv}"
    mv -f "${inv}" "${INVENTORY}"
    log "Inventory: ${entries} volume(s) in ${INVENTORY}"

    if (( total == 0 && skipped_vgs == 0 )); then
        warn "No PVC LVs found matching pattern in any of: ${VGS}"
        push_metrics 2 0 0 "${pruned}"
        exit 1
    fi

    log "Snapshot run complete: ${count} created, ${failed} failed out of ${total}, ${skipped_vgs} VG(s) skipped for space, ${pruned} pruned"

    # Determine status
    local status=0
    if (( count == 0 )); then
        status=2  # nothing created (all failed, or every VG out of space)
    elif (( failed > 0 || skipped_vgs > 0 )); then
        status=1  # partial
    fi

    push_metrics "${status}" "${count}" "${failed}" "${pruned}"
    log "Done"
    # Same exit contract as before multi-VG: fail the unit whenever a pool was
    # too full to snapshot, so its PVCs going unprotected is never a green run.
    # Individual lvcreate failures stay visible through the status metric.
    if (( skipped_vgs > 0 )); then
        exit 1
    fi
}

# selection: every PVC LV and whether a snapshot run would snapshot it, and
# why not. Reads only; for checking a change to the exclusions or the policy.
cmd_selection() {
    local map vg lv line key why decision
    map=$(pv_map)
    for vg in $(active_vgs); do
        VG="${vg}"
        for lv in $(discover_pvc_lvs ""); do
            line=$(awk -F'\t' -v lv="${lv}" '$1 == lv { print; exit }' <<<"${map}")
            key=$(cut -f2 <<<"${line}")
            why=$(cut -f3 <<<"${line}")
            case "${why}" in
                "")        decision="snapshot" ;;
                namespace) decision="skip: namespace ${key%%/*} is excluded (LVM_SNAP_EXCLUDE_NS)" ;;
                cache)     decision="skip: rebuildable (LVM_SNAP_EXCLUDE_PVC_RE)" ;;
                policy)    decision="skip: $(pvc_copy_skip_reason "${key}") (pvc-backup-policy)" ;;
            esac
            printf '%-55s %-55s %s\n' "${VG}/${lv}" "${key:--}" "${decision}"
        done
    done
}

cmd_list() {
    printf "%-45s %-50s %8s %8s\n" "ORIGINAL LV" "SNAPSHOT" "AGE" "DATA%"
    printf "%-45s %-50s %8s %8s\n" "-----------" "--------" "---" "-----"

    local now
    now=$(date +%s)

    local snap_lines vg
    snap_lines=$(for vg in $(active_vgs); do
        lvs --noheadings --nosuffix -o lv_name,lv_size,data_percent "${vg}" 2>/dev/null \
            | grep -E '_snap_|_pre_restore_' | sed "s|^ *|${vg}/|" || true
    done)

    if [[ -z "${snap_lines}" ]]; then
        echo "(no snapshots found)"
        return
    fi

    echo "${snap_lines}" | while read -r name size data_pct; do
            local original age_str ts epoch
            if [[ "${name}" == *"_pre_restore_"* ]]; then
                original=$(echo "${name}" | sed 's/_pre_restore_[0-9]\{8\}_[0-9]\{4\}$//')
                ts=$(echo "${name}" | grep -oE '[0-9]{8}_[0-9]{4}$')
            else
                original=$(get_original_lv_from_snap "${name}")
                ts=$(echo "${name}" | grep -oE '[0-9]{8}_[0-9]{4}$')
            fi
            epoch=$(parse_snap_timestamp "${name}")
            if (( epoch > 0 )); then
                local age_s=$(( now - epoch ))
                local days=$(( age_s / 86400 ))
                local hours=$(( (age_s % 86400) / 3600 ))
                age_str="${days}d${hours}h"
            else
                age_str="unknown"
            fi
            printf "%-45s %-50s %8s %7s%%\n" "${name%%/*}/${original#*/}" "${name#*/}" "${age_str}" "${data_pct}"
        done
}

cmd_prune() {
    local pruned
    pruned=$(cmd_prune_count)
    log "Pruned ${pruned} expired snapshots"
}

cmd_prune_count() {
    # NOTE: stdout of this function is captured by callers (`pruned=$(cmd_prune_count)`),
    # so all log/warn output must go to stderr — the only thing on stdout is the count.
    local now cutoff pruned=0 vg
    now=$(date +%s)
    cutoff=$(( now - RETENTION_DAYS * 86400 ))

    for vg in $(active_vgs); do
        local snaps
        snaps=$(lvs --noheadings -o lv_name,pool_lv "${vg}" 2>/dev/null \
            | awk -v pool="${THINPOOL}" '$2 == pool { print $1 }' \
            | grep -E '_snap_|_pre_restore_' || true)
        [[ -z "${snaps}" ]] && continue

        while IFS= read -r snap; do
            local epoch
            epoch=$(parse_snap_timestamp "${snap}")
            if (( epoch > 0 && epoch < cutoff )); then
                if lvremove -f "${vg}/${snap}" >/dev/null 2>&1; then
                    log "  Pruned: ${vg}/${snap}" >&2
                    pruned=$((pruned + 1))
                else
                    warn "  Failed to prune: ${vg}/${snap}"
                fi
            fi
        done <<< "${snaps}"
    done

    echo "${pruned}"
}

cmd_restore() {
    local pvc_lv="${1:-}" snapshot_lv="${2:-}"

    if [[ -z "${pvc_lv}" || -z "${snapshot_lv}" ]]; then
        die "Usage: $0 restore <pvc-lv-name> <snapshot-lv-name>"
    fi

    # Find the VG that holds this PVC LV
    local vg found_vg=""
    for vg in $(active_vgs); do
        if lvs "${vg}/${pvc_lv}" >/dev/null 2>&1; then
            [[ -z "${found_vg}" ]] || die "PVC LV '${pvc_lv}' exists in both ${found_vg} and ${vg}; restore it by hand"
            found_vg="${vg}"
        fi
    done
    [[ -n "${found_vg}" ]] || die "PVC LV '${pvc_lv}' not found in any of: ${VGS}"
    VG="${found_vg}"
    if ! lvs "${VG}/${snapshot_lv}" >/dev/null 2>&1; then
        die "Snapshot LV '${snapshot_lv}' not found in VG '${VG}'"
    fi

    # Discover K8s context
    log "Discovering Kubernetes context for LV '${pvc_lv}'..."

    # volumeHandle is <region>/<zone>/<storage>/<lv>, e.g.
    # pve/pve/local-lvm/vm-9999-pvc-..., so match the storage AND the LV: the
    # same LV name can exist in two VGs mid-migration.
    local storage_id
    storage_id=$(storage_for_vg "${VG}") || die "No Proxmox storage id known for VG '${VG}'"
    local pv_info
    pv_info=$(kubectl get pv -o json 2>/dev/null | jq -r \
        --arg vh_suffix "/${storage_id}/${pvc_lv}" \
        '.items[] | select(.spec.csi.driver == "csi.proxmox.sinextra.dev")
            | select(.spec.csi.volumeHandle // "" | endswith($vh_suffix))
            | "\(.metadata.name) \(.spec.claimRef.namespace) \(.spec.claimRef.name)"' \
    ) || die "Failed to query PVs (is kubectl configured?)"

    if [[ -z "${pv_info}" ]]; then
        die "No PV found whose volumeHandle ends in '/${storage_id}/${pvc_lv}'"
    fi
    if (( $(echo "${pv_info}" | wc -l) > 1 )); then
        die "More than one PV matches '/${storage_id}/${pvc_lv}', refusing to guess: ${pv_info//$'\n'/; }"
    fi

    local pv_name pvc_ns pvc_name
    read -r pv_name pvc_ns pvc_name <<< "${pv_info}"
    log "Found: PV=${pv_name}, PVC=${pvc_ns}/${pvc_name}"

    # Find the workload (Deployment or StatefulSet) that uses this PVC
    local workload_type="" workload_name="" original_replicas=""

    # Check StatefulSets first (databases use these)
    local sts_info
    sts_info=$(kubectl get statefulset -n "${pvc_ns}" -o json 2>/dev/null | jq -r \
        --arg pvc "${pvc_name}" \
        '.items[] | select(
            (.spec.template.spec.volumes // [] | .[].persistentVolumeClaim.claimName == $pvc) or
            (.spec.volumeClaimTemplates // [] | .[].metadata.name as $vct |
                .spec.replicas as $r | range($r) | "\($vct)-\(.metadata.name)-\(.)" ) == $pvc
        ) | "\(.metadata.name) \(.spec.replicas)"' 2>/dev/null \
    ) || true

    # If not found via simple volume check, try matching VCT naming pattern
    if [[ -z "${sts_info}" ]]; then
        sts_info=$(kubectl get statefulset -n "${pvc_ns}" -o json 2>/dev/null | jq -r \
            --arg pvc "${pvc_name}" \
            '.items[] | .metadata.name as $sts | .spec.replicas as $r |
            select(.spec.volumeClaimTemplates != null) |
            .spec.volumeClaimTemplates[].metadata.name as $vct |
            [range($r)] | map("\($vct)-\($sts)-\(.)") |
            if any(. == $pvc) then "\($sts) \($r)" else empty end' 2>/dev/null \
        ) || true
    fi

    if [[ -n "${sts_info}" ]]; then
        read -r workload_name original_replicas <<< "${sts_info}"
        workload_type="statefulset"
    else
        # Check Deployments
        local deploy_info
        deploy_info=$(kubectl get deployment -n "${pvc_ns}" -o json 2>/dev/null | jq -r \
            --arg pvc "${pvc_name}" \
            '.items[] | select(
                .spec.template.spec.volumes // [] | .[].persistentVolumeClaim.claimName == $pvc
            ) | "\(.metadata.name) \(.spec.replicas)"' 2>/dev/null \
        ) || true

        if [[ -n "${deploy_info}" ]]; then
            read -r workload_name original_replicas <<< "${deploy_info}"
            workload_type="deployment"
        fi
    fi

    if [[ -z "${workload_type}" ]]; then
        warn "Could not auto-discover workload for PVC '${pvc_name}' in namespace '${pvc_ns}'."
        warn "You may need to scale down the pod manually."
        echo ""
        read -rp "Continue with LV swap anyway? (yes/no): " confirm
        [[ "${confirm}" == "yes" ]] || die "Aborted by user"
        workload_type="manual"
    fi

    # Dry-run output
    local backup_name="${pvc_lv}_pre_restore_$(date +"${SNAP_SUFFIX_FORMAT}")"
    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║                    RESTORE DRY-RUN                         ║"
    echo "╠══════════════════════════════════════════════════════════════╣"
    echo "║ PVC:       ${pvc_ns}/${pvc_name}"
    echo "║ PV:        ${pv_name}"
    if [[ "${workload_type}" != "manual" ]]; then
        echo "║ Workload:  ${workload_type}/${workload_name} (replicas: ${original_replicas}→0→${original_replicas})"
    fi
    echo "║"
    echo "║ Actions:"
    if [[ "${workload_type}" != "manual" ]]; then
        echo "║   1. Scale ${workload_type}/${workload_name} to 0 replicas"
        echo "║   2. Wait for pod termination"
    fi
    echo "║   3. Rename ${pvc_lv} → ${backup_name}"
    echo "║   4. Rename ${snapshot_lv} → ${pvc_lv}"
    if [[ "${workload_type}" != "manual" ]]; then
        echo "║   5. Scale ${workload_type}/${workload_name} back to ${original_replicas} replicas"
    fi
    echo "╚══════════════════════════════════════════════════════════════╝"
    echo ""

    # Interactive confirmation
    read -rp "Type 'yes' to proceed with restore: " confirm
    if [[ "${confirm}" != "yes" ]]; then
        die "Aborted by user"
    fi

    # Scale down
    if [[ "${workload_type}" != "manual" ]]; then
        log "Scaling ${workload_type}/${workload_name} to 0 replicas..."
        kubectl scale "${workload_type}/${workload_name}" -n "${pvc_ns}" --replicas=0

        log "Waiting for pod termination (timeout: 120s)..."
        kubectl wait --for=delete pod -l "app.kubernetes.io/name=${workload_name}" -n "${pvc_ns}" --timeout=120s 2>/dev/null || \
        kubectl wait --for=delete pod -l "app=${workload_name}" -n "${pvc_ns}" --timeout=120s 2>/dev/null || \
            warn "Timeout waiting for pods — continuing anyway (LV may still be in use)"
        sleep 5  # extra grace period for device detach
    fi

    # The node's VM must let go of the LV before the swap. Proxmox CSI
    # detaches the disk some seconds after the pod is gone (12 s in the
    # 2026-12-26 drill), and QEMU holds the LV open until then. A swap before
    # that leaves the VM on the old device, and the new pod gets the old data
    # back while this script reports success. The open count is read here on
    # the host: the host's kubeconfig cannot list VolumeAttachments.
    log "Waiting for ${pvc_lv} to be released by its node's VM (timeout: 180s)..."
    local waited=0
    while [[ "$(lvs --noheadings -o lv_device_open "${VG}/${pvc_lv}" 2>/dev/null | tr -d ' ')" == "open" ]]; do
        if (( waited >= 180 )); then
            warn "${pvc_lv} is still open after 180s"
            break
        fi
        sleep 3
        waited=$((waited + 3))
    done

    # Verify LV is not active
    local lv_active
    lv_active=$(lvs --noheadings -o lv_active "${VG}/${pvc_lv}" 2>/dev/null | tr -d ' ')
    if [[ "${lv_active}" == "active" ]]; then
        warn "LV ${pvc_lv} is still active. Attempting to deactivate..."
        # Close any LUKS mapper on the LV before deactivation
        if dmsetup ls 2>/dev/null | grep -q "${pvc_lv}"; then
            log "Closing LUKS mapper for ${pvc_lv}..."
            cryptsetup luksClose "${pvc_lv}" 2>/dev/null || true
        fi
        if ! lvchange -an "${VG}/${pvc_lv}" 2>/dev/null; then
            local scale_back=""
            if [[ "${workload_type}" != "manual" ]]; then
                scale_back=" Scale it back up with: kubectl scale ${workload_type}/${workload_name} -n ${pvc_ns} --replicas=${original_replicas}"
            fi
            die "LV ${pvc_lv} is still in use, so nothing was swapped.${scale_back}"
        fi
    fi

    # Snapshots have autoactivation off, so after a host boot they are
    # inactive. Activate this one before it takes the PVC's name.
    log "Activating ${snapshot_lv}"
    lvchange -ay "${VG}/${snapshot_lv}" || die "Failed to activate snapshot LV"

    # LV swap
    log "Renaming ${pvc_lv} → ${backup_name}"
    lvrename "${VG}" "${pvc_lv}" "${backup_name}" || die "Failed to rename original LV"

    log "Renaming ${snapshot_lv} → ${pvc_lv}"
    lvrename "${VG}" "${snapshot_lv}" "${pvc_lv}" || die "Failed to rename snapshot LV"

    # Scale back up
    if [[ "${workload_type}" != "manual" ]]; then
        log "Scaling ${workload_type}/${workload_name} back to ${original_replicas} replicas..."
        kubectl scale "${workload_type}/${workload_name}" -n "${pvc_ns}" --replicas="${original_replicas}"

        log "Waiting for pod to become Ready (timeout: 300s)..."
        kubectl wait --for=condition=Ready pod -l "app.kubernetes.io/name=${workload_name}" -n "${pvc_ns}" --timeout=300s 2>/dev/null || \
        kubectl wait --for=condition=Ready pod -l "app=${workload_name}" -n "${pvc_ns}" --timeout=300s 2>/dev/null || \
            warn "Timeout waiting for pod Ready — check manually"
    fi

    echo ""
    log "Restore complete!"
    log "Old data preserved as: ${backup_name}"
    log "To delete old data after verification: lvremove -f ${VG}/${backup_name}"
}

# --- Main ---

usage() {
    cat <<EOF
Usage: $(basename "$0") <command> [args]

Commands:
  snapshot              Create thin snapshots of all PVC LVs in every VG of LVM_SNAP_VGS
  list                  List existing snapshots with age and data%
  selection             Show which PVC LVs a snapshot run would snapshot, and why not
  prune                 Remove snapshots older than ${RETENTION_DAYS} days
  restore <lv> <snap>   Restore a PVC from a snapshot (interactive)

Environment:
  LVM_SNAP_VGS          VGs to cover, space-separated (default: pve sas)
  LVM_SNAP_PUSHGATEWAY  Pushgateway URL (default: ${PUSHGATEWAY})
  KUBECONFIG            Kubeconfig path (default: /root/.kube/config)
EOF
}

main() {
    local cmd="${1:-}"
    shift || true

    # Acquire lock (except for list and selection, which only read)
    if [[ "${cmd}" != "list" && "${cmd}" != "selection" && "${cmd}" != "" && "${cmd}" != "help" && "${cmd}" != "--help" && "${cmd}" != "-h" ]]; then
        exec 200>"${LOCKFILE}"
        if ! flock -n 200; then
            die "Another instance is already running (lockfile: ${LOCKFILE})"
        fi
    fi

    case "${cmd}" in
        snapshot) cmd_snapshot ;;
        list)     cmd_list ;;
        selection) cmd_selection ;;
        prune)    cmd_prune ;;
        restore)  cmd_restore "$@" ;;
        help|--help|-h|"") usage ;;
        *) die "Unknown command: ${cmd}. Run '$0 help' for usage." ;;
    esac
}

main "$@"
