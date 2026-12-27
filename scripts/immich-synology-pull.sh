#!/bin/bash
# immich-synology-pull: first Friday of a month, 12:00 UTC, an hour before
# the Immich Postgres restore test (CronJob immich/postgresql-restore-test).
# Pulls the Synology's copy of the Immich WAL archive and base backups into
# /srv/nfs/immich-synology-copy/, which that test restores from on the first
# Friday (source "synology"). So the monthly test proves the bytes on the
# Synology restore, not the host's own copy.
#
# The cluster cannot read the Synology's Backup share itself: its NFS export
# squashes every uid, root included, and widening it would give every node
# read access to all backups. This host already reaches the Synology over
# SSH for offsite-sync-backup.
# Plan: docs/plans/2026-12-27-mysql-immich-delta-backups.md, step 5.
set -euo pipefail
SYNOLOGY="${SYNOLOGY:-Administrator@192.168.1.13}"
SRC="${IMMICH_SYNOLOGY_SRC:-/volume1/Backup/Viki/nfs/immich}"
DEST="${IMMICH_SYNOLOGY_COPY:-/srv/nfs/immich-synology-copy}"

mkdir -p "${DEST}"
rsync -rlt --delete --stats -e "ssh -o BatchMode=yes -o ConnectTimeout=10" \
    "${SYNOLOGY}:${SRC}/postgresql-wal" "${SYNOLOGY}:${SRC}/postgresql-base" "${DEST}/"
# The restore test runs as the image's postgres uid.
chown -R 999:33 "${DEST}"
chmod -R u+rwX,g+rX,o-rwx "${DEST}"
echo "immich-synology-pull: $(du -sh "${DEST}" | cut -f1) in ${DEST}"
