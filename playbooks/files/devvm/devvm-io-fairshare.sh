#!/usr/bin/env bash
# Give each active user a bounded share of the disk, and give a lone user all
# of it.
#
# THE PROPERTY THIS EXISTS FOR, in Viktor's words: "whenever nobody is using
# the machine, I can use the entirety of it, and when it's being used, I do not
# interfere with other users". Neither cgroup primitive does that on its own.
#
#   io.weight is work-conserving and would be exactly right, but it is inert
#   unless the device runs BFQ or has a blk-iocost model. BFQ was tried on
#   2026-09-12 and reverted the same day: measured at identical load it was
#   2.5x worse on reads and 13x worse on writes, because slice_idle=8ms
#   serialises a box running dozens of sessions.
#
#   io.max is a hard throttle that works under any scheduler (verified on this
#   box: a 10 MB/s limit held a 28.6 MB/s reader to 9.3 MB/s). But it is a
#   fixed number, so a share sized for four users is still only a quarter at
#   3am on an empty machine.
#
#   io.latency would give protection without the waste, and is NOT COMPILED
#   into this kernel (6.8.0-134): the cgroup exposes io.max and io.weight only.
#
# So the work-conserving half is done here instead of by the kernel: count who
# is actually active, divide the device between them, and lift the cap entirely
# when one user is alone. A timer re-runs it, so the share follows the room.
#
# WHAT COUNTS AS ACTIVE, and why it is not "has processes". Every user on this
# box has dozens of idle tmux sessions holding memory and doing nothing; if
# those counted, nobody would ever be alone. A user is active when they have a
# terminal attached, or when one of their cgroups actually moved bytes in the
# last interval. Both are things a person does, not things a leftover session
# does.
#
# A USER HAS TWO CGROUPS. Their login slice (user.slice/user-<uid>.slice:
# tmux, ssh, terminal agents) and their T3 unit
# (system.slice/system-t3\x2dserve.slice/t3-serve@<user>.service), which holds
# the T3 server, every T3 agent and every command those agents run. Until
# 2026-12-11 only login slices were counted, while the T3 units made 57% of the
# devvm's reads. An active user's share is split evenly between those of their
# cgroups that moved bytes, so working in both places at once still takes one
# share; a user active only through an attached terminal has it on the login
# slice, as before. Their other, quiet cgroup is left uncapped.
#
# A user on the T3 user service (2026-12-27) has one cgroup: their T3 is
# upstream's t3code.service in their own systemd, inside their login slice
# (user-<uid>.slice/user@<uid>.service/app.slice/t3code.service). Its bytes
# are in the slice's io.stat, so the slice is counted and capped once, and
# the T3 unit is not listed again below. devvm-io-guard still moves its agents
# into t3code.service/agents, so the server and its agents stay apart.
set -uo pipefail

