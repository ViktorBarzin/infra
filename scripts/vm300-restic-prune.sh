#!/bin/bash
# Prunes VM 300's restic repository and queues the changed files for the
# offsite copy. VM 300 writes through rest-server in append-only mode, so it
# cannot delete snapshots; pruning happens here, on the host (ADR-0056).
# Installed by playbooks/pve-host.yml (tag vm300-backup) as
# /usr/local/bin/vm300-restic-prune, run daily by vm300-restic-prune.timer.
set -euo pipefail

BACKUP_ROOT=/mnt/backup
REPO="${BACKUP_ROOT}/vm300-restic/vm300"
PASSWORD_FILE=/etc/vm300-rest-server/repo-password
MANIFEST="${BACKUP_ROOT}/.changed-files"
PUSHGATEWAY="${VM300_PRUNE_PUSHGATEWAY:-http://10.0.20.100:30091}"
STAMP=$(mktemp)
trap 'rm -f "$STAMP"' EXIT

push() {
    printf 'vm300_restic_prune_last_run_timestamp_seconds %s\nvm300_restic_prune_success %s\n' "$(date +%s)" "$1" |
        curl -fsS --max-time 10 --data-binary @- "${PUSHGATEWAY}/metrics/job/vm300-restic-prune" || true
}

restic_repo() { # As the rest-server user: restic writes repository files only
    # their owner can read, and rest-server must keep reading them.
    runuser -u vm300-rest -- restic -r "$REPO" --password-file "$PASSWORD_FILE" "$@"
}

touch -d '-25 hours' "$STAMP"

# Remove stale locks first. A restic process on VM 300 that dies without
# cleaning up (VM shut down or the process killed mid-run) leaves its lock
# behind, and prune needs an exclusive lock, so every prune after it failed:
# a lock from 2026-12-26 20:50 UTC stopped the 12-27 prune
# (VM300ResticPruneFailing). Plain `unlock` (no --remove-all) removes only
# locks that are stale: not refreshed for 30 minutes, and a live restic
# refreshes its lock every 5. A running backup keeps its lock.
restic_repo unlock || true

rc=0
restic_repo forget --prune --keep-daily 7 --keep-weekly 4 --keep-monthly 12 || rc=$?

# offsite-sync-backup copies only the paths listed in the manifest (relative to
# /mnt/backup); its weekly full walk removes the pack files prune deleted.
# The window covers backups written since yesterday's run. Queued even when
# prune failed: the night's backup is in the repository either way, and
# tomorrow's 25-hour window no longer reaches it.
(
    flock -x 200
    find "${BACKUP_ROOT}/vm300-restic" -type f -newer "$STAMP" | sed "s|^${BACKUP_ROOT}/||" >> "$MANIFEST"
) 200>"${MANIFEST}.lock"

if [ "$rc" -ne 0 ]; then
    push 0
    exit 1
fi
push 1
