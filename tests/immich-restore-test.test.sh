#!/usr/bin/env bash
# Checks the pure helpers and the prune step of
# stacks/immich/files/restore-test.sh (the Immich Postgres restore test):
# which base and marker it restores (the newest base finished before the
# marker), and that prune keeps the tested base and
# the one before it, deletes nothing when it cannot find where the WAL to
# keep starts, and never touches WAL newer than the oldest kept base.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$HERE/stacks/immich/files/restore-test.sh"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
# shellcheck source=/dev/null
. "$SCRIPT"
set +eu  # the script sets -euo pipefail for itself

mkbase() { mkdir -p "$1"; for f in base.tar.gz pg_wal.tar.gz backup_manifest meta; do echo x >"$1/$f"; done; }
B="$T/src/postgresql-base"; W="$T/src/postgresql-wal"
mkdir -p "$B" "$W"
mkbase "$B/20261210T130000Z"; mkbase "$B/20261217T130000Z"; mkbase "$B/20261224T130000Z"
mkbase "$B/20261231T130000Z.partial"
mkdir -p "$B/20261231T130001Z"; echo x >"$B/20261231T130001Z/base.tar.gz"
check "complete_bases: whole bases only, oldest first" \
  '[ "$(complete_bases "$B" | tr "\n" " ")" = "20261210T130000Z 20261217T130000Z 20261224T130000Z " ]'

touch -d @1000 "$B/20261210T130000Z/meta"; touch -d @2000 "$B/20261217T130000Z/meta"; touch -d @3000 "$B/20261224T130000Z/meta"
check "newest_base_before: the newest base finished before the marker" '[ "$(newest_base_before "$B" 2500)" = 20261217T130000Z ]'
check "newest_base_before: the newest base when all finished before" '[ "$(newest_base_before "$B" 9999)" = 20261224T130000Z ]'
check "newest_base_before: none before fails" '! newest_base_before "$B" 1000 >/dev/null'

touch "$W/000000010000001000000030.zst"
rows='9|300|10|000000010000001000000031
8|200|10|000000010000001000000030
7|100|9|00000001000000100000002F'
check "pick_marker: newest marker whose segment is archived" '[ "$(pick_marker "$W" <<<"$rows")" = "8|200|10|000000010000001000000030" ]'
check "pick_marker: none archived fails" '! pick_marker "$T/nowhere" <<<"$rows" >/dev/null'

three=(20261210T130000Z 20261217T130000Z 20261224T130000Z)
check "prune list: tested newest keeps the one before" '[ "$(bases_to_prune 20261224T130000Z "${three[@]}")" = 20261210T130000Z ]'
check "prune list: tested middle keeps all" '[ -z "$(bases_to_prune 20261217T130000Z "${three[@]}")" ]'
check "prune list: tested base missing deletes nothing" '[ -z "$(bases_to_prune 20261230T130000Z "${three[@]}")" ]'
check "oldest_kept: the base before the tested one" '[ "$(oldest_kept 20261224T130000Z "${three[@]}")" = 20261217T130000Z ]'
check "oldest_kept: the tested one when it is oldest" '[ "$(oldest_kept 20261210T130000Z "${three[@]}")" = 20261210T130000Z ]'

mkdir -p "$T/bin" "$T/scratch"
cat >"$T/bin/pg_archivecleanup" <<'EOF'
#!/bin/sh
echo "$*" >"$FAKE_LOG"
EOF
chmod +x "$T/bin/pg_archivecleanup"
label() { printf 'START WAL LOCATION: 0/0 (file %s)\nLABEL: immich-base-%s\n' "$1" "$2" | zstd -q -o "$W/$1.$3.backup.zst"; }
label 000000010000001000000020 20261217T130000Z 00000028
label 000000010000001000000010 20261210T130000Z 00000060
echo 20261224T130000Z >"$T/scratch/tested-base"
runprune() { env PATH="$T/bin:$PATH" FAKE_LOG="$T/cleanup.args" SCRATCH="$T/scratch" PRUNE_ROOT="$T/src" bash "$SCRIPT" prune >"$T/out" 2>&1; }
runprune; rc=$?
check "prune: exits 0" '[ "$rc" = 0 ]'
check "prune: deletes only the base before the kept two" '[ ! -e "$B/20261210T130000Z" ] && [ -d "$B/20261217T130000Z" ] && [ -d "$B/20261224T130000Z" ]'
check "prune: WAL cut at the oldest kept base" '[ "$(cat "$T/cleanup.args")" = "-x .zst $W 000000010000001000000020.00000028.backup" ]'

rm -f "$W"/*.backup.zst "$T/cleanup.args"
mkbase "$B/20261203T130000Z"
runprune; rc=$?
check "prune without the kept base's backup file: exits non-zero" '[ "$rc" != 0 ]'
check "prune without the kept base's backup file: deletes nothing" '[ -d "$B/20261203T130000Z" ] && [ ! -e "$T/cleanup.args" ]'

echo
[ "$fails" = 0 ] && echo "all passed" || echo "$fails failed"
[ "$fails" = 0 ]