# CAPS APPLY ONLY WHILE THE DISK IS SLOW. A share is a fixed number, so on its
# own it throttles a user while the disk has room to spare. On 2026-12-16
# three users counted as active, one only through an attached terminal, and
# wizard's T3 unit sat at 60 reads/s against a 66 cap while the disk was 28%
# busy at 7 ms a read. So the shares are written only when reads took longer
# than SLOW_AWAIT_MS on average over the last interval; otherwise everyone is
# uncapped, as for a lone user. This is the signal devvm-io-guard releases on.
# It does not flap under real contention: the shares add up to the 400 riops
# QEMU cap, above the ~227 the spindle sustains, so a disk that answers fast
# while capped means a cap was the limit, not the disk.
# Cadence lives in devvm-io-fairshare.timer (OnUnitActiveSec), not here.
# The ceiling to divide. These are devvm's QEMU caps (scripts/apply-mbps-caps.sh),
# which are the real limit on what this guest can pull, so dividing them is
# dividing what actually exists rather than a number off a datasheet.
DEVICE_RIOPS="${DEVVM_DEVICE_RIOPS:-400}"
DEVICE_RBPS="${DEVVM_DEVICE_RBPS:-62914560}"   # 60 MB/s
DEVICE_WBPS="${DEVVM_DEVICE_WBPS:-62914560}"   # 60 MB/s
# The rate below which a slice counts as idle rather than working. 68 kB/s is
# a slice ticking over rather than a person doing something.
#
# A RATE, not a byte count, and that is the fix for a real regression. This
# used to be a fixed 40 MB per interval, which encoded the timer period into
# the number: 40 MB over the then-current 10 minutes IS 68 kB/s. When the
# timer went to 2 minutes on 2026-09-13 the same 40 MB silently became a
# 333 kB/s test, five times stricter, and the failure is the wrong way round.
# An idle slice is deliberately left UNCAPPED further down, so a user working
# without an attached terminal was misread as idle and handed the whole
# device, while the person sitting at a keyboard got capped. Deriving the
# floor from the observed period means the timer can be retuned without
# anybody remembering this line exists.
IDLE_FLOOR_RATE_BPS="${DEVVM_IO_IDLE_FLOOR_RATE_BPS:-68000}"
SLOW_AWAIT_MS="${DEVVM_IO_FAIRSHARE_SLOW_AWAIT_MS:-15}"
# Fewer reads than this in an interval is an idle disk, however long they
# took: slow reads with nothing queued come from the host, and capping devvm's
# users cannot speed them up.
MIN_READS="${DEVVM_IO_FAIRSHARE_MIN_READS:-60}"
DISKSTATS="${DEVVM_IO_FAIRSHARE_DISKSTATS:-/proc/diskstats}"
STATE="${DEVVM_IO_FAIRSHARE_STATE:-/run/devvm-io-fairshare.state}"
TEXTFILE_DIR="${DEVVM_TEXTFILE_DIR:-/var/lib/node_exporter/textfile}"
DRY_RUN="${DEVVM_IO_FAIRSHARE_DRY_RUN:-0}"
# Overridable so the division can be tested against a fake tree. The live
# behaviour cannot be exercised on demand: it needs two people working at once,
# and waiting for that to happen is not a test.
CG="${DEVVM_IO_FAIRSHARE_CGROUP_ROOT:-/sys/fs/cgroup/user.slice}"
T3_CG="${DEVVM_IO_FAIRSHARE_T3_ROOT:-/sys/fs/cgroup/system.slice/system-t3\\x2dserve.slice}"
# devvm-io-guard writes a per-slice read ceiling here while the disk is
# saturated, and removes it when the disk recovers. While it exists it wins
# over everything below, including the lone-user "no caps" rule; otherwise
# this timer would lift the guard's clamp within two minutes.
CLAMP_FILE="${DEVVM_IO_GUARD_CLAMP_FILE:-/run/devvm-io-guard/clamp}"
clamp=""
[[ -r "$CLAMP_FILE" ]] && read -r clamp < "$CLAMP_FILE"
[[ "$clamp" =~ ^[1-9][0-9]*$ ]] || clamp=""

# The backing device as io.max names it. dm-0 is what the guest's filesystems
# actually sit on; 8:0 is sda underneath it. Limits are written for the dm
# device because that is where the cgroup accounts the bytes.
DEVNUM="$(lsblk -no MAJ:MIN "$(awk '$2=="/"{print $1}' /proc/mounts | head -1)" 2>/dev/null | head -1 | tr -d ' ')"
[[ -n "$DEVNUM" ]] || exit 0

declare -A prev=()
[[ -r "$STATE" ]] && while read -r k v; do prev["$k"]="$v"; done < "$STATE"

# The period this run is judging, measured rather than assumed, so a missed
# run or a retuned timer changes the floor instead of skewing the verdict.
# Clamped at both ends: a clock jump backwards must not produce a zero floor
# that calls everyone active, and a long gap (the box was off, the timer was
# masked) must not produce one so large that nobody ever is.
now_ts=$(date +%s)
elapsed=$(( now_ts - ${prev[__ts]:-0} ))
(( ${prev[__ts]:-0} == 0 )) && elapsed=120
(( elapsed < 10 )) && elapsed=10
(( elapsed > 1800 )) && elapsed=1800
IDLE_FLOOR_BYTES=$(( IDLE_FLOOR_RATE_BPS * elapsed ))

