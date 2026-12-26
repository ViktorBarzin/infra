#!/bin/bash
# Tests for sqlite_copy in scripts/daily-backup.sh. No host access: builds
# small SQLite files in a temp dir. Needs sqlite3 and python3.
# Run: bash scripts/daily-backup.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'chmod -R u+w "$WORK"; rm -rf "$WORK"' EXIT

fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }

# shellcheck source=daily-backup.sh
DAILY_BACKUP_SOURCE_ONLY=1 . "$HERE/daily-backup.sh"
set +e   # daily-backup.sh turns on errexit; these checks read return codes
export SQLITE_TIMEOUT=10

# snapshot_db <dir> <wal-rows>: a WAL-mode database of 2000 rows (about 500
# pages) as an LVM snapshot catches it while the app has it open: the -shm
# the app wrote, <wal-rows> more rows not yet checkpointed in the -wal, and
# the directory read-only. On 2026-12-25 this state made `.backup` loop until
# its timeout for calibre app.db, navidrome and immich-memories, 5 minutes
# each.
snapshot_db() {
  mkdir -p "$1"
  (cd "$1" && python3 -I -c '
import os, shutil, sqlite3, sys
c = sqlite3.connect("app.db")
c.execute("pragma journal_mode=wal"); c.execute("pragma wal_autocheckpoint=0")
c.execute("create table t(x)")
c.executemany("insert into t values (?)", [("x" * 1000,)] * 2000); c.commit()
c.execute("pragma wal_checkpoint(TRUNCATE)")
c.executemany("insert into t values (?)", [("y" * 1000,)] * int(sys.argv[1])); c.commit()
for s in ("", "-wal", "-shm"): shutil.copy("app.db" + s, "snap" + s)
c.close()
for s in ("", "-wal", "-shm"): os.replace("snap" + s, "app.db" + s)
' "$2")
  chmod a-w "$1" "$1"/*
}

rows() { sqlite3 "$1" 'select count(*) from t' 2>/dev/null; }

# 1. Snapshot with an empty WAL: copy finishes fast and has every row.
snapshot_db "$WORK/s1" 0
start=$(date +%s)
sqlite_copy "$WORK/s1/app.db" "$WORK/out1.db"; rc=$?
took=$(($(date +%s) - start))
[ "$rc" = 0 ] && ok "empty WAL: copy succeeds" || bad "empty WAL: rc=$rc after ${took}s"
[ "$took" -lt 5 ] && ok "empty WAL: done in ${took}s" || bad "empty WAL: took ${took}s"
[ "$(rows "$WORK/out1.db")" = 2000 ] && ok "empty WAL: 2000 rows" || bad "empty WAL: rows=$(rows "$WORK/out1.db")"

# 2. Snapshot with committed rows still in the WAL: the copy includes them.
snapshot_db "$WORK/s2" 300
sqlite_copy "$WORK/s2/app.db" "$WORK/out2.db"; rc=$?
[ "$rc" = 0 ] && ok "WAL rows: copy succeeds" || bad "WAL rows: rc=$rc"
[ "$(rows "$WORK/out2.db")" = 2300 ] && ok "WAL rows: 2300 rows" || bad "WAL rows: rows=$(rows "$WORK/out2.db")"

# 3. Last night's copy and its leftovers are in the way: they are replaced.
printf 'old' >"$WORK/out3.db"; printf 'x' >"$WORK/out3.db-journal"; printf 'x' >"$WORK/out3.db-wal"
sqlite_copy "$WORK/s1/app.db" "$WORK/out3.db"; rc=$?
[ "$rc" = 0 ] && ok "existing dest: copy succeeds" || bad "existing dest: rc=$rc"
[ "$(rows "$WORK/out3.db")" = 2000 ] && ok "existing dest: 2000 rows" || bad "existing dest: rows=$(rows "$WORK/out3.db")"
[ ! -e "$WORK/out3.db-journal" ] && [ ! -e "$WORK/out3.db-wal" ] && ok "existing dest: no stale journal or WAL" || bad "existing dest: stale journal or WAL left"

echo
[ "$fails" = 0 ] && echo "all passed" || echo "$fails failed"
[ "$fails" = 0 ]
