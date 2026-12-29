#!/usr/bin/env bash
# Tests for devvm-iocost: it must find the whole disk under / through device
# mapper and a partition (dm-0 -> sda3 -> sda), write the cost model and the
# latency target for that disk's major:minor, and turn iocost off on stop.
set -uo pipefail
SCRIPT="$(cd "$(dirname "$0")" && pwd)/devvm-iocost"
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL %s\n     %s\n' "$1" "$2"; fail=$((fail+1)); }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

mksys() { # root: dm-0 on sda3 on sda (8:0)
  local s="$1/sys"
  mkdir -p "$s/block/sda/sda3" "$s/block/dm-0/slaves" "$s/class/block" "$1/cg"
  echo 8:0 > "$s/block/sda/dev"; echo 3 > "$s/block/sda/sda3/partition"
  ln -s ../../block/sda/sda3 "$s/class/block/sda3"
  ln -s ../../block/sda "$s/class/block/sda"
  ln -s ../../block/dm-0 "$s/class/block/dm-0"
  ln -s ../../../class/block/sda3 "$s/block/dm-0/slaves/sda3"
  : > "$1/cg/io.cost.model"; : > "$1/cg/io.cost.qos"
}
run() { DEVVM_IOCOST_SYSFS="$1/sys" DEVVM_IOCOST_CGROUP="$1/cg" DEVVM_IOCOST_ROOT_DEV="$2" sh "$SCRIPT" "$3"; }

mksys "$tmp/a"
run "$tmp/a" dm-0 start >/dev/null 2>&1; rc=$?
[ $rc -eq 0 ] && ok "start exits 0" || bad "start exits 0" "rc=$rc"
m=$(cat "$tmp/a/cg/io.cost.model"); q=$(cat "$tmp/a/cg/io.cost.qos")
[ "$m" = "8:0 ctrl=auto" ] && ok "start writes the auto cost model for 8:0" || bad "start writes the auto cost model for 8:0" "model: $m"
[ "$q" = "8:0 enable=1 ctrl=user rpct=95.00 rlat=100000 wpct=95.00 wlat=200000 min=50.00 max=100.00" ] \
  && ok "start writes the latency target for 8:0" || bad "start writes the latency target for 8:0" "qos: $q"

run "$tmp/a" dm-0 stop >/dev/null 2>&1
q=$(cat "$tmp/a/cg/io.cost.qos")
[ "$q" = "8:0 enable=0" ] && ok "stop turns iocost off" || bad "stop turns iocost off" "qos: $q"

mksys "$tmp/b"
run "$tmp/b" sda start >/dev/null 2>&1
[ "$(cat "$tmp/b/cg/io.cost.qos" | cut -d' ' -f1-2)" = "8:0 enable=1" ] && ok "a plain whole disk resolves to itself" || bad "a plain whole disk resolves to itself" "$(cat "$tmp/b/cg/io.cost.qos")"

mksys "$tmp/c"
run "$tmp/c" nvme9n9 start >/dev/null 2>&1; rc=$?
[ $rc -ne 0 ] && [ ! -s "$tmp/c/cg/io.cost.qos" ] && ok "an unknown root device writes nothing and fails" || bad "an unknown root device writes nothing and fails" "rc=$rc qos=$(cat "$tmp/c/cg/io.cost.qos")"

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
