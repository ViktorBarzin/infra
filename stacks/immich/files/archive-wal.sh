#!/bin/sh
# archive_command of the Immich Postgres: archive-wal.sh %p %f
# Stores each finished WAL segment (and .history/.backup file) compressed in
# the NFS archive /srv/nfs/immich/postgresql-wal, mounted at WAL_ARCHIVE_DIR.
# Rules from the PostgreSQL manual, "Setting Up WAL Archiving":
# - exit 0 only once the file is stored; Postgres then may recycle it;
# - a file already archived with identical content is a success: the
#   archiver can die after the rename and before Postgres records it, and a
#   plain "test ! -f" would then fail that segment for ever;
# - a file already archived with different content is a failure, never an
#   overwrite.
# A .part left by a killed run is overwritten (-f).
# Tests: tests/immich-archive-wal.test.sh
set -eu
src=$1
name=$2
dir=${WAL_ARCHIVE_DIR:-/wal-archive}
dst="$dir/$name.zst"
if [ -f "$dst" ]; then
    if zstd -q -dc "$dst" | cmp -s - "$src"; then
        exit 0
    fi
    echo "archive-wal: $dst exists with different content" >&2
    exit 1
fi
zstd -q -f -o "$dst.part" "$src"
sync "$dst.part"
mv "$dst.part" "$dst"
sync "$dir"
