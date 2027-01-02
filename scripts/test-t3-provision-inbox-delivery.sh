#!/usr/bin/env bash
# Checks install_inbox_delivery and stop_t3 in t3-provision-users.sh: each
# member whose T3 runs gets the user service agent-inbox-deliver
# (`homelab inbox deliver`) enabled and running in their own user manager,
# and it goes with T3 (agent-inbox spec deliver.as-person, research R21, R25):
#   - T3 installed, unit file shipped, service off: enable --now as the member
#   - already enabled and active: no systemctl write (idempotent)
#   - enabled but not active (it exited): enable --now starts it again
#   - unit file not shipped yet: nothing enabled, one log line
#   - no T3 user service for the member: nothing
#   - dry run: nothing written
#   - stop_t3 (parked, t3_serve false): the delivery service is disabled too
#   - restart_inbox_delivery (after a homelab rebuild): each running user
#     manager's watcher is restarted onto the new binary; stopped ones stay
#
# Run: bash scripts/test-t3-provision-inbox-delivery.sh
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/t3-provision-users.sh"
pass=0 fail=0
ok() { if "${@:2}"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }
no() { if "${@:2}"; then fail=$((fail+1)); echo "FAIL: $1"; else pass=$((pass+1)); fi; }
extract() {
  awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" {on=1} on {print} on && /^}/ {exit}' "$SCRIPT"
}
# run() is a one-line function in the script, which extract cannot cut out;
# this is the same definition.
run() { if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] $*"; else "$@"; fi; }
for f in install_inbox_delivery stop_t3 restart_inbox_delivery; do
  eval "$(extract "$f")"
  declare -F "$f" >/dev/null || { echo "FAIL: $f not found in $SCRIPT"; exit 1; }
done

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
CALLS="$tmp/calls"
INBOX_DELIVER_UNIT_FILE="$tmp/agent-inbox-deliver.service"
log() { echo "log $*" >> "$CALLS"; }
t3_user_service_available() { true; }
t3u_installed() { [[ "${T3_INSTALLED:-1}" == 1 ]]; }
# The member's user manager: ENABLED and ACTIVE say what is-enabled and
# is-active answer for agent-inbox-deliver.service.
t3u_ctl() {
  local u="$1"; shift
  echo "ctl $u $*" >> "$CALLS"
  case "$1" in
    is-enabled) [[ "${ENABLED:-0}" == 1 ]] ;;
    is-active) [[ "${ACTIVE:-0}" == 1 ]] ;;
    *) return 0 ;;
  esac
}
systemctl() {
  echo "systemctl $*" >> "$CALLS"
  [[ "$1" == list-units ]] && printf 'user@1001.service loaded active running User Manager for UID 1001\n'
  return 0
}
getent() { [[ "$*" == "passwd 1001" ]] && echo "alice:x:1001:1001::/home/alice:/bin/bash"; }
called() { grep -qF -- "$1" "$CALLS"; }
# shellcheck disable=SC2034 # DRY_RUN is read by the extracted functions
reset() { : > "$CALLS"; DRY_RUN=0; ENABLED=0; ACTIVE=0; T3_INSTALLED=1; touch "$INBOX_DELIVER_UNIT_FILE"; }

reset
install_inbox_delivery alice
ok "off: enable --now as alice" called "ctl alice enable --now agent-inbox-deliver.service"
ok "off: says so" called "log agent inbox delivery enabled for alice"

reset; ENABLED=1; ACTIVE=1
install_inbox_delivery alice
no "on and running: no enable" called "ctl alice enable "
no "on and running: no log line" called "log "

reset; ENABLED=1; ACTIVE=0
install_inbox_delivery alice
ok "enabled but stopped: started again" called "ctl alice enable --now agent-inbox-deliver.service"

reset; rm -f "$INBOX_DELIVER_UNIT_FILE"
install_inbox_delivery alice
no "no unit file: no enable" called "ctl alice enable "
ok "no unit file: one log line" called "log agent inbox delivery for alice waits for"

reset; T3_INSTALLED=0
install_inbox_delivery alice
no "no T3: nothing" test -s "$CALLS"

reset; DRY_RUN=1
install_inbox_delivery alice
no "dry run: no enable" called "ctl alice enable"
ok "dry run: says what it would do" called "[dry-run] would enable --now agent-inbox-deliver.service for alice"

reset
stop_t3 alice
ok "stop_t3: delivery disabled" called "systemctl --user -M alice@ disable --now agent-inbox-deliver.service"
ok "stop_t3: T3 disabled" called "systemctl --user -M alice@ disable --now t3code.service"

reset; DRY_RUN=1
stop_t3 alice >/dev/null
no "stop_t3 dry run: nothing disabled" called "systemctl"

reset
restart_inbox_delivery
ok "rebuild: running watcher restarted as alice" called "systemctl --user -M alice@ try-restart agent-inbox-deliver.service"

echo "$pass passed, $fail failed"
[[ "$fail" == 0 ]]
