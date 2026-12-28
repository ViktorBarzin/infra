#!/usr/bin/env bash
# Pure-bash tests for the T3 maintenance lock (take_update_lock in
# t3-watchdog.sh). No root, no bats, no Docker.
#
# A person who stops or moves a user's T3 holds /run/t3-autoupdate.lock
# (docs/runbooks/devvm-t3-data.md). The watchdog must then skip its whole
# sweep: it neither counts the stopped server as a wedge nor restarts it.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"   # repo root (tests/ is one level down)
TMP="$(mktemp -d)"
holder=""
trap '[ -n "$holder" ] && kill "$holder" 2>/dev/null; rm -rf "$TMP"' EXIT

export T3_USER_SERVICE_LIB="$HERE/scripts/t3-user-service.sh"
export T3_UPDATE_LOCK="$TMP/t3-autoupdate.lock" T3_WD_STATE_DIR="$TMP/wd"

# Stub every command that would touch the real box. Each one records its call, so
# "nothing happened" is a checkable empty file rather than an assumption.
mkdir -p "$TMP/bin"
for c in logger systemctl t3 curl runuser sqlite3; do
  printf '#!/bin/sh\necho "%s $*" >>"%s/calls"\n' "$c" "$TMP" >"$TMP/bin/$c"; chmod +x "$TMP/bin/$c"
done
export PATH="$TMP/bin:$PATH"
: >"$TMP/calls"
calls_except_logger() { grep -v '^logger ' "$TMP/calls" || true; }

pass=0; fail=0
ok()   { if "$@"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $*"; fi; }
notok(){ if "$@"; then fail=$((fail+1)); echo "FAIL (expected non-zero): $*"; else pass=$((pass+1)); fi; }
eq()   { if [ "$1" = "$2" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: got '$1' want '$2' ($3)"; fi; }
has()  { case "$1" in *"$2"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL: output lacks '$2' ($3): $1";; esac; }

WD="$HERE/scripts/t3-watchdog.sh"

# --- free lock: taken at once ---
ok   bash -c ". '$WD'; take_update_lock"

# --- hold the lock from another process, as a person doing maintenance would ---
mkfifo "$TMP/ready" "$TMP/release"
( flock 9; echo held >"$TMP/ready"; read -r _ <"$TMP/release" ) 9>>"$T3_UPDATE_LOCK" &
holder=$!
read -r _ <"$TMP/ready"

notok bash -c ". '$WD'; take_update_lock"

# watchdog: skips the whole sweep, so it neither counts the stopped server
# as a failure nor restarts anything
out="$(bash "$WD" 2>&1)"; rc=$?
eq "$rc" 0 "watchdog exits 0 while the lock is held"
has "$out" "skipping sweep" "watchdog says why it did nothing"
eq "$(calls_except_logger)" "" "watchdog made no systemctl/curl/t3 call"

# --- released: the next taker gets it at once ---
echo go >"$TMP/release"; wait "$holder"; holder=""
ok   bash -c ". '$WD'; take_update_lock"

echo; echo "t3-update-lock: pass=$pass fail=$fail"
[ "$fail" = 0 ]
