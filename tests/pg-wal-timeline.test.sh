#!/usr/bin/env bash
# Checks stacks/dbaas/modules/dbaas/files/wal-timeline-backup.sh (CronJob
# pg-wal-timeline-backup) against a fake kubectl: it takes a base backup when
# the cluster's timeline has none (after a failover, or when there is no
# backup at all), and not when the newest completed backup is on the current
# timeline, while another backup is in progress, or in the nightly chain window.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$HERE/stacks/dbaas/modules/dbaas/files/wal-timeline-backup.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0
export PATH="$HERE/tests/pg-wal-timeline:$PATH" FAKE_BACKUPS="$TMP/backups.json" FAKE_CREATED="$TMP/created"

now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
old=$(date -u -d '-2 days' +%Y-%m-%dT%H:%M:%SZ)
b() { # name cluster phase beginWal created stoppedAt
  printf '{"metadata":{"name":"%s","creationTimestamp":"%s"},"spec":{"cluster":{"name":"%s"},"method":"plugin"},"status":{"phase":"%s","beginWal":"%s","stoppedAt":"%s"}}' "$1" "$5" "$2" "$3" "$4" "$6"
}
# case <name> <expect: create|none> <cluster TL> <hour> <items...>
case_() {
  local name=$1 want=$2 tl=$3 hour=$4; shift 4
  local IFS=,
  printf '{"items":[%s]}' "$*" > "$FAKE_BACKUPS"
  rm -f "$FAKE_CREATED"
  out=$(FAKE_TL=$tl NOW_HOUR=$hour bash "$SCRIPT" 2>&1); rc=$?
  if [ $rc -ne 0 ]; then echo "FAIL $name: exit $rc: $out"; FAILS=$((FAILS + 1)); return; fi
  if [ "$want" = create ]; then
    if ! grep -q "kind: Backup" "$FAKE_CREATED" 2>/dev/null; then echo "FAIL $name: no Backup created: $out"; FAILS=$((FAILS + 1)); return; fi
    grep -q "name: pg-cluster-v18-tl$tl-" "$FAKE_CREATED" || { echo "FAIL $name: Backup not named for timeline $tl"; FAILS=$((FAILS + 1)); return; }
    grep -q "method: plugin" "$FAKE_CREATED" || { echo "FAIL $name: not a plugin Backup"; FAILS=$((FAILS + 1)); return; }
  elif [ -e "$FAKE_CREATED" ]; then
    echo "FAIL $name: created a Backup: $out"; FAILS=$((FAILS + 1)); return
  fi
  echo "ok   $name"
}

case_ "no backup at all"            create 21 13
case_ "base on current timeline"    none   21 13 "$(b a pg-cluster-v18 completed 000000150000005900000030 "$old" "$old")"
case_ "newest base on old timeline" create 21 13 "$(b a pg-cluster-v18 completed 000000150000005900000030 "$old" "$old")" "$(b c pg-cluster-v18 completed 000000140000006000000001 "$old" "$now")" 
case_ "newest base on current, older on old timeline" none 21 13 "$(b a pg-cluster-v18 completed 000000140000005900000030 "$old" "$old")" "$(b c pg-cluster-v18 completed 000000150000006000000001 "$old" "$now")"
case_ "failed base does not count"  create 21 13 "$(b a pg-cluster-v18 failed 000000150000005900000030 "$old" "$now")"
case_ "other cluster ignored"       create 21 13 "$(b a other completed 000000150000005900000030 "$old" "$old")"
case_ "backup in progress"          none   22 13 "$(b a pg-cluster-v18 running "" "$now" "")"
case_ "stuck backup older than 12h" create 22 13 "$(b a pg-cluster-v18 started "" "$old" "")"
case_ "nightly chain window"        none   22 1
case_ "hex timeline (0x1A = 26)"    none   26 13 "$(b a pg-cluster-v18 completed 0000001A0000005900000030 "$old" "$old")"

if [ "$FAILS" -ne 0 ]; then echo "$FAILS failed"; exit 1; fi
echo "PASS: wal-timeline-backup"
