#!/usr/bin/env bash
# pvc-backup-policy: the one list of Proxmox-CSI volumes that the host's
# nightly volume steps treat differently, read by lvm-pvc-snapshot and
# daily-backup. Sourced, not run. pve-scripts-sync deploys it to
# /usr/local/bin/pvc-backup-policy before the scripts that read it.
#
# Until 2026-12-29 this list lived only in daily-backup's skip `case`, so
# lvm-pvc-snapshot went on snapshotting 13 volumes that daily-backup never
# read. Their daily snapshots were most of the thin pools' copy-on-write
# work: 99% of sas copies and 22% of pve copies in a 10-minute trace
# (docs/research/2026-12-29-r730-host-io/host.md).
#
# One entry per line: <namespace>/<pvc> <snapshot> <reason>
#   snapshot "no":   lvm-pvc-snapshot takes no daily snapshot. With no
#                    snapshot, daily-backup never sees the volume either.
#   snapshot "keep": the 3-day snapshots stay, as an instant rollback;
#                    daily-backup does not copy the volume.
# daily-backup copies none of the listed volumes; <reason> is its log line.
#
# Keyed by namespace and PVC name, so an entry still holds when the PV and
# its LV are recreated. A volume whose LV has no PV is not matched, so it is
# snapshotted: the list can only leave out a volume it can name.
#
# A new entry names the job that covers the volume, and that job must have
# succeeded and reached the Synology first. Each volume's restore path is in
# docs/runbooks/restore-pvc-from-backup.md.
#
# Why each volume is here:
# - immich-postgresql: WAL archive every 15 min to /srv/nfs/immich/postgresql-wal,
#   a weekly base backup and a weekly pg_dumpall (immich/postgresql-backup).
# - rybbit ClickHouse: rybbit/clickhouse-backup, a chunked native export to
#   /srv/nfs/clickhouse-backup/<date>/ every night.
# - claude-sessions ClickHouse: claude-sessions/clickhouse-backup, a nightly
#   clickhouse-backup snapshot of every table to /srv/nfs/claude-sessions-backup/
#   (stacks/claude-sessions files/snapshot.sh, ADR-0063).
# - agent-pool: agent-pool-auths-backup writes the sign-ins to Vault
#   secret/agent-pool-auths every hour; a plaintext copy would hold live
#   refresh tokens, and the config is rebuilt from Vault on each start.
# - mailserver data: mailserver/mailserver-backup, rsync --link-dest of the
#   mail and its state to /srv/nfs/mailserver-backup/<week>/ every night.
# - Vault audit volumes: the audit-tail sidecar ships every line to Loki
#   ({job="vault/audit-tail"}, 26 weeks); vault-audit-rotate gzips the log to
#   /srv/nfs/vault-backup/audit/ (30 days).
# - data-vault-1 and -2: Raft followers of data-vault-0, which stays in both
#   steps; a restore uses vault-raft-backup or data-vault-0, and they rejoin.
# - technitium secondary and tertiary: replicas; zones come from the primary,
#   and the technitium-config Job sets them up again on an empty volume.
# - chrome-service profile: chrome-service/chrome-service-backup, rsync
#   --link-dest to /srv/nfs/chrome-service-backup/<date>/, 14 generations.
# - garage data and meta (snapshots kept, Viktor 2026-12-29): garage-backup
#   copies every bucket to /srv/nfs/cloud-buckets/ nightly, 7 kept. The
#   snapshots keep the data and its metadata together for a fast rollback;
#   without them a restore re-uploads every object (docs/runbooks/garage.md).
#   Copying the raw files hit the 30-minute rsync timeout three nights
#   running (12-03..12-05), and the metadata alone restores nothing.

PVC_BACKUP_POLICY_LIST='
immich/immich-postgresql-data-encrypted             no    covered by its WAL archive, weekly base backup and immich/postgresql-backup dumps
rybbit/rybbit-clickhouse-data-proxmox               no    covered by rybbit/clickhouse-backup
claude-sessions/claude-sessions-data-encrypted      no    covered by claude-sessions/clickhouse-backup
agent-pool/agent-pool-data-encrypted                no    covered by agent-pool/agent-pool-auths-backup to Vault
mailserver/mailserver-data-encrypted                no    covered by mailserver/mailserver-backup
vault/audit-vault-0                                 no    audit log is in Loki and vault-audit-rotate archives
vault/audit-vault-1                                 no    audit log is in Loki and vault-audit-rotate archives
vault/audit-vault-2                                 no    audit log is in Loki and vault-audit-rotate archives
vault/data-vault-1                                  no    Raft follower of data-vault-0; covered by vault-raft-backup
vault/data-vault-2                                  no    Raft follower of data-vault-0; covered by vault-raft-backup
technitium/technitium-secondary-config-encrypted    no    replica of technitium-primary-config-encrypted
technitium/technitium-tertiary-config-encrypted     no    replica of technitium-primary-config-encrypted
chrome-service/chrome-service-profile-encrypted     no    covered by chrome-service/chrome-service-backup
garage/garage-data-encrypted                        keep  covered by garage/garage-backup
garage/garage-meta-encrypted                        keep  its data blocks are not copied; covered by garage/garage-backup
'

# pvc_policy <ns/pvc>: prints "<snapshot> <reason>" for a listed volume;
# returns 1 for any other.
pvc_policy() {
    local key snap reason
    while read -r key snap reason; do
        [ "${key}" = "$1" ] || continue
        printf '%s %s\n' "${snap}" "${reason}"
        return 0
    done <<<"${PVC_BACKUP_POLICY_LIST}"
    return 1
}

# pvc_copy_skip_reason <ns/pvc>: prints why daily-backup does not copy the
# volume; returns 1 when it copies it.
pvc_copy_skip_reason() {
    local p
    p=$(pvc_policy "$1") || return 1
    printf '%s\n' "${p#* }"
}

# pvc_snapshot_skip_list: the <ns/pvc> of every volume lvm-pvc-snapshot
# leaves out, one per line.
pvc_snapshot_skip_list() {
    local key snap reason
    while read -r key snap reason; do
        [ "${snap}" = no ] && printf '%s\n' "${key}"
    done <<<"${PVC_BACKUP_POLICY_LIST}"
    return 0
}