# Was the disk slow over the interval? Reads completed (field 4) and ms spent
# reading (field 7) of the root device. No earlier sample, or a counter that
# went backwards, gives no verdict, and then the shares apply as they always
# did.
disk_reads=""; disk_read_ms=""
read -r disk_reads disk_read_ms < <(awk -v ma="${DEVNUM%%:*}" -v mi="${DEVNUM##*:}" \
  '$1==ma && $2==mi {print $4, $7; exit}' "$DISKSTATS" 2>/dev/null)
slow=1; await_ms=""
if [[ "$disk_reads" =~ ^[0-9]+$ && "$disk_read_ms" =~ ^[0-9]+$ \
      && "${prev[__disk_reads]:-}" =~ ^[0-9]+$ && "${prev[__disk_read_ms]:-}" =~ ^[0-9]+$ ]]; then
  dr=$(( disk_reads - prev[__disk_reads] )); dms=$(( disk_read_ms - prev[__disk_read_ms] ))
  if (( dr >= 0 && dms >= 0 )); then
    (( dr > 0 )) && await_ms=$(( dms / dr ))
    if (( dr < MIN_READS || dms <= SLOW_AWAIT_MS * dr )); then slow=0; fi
  fi
fi

# Every cgroup holding a user's work, as "<label> <user> <dir>": the label is
# what the state file and the dry-run output call it. A uid with no account
# gets "#<uid>" as its user, so it is still counted on its own.
entries=()
for d in "$CG"/user-*.slice; do
  [[ -d "$d" ]] || continue
  uid="${d##*/user-}"; uid="${uid%.slice}"
  [[ "$uid" -ge 1000 ]] 2>/dev/null || continue
  user="$(id -nu "$uid" 2>/dev/null)" || user="#$uid"
  entries+=("user-$uid $user $d")
done
for d in "$T3_CG"/t3-serve@*.service; do
  [[ -d "$d" ]] || continue
  user="${d##*/t3-serve@}"; user="${user%.service}"
  entries+=("t3-serve@$user $user $d")
done

declare -A user_active=() moving=()
users=(); : > "$STATE.tmp"
echo "__ts $now_ts" >> "$STATE.tmp"
[[ -n "$disk_reads" ]] && printf '__disk_reads %s\n__disk_read_ms %s\n' "$disk_reads" "$disk_read_ms" >> "$STATE.tmp"
for e in "${entries[@]}"; do
  read -r label user d <<<"$e"
  bytes=$(awk -v dn="$DEVNUM" '$1==dn{for(i=1;i<=NF;i++){if($i~/^rbytes=/) r=substr($i,8); if($i~/^wbytes=/) w=substr($i,8)}} END{print (r+w)+0}' "$d/io.stat" 2>/dev/null)
  bytes=${bytes:-0}
  echo "$label $bytes" >> "$STATE.tmp"
  delta=$(( bytes - ${prev[$label]:-$bytes} ))
  (( delta < 0 )) && delta=0
  if [[ -z "${user_active[$user]+x}" ]]; then
    users+=("$user"); user_active[$user]=0
    [[ "$user" != "#"* ]] && runuser -u "$user" -- tmux list-sessions -F '#{session_attached}' 2>/dev/null | grep -q '^[1-9]' && user_active[$user]=1
  fi
  if (( delta > IDLE_FLOOR_BYTES )); then moving[$label]=1; user_active[$user]=1; fi
done
mv -f "$STATE.tmp" "$STATE" 2>/dev/null

n=0
for user in "${users[@]}"; do (( user_active[$user] == 1 )) && n=$(( n + 1 )); done
apply() { # label, dir, value
  local f="$2/io.max"
  # A delegated T3 unit runs the T3 server in <unit>/server and its agents in
  # <unit>/agents (devvm-io-guard moves them there). Only the agents are
  # capped, so agent builds cannot starve the server's own reads.
  [[ -d "$2/server" && -d "$2/agents" ]] && f="$2/agents/io.max"
  [[ -w "$f" ]] || return 0
  if [[ "$DRY_RUN" == "1" ]]; then echo "  would set $1 io.max: $3 ($f)"; return 0; fi
  echo "$DEVNUM $3" > "$f" 2>/dev/null || true
}

