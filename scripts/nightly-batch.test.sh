#!/usr/bin/env bash
# Run the controller against named pipes. The batch cannot finish until
# the snapshot starts, and the final pass must wait for the batch.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export NIGHTLY_CHAIN_SOURCE_ONLY=1 NIGHTLY_CHAIN_LOCK_LIB=/dev/null
export NIGHTLY_CHAIN_ROOT=$tmp NIGHTLY_CHAIN_IO=$tmp/io NIGHTLY_CHAIN_DOW=3
export NIGHTLY_CHAIN_DAY=15 NIGHTLY_CHAIN_SYNC=$tmp/send
. "$HERE/nightly-chain.sh"
mkdir -p "$tmp/pvc-data/$(date +%Y-%W)"
week_dir_at_start
mkfifo "$tmp/join"
exec 7<>"$tmp/join"
cat >"$tmp/send" <<'STUB'
#!/usr/bin/env bash
set -eu
test "$OFFSITE_MIRROR_BATCH" = 1
echo batch >>"$NIGHTLY_CHAIN_ROOT/log"
read -r -t 3 _ <"$NIGHTLY_CHAIN_ROOT/join"
echo ack >>"$NIGHTLY_CHAIN_ROOT/log"
exit "${batch_rc:-0}"
STUB
chmod +x "$tmp/send"
systemctl() {
  case "$3" in
    lvm-pvc-snapshot.service) echo snapshot >>"$tmp/log"; echo snapshot >&7 ;;
    offsite-sync-backup.service) echo final >>"$tmp/log" ;;
    nfs-mirror.service) echo mirror >>"$tmp/log"; return "${mirror_rc:-0}" ;;
  esac
  return 0
}
DUMP_LIST_OK=1
DUMP_RESULT[db/pg]=complete
check() {
  local expected=$1 status=$2 rc=0
  : >"$tmp/log"
  METRICS=""
  run_host_steps "${locked_test:-1}" 0 >/dev/null || rc=$?
  test "$rc" = "$status"
  if [ "$expected" = overlap ]; then
    test "$(grep -v snapshot "$tmp/log" | paste -sd,)" = mirror,batch,ack,final
    grep -q '^nightly_chain_step_seconds{step="nfs-mirror"} ' <<<"$METRICS"
  else
    ! grep -q batch "$tmp/log" || exit 1
    grep -qx final "$tmp/log"
  fi
}
echo 'full avg10=0.01 avg60=0.10' >"$tmp/io"
check overlap 0
batch_rc=1 check overlap 1
locked_test=0 check serial 0
mirror_rc=1 check serial 1
NIGHTLY_CHAIN_DOW=7 check serial 0
NIGHTLY_CHAIN_DAY=06 check serial 0
NIGHTLY_CHAIN_OVERLAP=0 check serial 0
DUMP_RESULT[db/pg]=failed
check serial 0
DUMP_RESULT[db/pg]=complete
touch "$tmp/.force-full-sync"
check serial 0
rm "$tmp/.force-full-sync"
# The week's dir made tonight by daily-backup, which now runs alongside the
# dumps, is still a first night of the week: no batch.
WEEK_DIR_AT_START=0
check serial 0
WEEK_DIR_AT_START=1
echo 'full avg10=75.13 avg60=50.10' >"$tmp/io"
check serial 0
echo 'PASS: mirror overlap, join, failure and serial guards'
