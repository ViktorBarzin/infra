#!/usr/bin/env bash
# nfs-changes-take — hand nfs-change-tracker's log to both of its readers.
#
# Deploy to PVE host at /usr/local/bin/nfs-changes-take (a helper in
# scripts/ci/pve-scripts-sync.sh; it has no units of its own).
#
# nfs-change-tracker.service appends one line per changed path under /srv/nfs
# and /srv/nfs-ssd to /mnt/backup/.nfs-changes.log. Two nightly-chain steps
# read it:
#   nfs-mirror           which top-level trees of /srv/nfs changed, so the
#                        nightly pass walks only those trees
#   offsite-sync-backup  Step 2, every changed Immich file, sent straight to
#                        the Synology
# Whichever of the two runs first empties the log, so neither may read it on
# its own: offsite runs about an hour after nfs-mirror and would empty the
# log before nfs-mirror saw that hour's events, or the other way round. This
# script is the only reader. Under one lock it moves the log's lines out and
# gives each line to both:
#   OFFSITE_PENDING  every line, as offsite-sync-backup took them itself
#                    until 2026-12-26; offsite removes the file after a
#                    successful Step 2
#   TREES_PENDING    the name of each top-level tree of NFS_ROOT that the
#                    lines touch, one per line, sorted and unique
#
# Usage:
#   nfs-changes-take                       take the log (offsite-sync-backup)
#   nfs-changes-take --claim-trees FILE    take the log, then move every tree
#                                          in TREES_PENDING into FILE
#                                          (nfs-mirror; FILE keeps what was
#                                          claimed until a run succeeds)
#
# Crash safety: the log is copied to INBOX and emptied first, then INBOX is
# handed out and removed last. A run that dies part way leaves INBOX for the
# next run to hand out again. A line can then reach a reader twice; both
# readers deduplicate, so that costs nothing. Copy and truncate of the log
# are not atomic: a line the tracker writes between the two is lost. That
# window is microseconds, and nfs-mirror's weekly full walk and offsite's
# monthly full pass cover it.
set -euo pipefail

LOG="${NFS_CHANGES_LOG:-/mnt/backup/.nfs-changes.log}"
NFS_ROOT="${NFS_CHANGES_ROOT:-/srv/nfs}"
INBOX="${NFS_CHANGES_INBOX:-/var/lib/nfs-changes/inbox}"
LOCK="${NFS_CHANGES_LOCK:-/run/lock/nfs-changes-take.lock}"
# Both paths are read by their owners; keep the defaults in step with
# offsite-sync-backup's NFS_PENDING and nfs-mirror's TREES_PENDING.
OFFSITE_PENDING="${OFFSITE_NFS_PENDING:-/var/lib/offsite-sync-backup/nfs-changes.pending}"
TREES_PENDING="${NFS_MIRROR_TREES_PENDING:-/var/lib/nfs-mirror/changed-trees}"

CLAIM=""
case "${1:-}" in
    "") ;;
    --claim-trees) CLAIM="${2:?--claim-trees needs a file}" ;;
    *) echo "usage: nfs-changes-take [--claim-trees FILE]" >&2; exit 2 ;;
esac

for f in "$INBOX" "$OFFSITE_PENDING" "$TREES_PENDING" "$LOCK" ${CLAIM:+"$CLAIM"}; do
    mkdir -p "$(dirname "$f")"
done

exec 9>"$LOCK"
flock -w 600 9 || { echo "nfs-changes-take: lock $LOCK busy for 10 min" >&2; exit 1; }

if [ -s "$LOG" ]; then
    cat "$LOG" >>"$INBOX"
    : >"$LOG"
fi

if [ -s "$INBOX" ]; then
    cat "$INBOX" >>"$OFFSITE_PENDING"
    # "<root>/<tree>/..." or "<root>/<tree>" -> "<tree>". "." and ".." are
    # dropped: nfs-mirror builds "<root>/./<tree>" from each name.
    touch "$TREES_PENDING"
    awk -v root="${NFS_ROOT%/}/" '
        index($0, root) == 1 {
            rest = substr($0, length(root) + 1)
            n = index(rest, "/"); if (n) rest = substr(rest, 1, n - 1)
            if (rest != "" && rest != "." && rest != "..") print rest
        }' "$INBOX" | sort -u - "$TREES_PENDING" >"$TREES_PENDING.new"
    mv -f "$TREES_PENDING.new" "$TREES_PENDING"
    rm -f "$INBOX"
fi

if [ -n "$CLAIM" ]; then
    touch "$TREES_PENDING" "$CLAIM"
    sort -u "$CLAIM" "$TREES_PENDING" >"$CLAIM.new"
    mv -f "$CLAIM.new" "$CLAIM"
    : >"$TREES_PENDING"
fi