# A lone user, or nobody, gets the whole device. This is the half io.max cannot
# do by itself and the reason this script exists.
# The riops value for an otherwise uncapped cgroup: max, unless the guard is
# clamping.
free_riops="${clamp:-max}"
if (( n <= 1 || slow == 0 )); then
  for e in "${entries[@]}"; do
    read -r label user d <<<"$e"
    apply "$label" "$d" "riops=$free_riops rbps=max wbps=max"
  done
  if (( n <= 1 )); then
    msg="io fairshare: ${n} active, no caps (whole device available)"
  else
    msg="io fairshare: ${n} active, reads took ${await_ms:-0} ms, no caps (disk not slow)"
  fi
  share_riops=0
else
  share_riops=$(( DEVICE_RIOPS / n )); share_rbps=$(( DEVICE_RBPS / n )); share_wbps=$(( DEVICE_WBPS / n ))
  for user in "${users[@]}"; do
    (( user_active[$user] == 1 )) || continue
    # The user's cgroups that carry the share: those that moved bytes, or the
    # login slice alone when an attached terminal is all that made them active.
    capped=()
    for e in "${entries[@]}"; do
      read -r label u d <<<"$e"
      [[ "$u" == "$user" && -n "${moving[$label]:-}" ]] && capped+=("$label")
    done
    if (( ${#capped[@]} == 0 )); then
      for e in "${entries[@]}"; do
        read -r label u d <<<"$e"
        [[ "$u" == "$user" && "$label" == user-* ]] && capped+=("$label")
      done
    fi
    k=${#capped[@]}; (( k < 1 )) && k=1
    r=$(( share_riops / k )); [[ -n "$clamp" ]] && (( clamp < r )) && r=$clamp
    for e in "${entries[@]}"; do
      read -r label u d <<<"$e"
      [[ "$u" == "$user" ]] || continue
      if [[ " ${capped[*]} " == *" $label "* ]]; then
        apply "$label" "$d" "riops=$r rbps=$(( share_rbps / k )) wbps=$(( share_wbps / k ))"
      else
        apply "$label" "$d" "riops=$free_riops rbps=max wbps=max"
      fi
    done
  done
  # An idle user is not competing, so capping them buys nothing and would only
  # make their next keystroke slow. They are lifted the moment they act.
  for e in "${entries[@]}"; do
    read -r label user d <<<"$e"
    (( user_active[$user] == 1 )) || apply "$label" "$d" "riops=$free_riops rbps=max wbps=max"
  done
  [[ -n "$clamp" ]] && (( clamp < share_riops )) && share_riops=$clamp
  msg="io fairshare: ${n} active, ${share_riops} riops + $(( share_rbps / 1048576 )) MB/s each"
fi
[[ -n "$clamp" ]] && { msg="$msg; devvm-io-guard clamp ${clamp} riops per user"; (( share_riops == 0 )) && share_riops=$clamp; }
echo "$msg"

if [[ -n "$TEXTFILE_DIR" && -d "$TEXTFILE_DIR" && "$DRY_RUN" != "1" ]]; then
  t="$TEXTFILE_DIR/devvm_io_fairshare.prom"
  {
    echo "# HELP devvm_io_active_users Users counted as competing for the disk this interval."
    echo "# TYPE devvm_io_active_users gauge"
    echo "devvm_io_active_users $n"
    echo "# HELP devvm_io_share_riops Read IOPS each active user is currently allowed, including a devvm-io-guard clamp; 0 means uncapped."
    echo "# TYPE devvm_io_share_riops gauge"
    echo "devvm_io_share_riops $share_riops"
    if [[ -n "$await_ms" ]]; then
      echo "# HELP devvm_io_fairshare_read_await_ms Average read time on the devvm disk over the last interval; the shares apply above ${SLOW_AWAIT_MS}."
      echo "# TYPE devvm_io_fairshare_read_await_ms gauge"
      echo "devvm_io_fairshare_read_await_ms $await_ms"
    fi
    echo "# HELP devvm_io_fairshare_last_run_timestamp_seconds When this last completed."
    echo "# TYPE devvm_io_fairshare_last_run_timestamp_seconds gauge"
    echo "devvm_io_fairshare_last_run_timestamp_seconds $(date +%s)"
  } > "$t.tmp" 2>/dev/null && mv -f "$t.tmp" "$t" || rm -f "$t.tmp"
fi
