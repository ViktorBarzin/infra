#!/usr/bin/env bash
# Tests for the idle/active classification in devvm-io-fairshare.sh.
#
# The classification is the whole decision this script makes, and it is the
# part that broke silently: the idle floor was a fixed 40 MB chosen for a
# 10-minute timer, and when the timer went to 2 minutes the same number became
# a 5x stricter rate test. A user working without an attached terminal then
# reads as idle, and an idle user is deliberately left UNCAPPED, so the
# regression handed the whole device to exactly the person it should throttle.
set -uo pipefail
SCRIPT="$(dirname "$0")/devvm-io-fairshare.sh"
pass=0; fail=0
ok()   { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  FAIL %s\n     %s\n' "$1" "$2"; fail=$((fail+1)); }

# A fake cgroup tree. Only io.stat and io.max are read, and io.max must be
# writable for apply() to do anything.
mktree() { # root, devnum, uid:bytes...
  local root="$1" dn="$2"; shift 2
  for spec in "$@"; do
    local uid="${spec%%:*}" bytes="${spec##*:}"
    mkdir -p "$root/user-$uid.slice"
    printf '%s rbytes=%s wbytes=0 rios=1 wios=0 dbytes=0 dios=0\n' "$dn" "$bytes" \
      > "$root/user-$uid.slice/io.stat"
    : > "$root/user-$uid.slice/io.max"
  done
}

# A fake T3 slice: one t3-serve@<user>.service per user:bytes.
mkt3() { # root, devnum, user:bytes...
  local root="$1" dn="$2"; shift 2
  for spec in "$@"; do
    local user="${spec%%:*}" bytes="${spec##*:}"
    mkdir -p "$root/t3-serve@$user.service"
    printf '%s rbytes=%s wbytes=0 rios=1 wios=0 dbytes=0 dios=0\n' "$dn" "$bytes" \
      > "$root/t3-serve@$user.service/io.stat"
    : > "$root/t3-serve@$user.service/io.max"
  done
}

run() { # root, state, [clamp file], [t3 root], [diskstats] -> stdout
  local root="$1" state="$2" clamp="${3:-/nonexistent}" t3="${4:-/nonexistent}"
  local disk="${5:-/nonexistent}"
  DEVVM_IO_FAIRSHARE_DISKSTATS="$disk" \
  DEVVM_IO_GUARD_CLAMP_FILE="$clamp" \
  DEVVM_IO_FAIRSHARE_CGROUP_ROOT="$root" \
  DEVVM_IO_FAIRSHARE_T3_ROOT="$t3" \
  DEVVM_IO_FAIRSHARE_STATE="$state" \
  DEVVM_IO_FAIRSHARE_DRY_RUN=1 \
  DEVVM_TEXTFILE_DIR="" \
  bash "$SCRIPT" 2>/dev/null
}

# A fake /proc/diskstats line for the root device: cumulative reads completed
# (field 4) and milliseconds spent reading (field 7).
mkdisk() { # file, reads, read ms
  printf '%s %s dm-0 %s 0 0 %s 0 0 0 0 0 0 0\n' "${DN%%:*}" "${DN##*:}" "$2" "$3" > "$1"
}

DN="$(lsblk -no MAJ:MIN "$(awk '$2=="/"{print $1}' /proc/mounts | head -1)" 2>/dev/null | head -1 | tr -d ' ')"
[[ -n "$DN" ]] || { echo "cannot resolve the root device number"; exit 1; }

# --- a user moving 133 kB/s over a 2-minute period is WORKING --------------
# 16 MB in 120s. Under the old fixed 40 MB floor this read as idle and the
# slice was uncapped; the floor is meant to sit at 68 kB/s.
T=$(mktemp -d); S="$T/state"
mktree "$T/cg" "$DN" 1000:0 1002:0
run "$T/cg" "$S" >/dev/null
# rewind the recorded timestamp so the next run sees a 120s period
sed -i 's/^__ts .*/__ts '"$(( $(date +%s) - 120 ))"'/' "$S" 2>/dev/null
mktree "$T/cg" "$DN" 1000:$((16 * 1024 * 1024)) 1002:$((16 * 1024 * 1024))
out="$(run "$T/cg" "$S")"
if grep -q '2 active' <<<"$out"; then
  ok "16 MB over 120s counts both users as working"
else
  bad "16 MB over 120s counts both users as working" "got: $(tr '\n' '|' <<<"$out")"
fi

# --- a genuinely quiet user is still idle ----------------------------------
T2=$(mktemp -d); S2="$T2/state"
mktree "$T2/cg" "$DN" 1000:0 1002:0
run "$T2/cg" "$S2" >/dev/null
sed -i 's/^__ts .*/__ts '"$(( $(date +%s) - 120 ))"'/' "$S2" 2>/dev/null
# 1 MB in 120s is 8.7 kB/s, well under the 68 kB/s line
mktree "$T2/cg" "$DN" 1000:$((1024 * 1024)) 1002:$((1024 * 1024))
out2="$(run "$T2/cg" "$S2")"
if grep -q '0 active' <<<"$out2"; then
  ok "1 MB over 120s leaves both users idle"
else
  bad "1 MB over 120s leaves both users idle" "got: $(tr '\n' '|' <<<"$out2")"
fi

# --- the floor tracks the period, not a hardcoded interval ------------------
# The same 16 MB spread over 10 minutes is 27 kB/s and IS idle. This is the
# property that makes the timer safe to retune without editing the floor.
T3=$(mktemp -d); S3="$T3/state"
mktree "$T3/cg" "$DN" 1000:0 1002:0
run "$T3/cg" "$S3" >/dev/null
sed -i 's/^__ts .*/__ts '"$(( $(date +%s) - 600 ))"'/' "$S3" 2>/dev/null
mktree "$T3/cg" "$DN" 1000:$((16 * 1024 * 1024)) 1002:$((16 * 1024 * 1024))
out3="$(run "$T3/cg" "$S3")"
if grep -q '0 active' <<<"$out3"; then
  ok "the same 16 MB over 600s is idle, so the floor follows the period"
else
  bad "the same 16 MB over 600s is idle, so the floor follows the period" "got: $(tr '\n' '|' <<<"$out3")"
fi

# --- devvm-io-guard's clamp survives the fairshare timer --------------------
# While the disk is saturated the guard writes a per-slice read ceiling to its
# clamp file. A lone user is normally uncapped here, which would undo the
# clamp within two minutes, so the clamp has to win even when n <= 1.
T4=$(mktemp -d); S4="$T4/state"; C4="$T4/clamp"
echo 50 > "$C4"
mktree "$T4/cg" "$DN" 1000:0
out4="$(run "$T4/cg" "$S4" "$C4")"
if grep -q 'would set user-1000 io.max: riops=50 rbps=max wbps=max' <<<"$out4"; then
  ok "a lone user is held to the guard's clamp"
else
  bad "a lone user is held to the guard's clamp" "got: $(tr '\n' '|' <<<"$out4")"
fi

# Two working users: each gets the lower of their share (200) and the clamp.
T5=$(mktemp -d); S5="$T5/state"; C5="$T5/clamp"
echo 50 > "$C5"
mktree "$T5/cg" "$DN" 1000:0 1002:0
run "$T5/cg" "$S5" "$C5" >/dev/null
sed -i 's/^__ts .*/__ts '"$(( $(date +%s) - 120 ))"'/' "$S5" 2>/dev/null
mktree "$T5/cg" "$DN" 1000:$((16 * 1024 * 1024)) 1002:$((16 * 1024 * 1024))
out5="$(run "$T5/cg" "$S5" "$C5")"
if [[ "$(grep -c 'io.max: riops=50 rbps=31457280 wbps=31457280' <<<"$out5")" == 2 ]]; then
  ok "two working users each get min(share, clamp)"
else
  bad "two working users each get min(share, clamp)" "got: $(tr '\n' '|' <<<"$out5")"
fi

# A clamp above the share changes nothing, and no clamp file means no clamp.
echo 1000 > "$C5"
sed -i 's/^__ts .*/__ts '"$(( $(date +%s) - 120 ))"'/' "$S5" 2>/dev/null
mktree "$T5/cg" "$DN" 1000:$((32 * 1024 * 1024)) 1002:$((32 * 1024 * 1024))
out6="$(run "$T5/cg" "$S5" "$C5")"
if [[ "$(grep -c 'io.max: riops=200 ' <<<"$out6")" == 2 ]]; then
  ok "a clamp looser than the share leaves the share alone"
else
  bad "a clamp looser than the share leaves the share alone" "got: $(tr '\n' '|' <<<"$out6")"
fi
out7="$(run "$T4/cg" "$S4")"
if grep -q 'would set user-1000 io.max: riops=max rbps=max wbps=max' <<<"$out7"; then
  ok "without a clamp file a lone user is uncapped, as before"
else
  bad "without a clamp file a lone user is uncapped, as before" "got: $(tr '\n' '|' <<<"$out7")"
fi

# --- T3 agents count as their user's work ---------------------------------
# T3 runs every agent of a user, and every command those agents run, in
# system.slice/system-t3\x2dserve.slice/t3-serve@<user>.service, outside the
# user's login slice. On 2026-12-11 that unit made 57% of the devvm's reads
# while this timer saw only login slices. ME is the user running the test, so
# the unit name resolves to a real uid; uid 64000 has no account.
ME_UID="$(id -u)"; ME="$(id -nu)"
if (( ME_UID < 1000 )); then
  echo "  skip T3 cases: run as a uid >= 1000"
else
  # ME works only through T3, the other user in a terminal: two active users,
  # ME's T3 unit takes ME's share and ME's quiet login slice stays uncapped.
  T6=$(mktemp -d); S6="$T6/state"
  mktree "$T6/cg" "$DN" "$ME_UID:0" 64000:0
  mkt3 "$T6/t3" "$DN" "$ME:0"
  run "$T6/cg" "$S6" /nonexistent "$T6/t3" >/dev/null
  sed -i 's/^__ts .*/__ts '"$(( $(date +%s) - 120 ))"'/' "$S6" 2>/dev/null
  mktree "$T6/cg" "$DN" "$ME_UID:0" 64000:$((16 * 1024 * 1024))
  mkt3 "$T6/t3" "$DN" "$ME:$((16 * 1024 * 1024))"
  out8="$(run "$T6/cg" "$S6" /nonexistent "$T6/t3")"
  if grep -q '2 active' <<<"$out8" \
     && grep -q "would set t3-serve@$ME io.max: riops=200 rbps=31457280 wbps=31457280" <<<"$out8" \
     && grep -q "would set user-$ME_UID io.max: riops=max rbps=max wbps=max" <<<"$out8"; then
    ok "a user working through T3 is active and their T3 unit takes the share"
  else
    bad "a user working through T3 is active and their T3 unit takes the share" "got: $(tr '\n' '|' <<<"$out8")"
  fi

  # ME works in a terminal and through T3 at once: the share is split between
  # the two, so ME still takes no more than one user's share.
  sed -i 's/^__ts .*/__ts '"$(( $(date +%s) - 120 ))"'/' "$S6" 2>/dev/null
  mktree "$T6/cg" "$DN" "$ME_UID:$((16 * 1024 * 1024))" 64000:$((32 * 1024 * 1024))
  mkt3 "$T6/t3" "$DN" "$ME:$((32 * 1024 * 1024))"
  out9="$(run "$T6/cg" "$S6" /nonexistent "$T6/t3")"
  if grep -q "would set t3-serve@$ME io.max: riops=100 rbps=15728640 wbps=15728640" <<<"$out9" \
     && grep -q "would set user-$ME_UID io.max: riops=100 rbps=15728640 wbps=15728640" <<<"$out9" \
     && grep -q "would set user-64000 io.max: riops=200 rbps=31457280 wbps=31457280" <<<"$out9"; then
    ok "a user active in a terminal and in T3 splits one share between them"
  else
    bad "a user active in a terminal and in T3 splits one share between them" "got: $(tr '\n' '|' <<<"$out9")"
  fi

  # The guard's clamp holds a lone T3 user too.
  T7=$(mktemp -d); S7="$T7/state"; C7="$T7/clamp"
  echo 50 > "$C7"
  mkt3 "$T7/t3" "$DN" "$ME:0"
  mkdir -p "$T7/cg"
  out10="$(run "$T7/cg" "$S7" "$C7" "$T7/t3")"
  if grep -q "would set t3-serve@$ME io.max: riops=50 rbps=max wbps=max" <<<"$out10"; then
    ok "a lone T3 user is held to the guard's clamp"
  else
    bad "a lone T3 user is held to the guard's clamp" "got: $(tr '\n' '|' <<<"$out10")"
  fi

  # A delegated T3 unit keeps the T3 server in <unit>/server and the agents
  # in <unit>/agents. Only the agents take the share, so agent builds cannot
  # starve the server's own reads (2026-12-16).
  T9=$(mktemp -d); S9="$T9/state"
  mktree "$T9/cg" "$DN" "$ME_UID:0" 64000:0
  mkt3 "$T9/t3" "$DN" "$ME:0"
  mkdir -p "$T9/t3/t3-serve@$ME.service/server" "$T9/t3/t3-serve@$ME.service/agents"
  : > "$T9/t3/t3-serve@$ME.service/agents/io.max"
  run "$T9/cg" "$S9" /nonexistent "$T9/t3" >/dev/null
  sed -i 's/^__ts .*/__ts '"$(( $(date +%s) - 120 ))"'/' "$S9" 2>/dev/null
  mktree "$T9/cg" "$DN" "$ME_UID:0" 64000:$((16 * 1024 * 1024))
  mkt3 "$T9/t3" "$DN" "$ME:$((16 * 1024 * 1024))"
  DRY_OUT="$(run "$T9/cg" "$S9" /nonexistent "$T9/t3")"
  if grep -q "would set t3-serve@$ME io.max: riops=200" <<<"$DRY_OUT" \
     && grep -q "t3-serve@$ME.service/agents/io.max" <<<"$DRY_OUT"; then
    ok "a split T3 unit takes the share on its agents group"
  else
    bad "a split T3 unit takes the share on its agents group" "got: $(tr '\n' '|' <<<"$DRY_OUT")"
  fi
  rm -rf "$T6" "$T7" "$T9"
fi

# --- caps apply only while the disk is slow --------------------------------
# A share is a fixed number, so it throttles a user even when the disk is idle.
# On 2026-12-16 three users counted as active, emo only through an attached
# terminal, and wizard's T3 unit sat at 60 reads/s against a 66 cap while the
# disk was 28% busy at 7 ms a read. The caps now apply only when reads took
# longer than 15 ms on average over the last interval.
T8=$(mktemp -d); S8="$T8/state"; D8="$T8/diskstats"
mktree "$T8/cg" "$DN" 1000:0 1002:0
mkdisk "$D8" 1000 10000
run "$T8/cg" "$S8" /nonexistent /nonexistent "$D8" >/dev/null
sed -i 's/^__ts .*/__ts '"$(( $(date +%s) - 120 ))"'/' "$S8" 2>/dev/null
mktree "$T8/cg" "$DN" 1000:$((16 * 1024 * 1024)) 1002:$((16 * 1024 * 1024))
mkdisk "$D8" 2000 18000                     # 1000 reads at 8 ms
out11="$(run "$T8/cg" "$S8" /nonexistent /nonexistent "$D8")"
if grep -q '2 active' <<<"$out11" && grep -q 'reads took 8 ms' <<<"$out11" \
   && [[ "$(grep -c 'io.max: riops=max rbps=max wbps=max' <<<"$out11")" == 2 ]]; then
  ok "two working users stay uncapped while the disk answers in 8 ms"
else
  bad "two working users stay uncapped while the disk answers in 8 ms" "got: $(tr '\n' '|' <<<"$out11")"
fi

sed -i 's/^__ts .*/__ts '"$(( $(date +%s) - 120 ))"'/' "$S8" 2>/dev/null
mktree "$T8/cg" "$DN" 1000:$((32 * 1024 * 1024)) 1002:$((32 * 1024 * 1024))
mkdisk "$D8" 3000 48000                     # 1000 reads at 30 ms
out12="$(run "$T8/cg" "$S8" /nonexistent /nonexistent "$D8")"
if [[ "$(grep -c 'io.max: riops=200 rbps=31457280 wbps=31457280' <<<"$out12")" == 2 ]]; then
  ok "the shares apply when reads take 30 ms"
else
  bad "the shares apply when reads take 30 ms" "got: $(tr '\n' '|' <<<"$out12")"
fi

# A disk that served only a handful of reads is not contended, whatever they
# cost: slow reads with nothing queued come from the host, and capping devvm's
# users cannot speed them up.
sed -i 's/^__ts .*/__ts '"$(( $(date +%s) - 120 ))"'/' "$S8" 2>/dev/null
mktree "$T8/cg" "$DN" 1000:$((48 * 1024 * 1024)) 1002:$((48 * 1024 * 1024))
mkdisk "$D8" 3010 49000                     # 10 reads at 100 ms
out13="$(run "$T8/cg" "$S8" /nonexistent /nonexistent "$D8")"
if [[ "$(grep -c 'io.max: riops=max rbps=max wbps=max' <<<"$out13")" == 2 ]]; then
  ok "ten slow reads in an interval leave the users uncapped"
else
  bad "ten slow reads in an interval leave the users uncapped" "got: $(tr '\n' '|' <<<"$out13")"
fi

# The guard's clamp still wins over a fast disk.
C8="$T8/clamp"; echo 50 > "$C8"
sed -i 's/^__ts .*/__ts '"$(( $(date +%s) - 120 ))"'/' "$S8" 2>/dev/null
mktree "$T8/cg" "$DN" 1000:$((64 * 1024 * 1024)) 1002:$((64 * 1024 * 1024))
mkdisk "$D8" 4010 57000                     # 1000 reads at 8 ms
out14="$(run "$T8/cg" "$S8" "$C8" /nonexistent "$D8")"
if [[ "$(grep -c 'io.max: riops=50 rbps=max wbps=max' <<<"$out14")" == 2 ]]; then
  ok "a fast disk does not lift the guard's clamp"
else
  bad "a fast disk does not lift the guard's clamp" "got: $(tr '\n' '|' <<<"$out14")"
fi
rm -rf "$T8"

rm -rf "$T" "$T2" "$T3" "$T4" "$T5"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
