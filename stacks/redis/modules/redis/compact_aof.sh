#!/bin/sh
# compact_aof.sh: rewrite Redis's append-only log and wait until the rewrite
# is done. The redis-aof-compact Job runs it; the Proxmox host's
# lvm-pvc-snapshot starts that Job just before it snapshots the volumes
# (scripts/lvm-pvc-snapshot.sh, PRE_SNAPSHOT_JOBS).
#
# Why: by midnight the log's incr file holds a day of writes (466 MB against
# a 32 MB base on 2026-12-30), and daily-backup copied the whole file every
# night. After a rewrite the snapshot holds a fresh base and an empty incr
# file. Leaving the log out of the copy is not an option: with appendonly
# on and no appendonlydir, Redis starts empty and ignores dump.rdb.
#
# Runs as the ACL user backup (acl_users.json: BGREWRITEAOF, INFO), password
# in REDISCLI_AUTH. Exits 1 when the login fails, the rewrite fails or it is
# still running after COMPACT_TIMEOUT seconds.
set -eu
cli() { redis-cli -h "${REDIS_HOST}" -p "${REDIS_PORT:-6379}" --no-auth-warning --user backup "$@"; }
field() { printf '%s\n' "$info" | sed -n "s/^$1://p"; }

# After a refused AUTH redis-cli carries on as default and exits 0, so check
# the login first: a refusal prints "AUTH failed".
login=$(cli PING 2>&1)
[ "$login" = PONG ] || { echo "login as backup failed: $login"; exit 1; }

info=$(cli INFO persistence | tr -d '\r')
echo "before: base $(field aof_base_size) bytes, log $(field aof_current_size) bytes"
# "started", or "scheduled" when a BGSAVE is running: the rewrite then
# starts as soon as it ends. redis-cli exits 0 on an error reply too.
reply=$(cli BGREWRITEAOF 2>&1)
echo "$reply"
case "$reply" in
  *started* | *scheduled* | *"already in progress"*) ;;
  *) exit 1 ;;
esac
waited=0
while [ "$waited" -lt "${COMPACT_TIMEOUT:-60}" ]; do
  info=$(cli INFO persistence | tr -d '\r')
  if [ "$(field aof_rewrite_in_progress)" = 0 ] && [ "$(field aof_rewrite_scheduled)" = 0 ]; then
    status=$(field aof_last_bgrewrite_status)
    echo "after ${waited}s: status $status, base $(field aof_base_size) bytes, log $(field aof_current_size) bytes"
    [ "$status" = ok ] && exit 0
    exit 1
  fi
  sleep 1
  waited=$((waited + 1))
done
echo "the rewrite is still running after ${waited}s"
exit 1
