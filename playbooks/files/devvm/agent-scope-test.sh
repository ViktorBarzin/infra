#!/usr/bin/env bash
# Tests for agent-scope: one systemd scope per agent conversation.
#
# A conversation's commands must share one long-lived scope, so the page cache
# they read stays charged to a live cgroup and a re-read after eviction counts
# as a refault (docs/research/2026-12-27-devvm-disk/reads.md, section 3). The
# fakes stand in for the user manager: a unit exists while a file of its name
# does, systemd-run --unit creates it, busctl AttachProcessesToUnit joins it.
set -uo pipefail
SUT="$(cd "$(dirname "$0")" && pwd)/agent-scope"
T="$(mktemp -d)"; trap 'kill "$AGENT" 2>/dev/null; rm -rf "$T"' EXIT
fails=0 runs=0
check() { runs=$((runs+1)); if [[ "$1" == "$2" ]]; then echo "  ok   $3"; else echo "  FAIL $3"; echo "       want: $2"; echo "       got:  $1"; fails=$((fails+1)); fi; }

mkdir -p "$T/bin" "$T/run" "$T/units"
cat > "$T/bin/systemd-run" <<'SR'
#!/bin/bash
unit=""; props=()
while [[ "$1" != "--" ]]; do
  case "$1" in --unit=*) unit="${1#--unit=}" ;; -p) shift; props+=("$1") ;; esac
  shift
done
shift
if [[ -n "$unit" ]]; then
  sleep 0.3   # the window in which a second creator would collide
  if [[ -e "$UNITS/$unit" ]]; then echo "Unit $unit already exists." >&2; exit 1; fi
  : > "$UNITS/$unit"
  echo "create $unit ${props[*]}" >> "$LOG"
else
  echo "own ${props[*]}" >> "$LOG"
fi
exec "$@"
SR
cat > "$T/bin/busctl" <<'BC'
#!/bin/bash
unit="${@: -4:1}" pid="${@: -1}"
[[ -e "$UNITS/$unit" && ! -e "$UNITS/$unit.nojoin" ]] || exit 1
echo "join $unit $pid" >> "$LOG"
BC
cat > "$T/bin/systemctl" <<'SC'
#!/bin/bash
[[ -e "$UNITS/${@: -1}" ]] && echo loaded || echo not-found
SC
cat > "$T/bin/tail" <<'TL'
#!/bin/bash
echo "holder $*" >> "$LOG"
TL
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" XDG_RUNTIME_DIR="$T/run" UNITS="$T/units" LOG="$T/log"
sleep 300 & AGENT=$!
reset() { rm -f "$T/units/"* "$LOG"; : > "$LOG"; }

echo "== a conversation's commands share one scope =="
reset
out="$("$SUT" claude-s1 "$AGENT" sh -c 'echo first')"
check "$out" "first" "the first command runs"
check "$(grep -c '^create claude-s1.scope IOWeight=50 Delegate=yes$' "$LOG")" "1" "it creates claude-s1.scope with IOWeight=50, joinable (Delegate=yes)"
sleep 0.2   # setsid -f returns before the holder writes
check "$(grep '^holder' "$LOG")" "holder --pid=$AGENT -s 60 -f /dev/null" "a holder keeps the scope until the agent exits"
out="$("$SUT" claude-s1 "$AGENT" sh -c 'echo second; exit 7')"
st=$?
check "$out" "second" "the second command runs"
check "$st" "7" "its exit status comes back"
check "$(grep -c '^join claude-s1.scope ' "$LOG") $(grep -c '^create' "$LOG")" "1 1" "it joins the same scope and creates nothing"

echo "== parallel first commands create the scope once =="
reset
pids=()
for i in 1 2 3 4; do "$SUT" claude-par "$AGENT" sh -c "echo ran$i" > "$T/par$i" 2>&1 & pids+=($!); done
wait "${pids[@]}"
check "$(cat "$T"/par1 "$T"/par2 "$T"/par3 "$T"/par4 | sort | tr '\n' ' ')" "ran1 ran2 ran3 ran4 " "all four ran"
check "$(grep -c '^create' "$LOG") $(grep -c '^join' "$LOG")" "1 3" "one created claude-par.scope, three joined it"

echo "== a command never keeps the lock =="
reset
out="$("$SUT" claude-lk "$AGENT" sh -c '[ -e /proc/$$/fd/9 ] && echo held || echo free')"
check "$out" "free" "the creating command"
out="$("$SUT" claude-lk "$AGENT" sh -c '[ -e /proc/$$/fd/9 ] && echo held || echo free')"
check "$out" "free" "a joining command"

echo "== conversations do not share =="
reset
"$SUT" claude-a "$AGENT" true; "$SUT" claude-b "$AGENT" true
check "$(grep '^create' "$LOG" | cut -d' ' -f2 | tr '\n' ' ')" "claude-a.scope claude-b.scope " "two sessions, two scopes"

echo "== without a usable name, a command gets a scope of its own =="
for name in "" "../x" "a/b" "-p" "a.b"; do
  reset
  out="$("$SUT" "$name" "$AGENT" echo ok)"
  check "$out $(cat "$LOG")" "ok own IOWeight=50" "name '$name'"
done

echo "== a scope that exists but cannot be joined: a scope of its own =="
reset
: > "$T/units/claude-st.scope"; : > "$T/units/claude-st.scope.nojoin"
out="$("$SUT" claude-st "$AGENT" echo ok)"
check "$out $(cat "$LOG")" "ok own IOWeight=50" "the command still runs, in its own scope"

echo
(( fails == 0 )) && echo "all $runs passed" || { echo "$fails/$runs FAILED"; exit 1; }
