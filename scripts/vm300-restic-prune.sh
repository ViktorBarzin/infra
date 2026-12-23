#!/bin/bash
# Prunes VM 300's restic repository and queues the changed files for the
# offsite copy. VM 300 writes through rest-server in append-only mode, so it
# cannot delete snapshots; pruning happens here, on the host (ADR-0055).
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

# As the rest-server user: restic writes repository files only their owner
# can read, and rest-server must keep reading them.
if ! runuser -u vm300-rest -- restic -r "$REPO" --password-file "$PASSWORD_FILE" forget --prune \
        --keep-daily 7 --keep-weekly 4 --keep-monthly 12; then
    push 0
    exit 1
fi

# offsite-sync-backup copies only the paths listed in the manifest (relative to
# /mnt/backup); its weekly full walk removes the pack files prune deleted.
# The window covers backups written since yesterday's run.
touch -d '-25 hours' "$STAMP"
(
    flock -x 200
    find "${BACKUP_ROOT}/vm300-restic" -type f -newer "$STAMP" | sed "s|^${BACKUP_ROOT}/||" >> "$MANIFEST"
) 200>"${MANIFEST}.lock"
push 1
