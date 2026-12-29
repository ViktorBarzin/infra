#!/usr/bin/env bash
# Checks stacks/immich/files/base-backup.sh, the weekly physical base backup
# of the Immich Postgres, with fake pg_basebackup, psql and perl: a base only
# ever appears complete under its final name, a failed or killed run leaves
# nothing a restore could mistake for a base, and success is reported only
# for a stored base.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$HERE/stacks/immich/files/base-backup.sh"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
mkdir -p "$T/bin" "$T/base"

cat > "$T/bin/pg_basebackup" <<'EOF'
#!/bin/sh
echo "$*" > "$FAKE_LOG/pg_basebackup.args"
while [ $# -gt 0 ]; do [ "$1" = -D ] && dir=$2; shift; done
mkdir -p "$dir"; head -c 4096 /dev/urandom > "$dir/base.tar.gz"
[ -n "${FAKE_BASEBACKUP_FAIL:-}" ] && exit 1
head -c 512 /dev/urandom > "$dir/pg_wal.tar.gz"; echo '{}' > "$dir/backup_manifest"
EOF
cat > "$T/bin/psql" <<'EOF'
#!/bin/sh
case "$*" in
  *server_version*) echo 15.14 ;;
  *pg_extension*) printf 'extension.vchord=0.4.3\nextension.vector=0.8.1\n' ;;
esac
EOF
cat > "$T/bin/perl" <<'EOF'
#!/bin/sh
cat > "$FAKE_LOG/pushed"
[ -z "${FAKE_PUSH_FAIL:-}" ]
EOF
chmod +x "$T/bin/"*

run() {
  rm -f "$T/pushed"
  env PATH="$T/bin:$PATH" FAKE_LOG="$T" BASE_DIR="$T/base" PUSHGATEWAY_URL=http://pgw/x \
    POSTGRES_IMAGE='ghcr.io/immich-app/postgres:15@sha256:abc' "$@" bash "$SCRIPT" >"$T/out" 2>&1
}
bases() { find "$T/base" -mindepth 1 -maxdepth 1 -type d -not -name '*.partial' | wc -l; }

mkdir -p "$T/base/20261201T130000Z.partial"
run; rc=$?
b=$(find "$T/base" -mindepth 1 -maxdepth 1 -type d -not -name '*.partial' | head -1)
check "success: exits 0" '[ "$rc" = 0 ]'
check "success: one base under its final name, no .partial left" '[ "$(bases)" = 1 ] && [ -z "$(find "$T/base" -name "*.partial")" ]'
check "success: tar, gzip, WAL streamed into the base" 'grep -q -- "-Ft" "$T/pg_basebackup.args" && grep -q -- "-z" "$T/pg_basebackup.args" && grep -q -- "-X stream" "$T/pg_basebackup.args"'
check "success: base files present" '[ -s "$b/base.tar.gz" ] && [ -s "$b/pg_wal.tar.gz" ] && [ -s "$b/backup_manifest" ]'
check "success: meta records the image digest and extension versions" 'grep -qx "image=ghcr.io/immich-app/postgres:15@sha256:abc" "$b/meta" && grep -qx "server_version=15.14" "$b/meta" && grep -qx "extension.vchord=0.4.3" "$b/meta"'
check "success: pushes last success time and size" 'grep -q "^backup_last_success_timestamp [0-9]" "$T/pushed" && grep -q "^backup_output_bytes [1-9]" "$T/pushed"'

rm -rf "$T/base"/*
run FAKE_BASEBACKUP_FAIL=1; rc=$?
check "pg_basebackup fails: exits non-zero" '[ "$rc" != 0 ]'
check "pg_basebackup fails: no base, no .partial" '[ -z "$(ls -A "$T/base")" ]'
check "pg_basebackup fails: no success pushed" '[ ! -e "$T/pushed" ]'

run FAKE_PUSH_FAIL=1; rc=$?
check "push fails: exits non-zero so the Job shows failed" '[ "$rc" != 0 ]'
check "push fails: the stored base is kept" '[ "$(bases)" = 1 ]'

echo
[ "$fails" = 0 ] && echo "all passed" || echo "$fails failed"
[ "$fails" = 0 ]
