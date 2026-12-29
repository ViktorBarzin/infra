#!/usr/bin/env bash
# Checks stacks/immich/files/archive-wal.sh, the Immich Postgres
# archive_command, against the rules in the PostgreSQL manual ("Setting Up
# WAL Archiving"): non-zero only when the segment is not safely archived,
# zero for a segment archived before whose copy is identical (a run that
# died after the rename), and never jammed by a leftover .part file.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$HERE/stacks/immich/files/archive-wal.sh"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
mkdir -p "$T/pg_wal" "$T/archive"
seg=000000010000000A0000001B
head -c 1048576 /dev/urandom > "$T/pg_wal/$seg"
run() { WAL_ARCHIVE_DIR="$T/archive" sh "$SCRIPT" "$@" >"$T/out" 2>&1; }

run "$T/pg_wal/$seg" "$seg"; rc=$?
check "new segment: exits 0" '[ "$rc" = 0 ]'
check "new segment: stored compressed, no .part left" '[ -f "$T/archive/$seg.zst" ] && [ ! -e "$T/archive/$seg.zst.part" ]'
check "new segment: decompresses to the same bytes" 'zstd -q -dc "$T/archive/$seg.zst" | cmp -s - "$T/pg_wal/$seg"'

run "$T/pg_wal/$seg" "$seg"; rc=$?
check "same segment again (archiver died after rename): exits 0" '[ "$rc" = 0 ]'

head -c 1048576 /dev/urandom > "$T/pg_wal/other"
run "$T/pg_wal/other" "$seg"; rc=$?
check "different content under an archived name: exits non-zero" '[ "$rc" != 0 ]'
check "different content: archived copy untouched" 'zstd -q -dc "$T/archive/$seg.zst" | cmp -s - "$T/pg_wal/$seg"'

seg2=000000010000000A0000001C
head -c 1048576 /dev/urandom > "$T/pg_wal/$seg2"
echo junk > "$T/archive/$seg2.zst.part"
run "$T/pg_wal/$seg2" "$seg2"; rc=$?
check "leftover .part from a killed run: exits 0 and archives" '[ "$rc" = 0 ] && zstd -q -dc "$T/archive/$seg2.zst" | cmp -s - "$T/pg_wal/$seg2"'

echo history > "$T/pg_wal/00000002.history"
run "$T/pg_wal/00000002.history" 00000002.history; rc=$?
check "timeline history file: archived" '[ "$rc" = 0 ] && [ -f "$T/archive/00000002.history.zst" ]'

chmod 555 "$T/archive"
seg3=000000010000000A0000001D
head -c 1024 /dev/urandom > "$T/pg_wal/$seg3"
run "$T/pg_wal/$seg3" "$seg3"; rc=$?
chmod 755 "$T/archive"
check "unwritable archive: exits non-zero" '[ "$rc" != 0 ] && [ ! -e "$T/archive/$seg3.zst" ]'

echo
[ "$fails" = 0 ] && echo "all passed" || echo "$fails failed"
[ "$fails" = 0 ]
