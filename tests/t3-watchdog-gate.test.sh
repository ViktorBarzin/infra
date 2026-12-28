#!/usr/bin/env bash
# Pure-bash unit tests for the t3-watchdog gate. No root, no bats, no Docker.
# Sources t3-watchdog.sh (main-guarded) with the lib path pointed at the worktree.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"   # repo root (tests/ is one level down)
export T3_USER_SERVICE_LIB="$HERE/scripts/t3-user-service.sh"
# shellcheck source=/dev/null
. "$HERE/scripts/t3-watchdog.sh"            # defines functions; main-guard prevents the sweep from running

pass=0; fail=0
ok()   { if "$@"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $*"; fi; }
notok(){ if "$@"; then fail=$((fail+1)); echo "FAIL (expected non-zero): $*"; else pass=$((pass+1)); fi; }
eq()   { if [ "$1" = "$2" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: got '$1' want '$2' ($3)"; fi; }

WD_GRACE_SECONDS=600 WD_FAILS_REQUIRED=3 WD_MAX_RESTARTS=3 WD_WINDOW_SECONDS=1800

# --- gate_should_restart <active_state> <uptime_s> <fails> <restarts_in_window> ---
# rc 0 = restart, rc 1 = hold off, rc 2 = at flap cap (caller logs EXHAUSTED)
ok    gate_should_restart active 900 3 0        # golden path
ok    gate_should_restart active 900 5 2        # more fails, under cap
notok gate_should_restart active 900 2 0        # not enough consecutive fails
notok gate_should_restart active 60  3 0        # inside startup grace
notok gate_should_restart active 131 3 0        # slow cold start (2026-12-12 false restart)
notok gate_should_restart active 600 3 0        # grace boundary: must be STRICTLY past it
notok gate_should_restart inactive 900 3 0      # unit not active -> systemd's problem
notok gate_should_restart failed 900 3 0
notok gate_should_restart active "" 3 0         # unparseable uptime -> fail closed
notok gate_should_restart active -5 3 0         # negative uptime (clock skew) -> fail closed
notok gate_should_restart active 900 x 0        # unparseable fails -> fail closed
notok gate_should_restart active 900 3 junk     # unparseable ledger count -> fail closed
gate_should_restart active 900 3 3; eq "$?" 2 "at cap returns rc 2"
gate_should_restart active 900 9 7; eq "$?" 2 "over cap returns rc 2"

# --- t3u_port: T3_PORT from the user's /etc/t3-serve/<user>.env ---
T3_SERVE_ENV_DIR="$(mktemp -d)"; trap 'rm -rf "$T3_SERVE_ENV_DIR"' EXIT
port_of() { printf '%b' "$1" >"$T3_SERVE_ENV_DIR/u.env"; t3u_port u; }
eq "$(port_of 'NODE_ENV=production\nT3_PORT=3773\n')" "3773" "plain assignment"
eq "$(port_of 'T3_PORT="3774"\n')" "3774" "double-quoted"
eq "$(port_of "T3_PORT='3775'\n")" "3775" "single-quoted"
eq "$(port_of '# T3_PORT=9999\nT3_PORT=3773\n')" "3773" "comment line ignored"
eq "$(port_of 'T3_PORT=3773\nT3_PORT=3999\n')" "3999" "last assignment wins"
eq "$(port_of 'T3_PORT=abc\n')" "" "non-numeric -> empty"
eq "$(port_of 'no port here\n')" "" "absent -> empty"
eq "$(t3u_port nobody)" "" "no env file -> empty"

# --- restarts_in_window <now_epoch> (ledger epochs on stdin, one per line) ---
NOW=1000000   # window = (NOW-1800, NOW]
eq "$(printf '999000\n999500\n' | restarts_in_window $NOW)" "2" "both inside window"
eq "$(printf '990000\n999500\n' | restarts_in_window $NOW)" "1" "old entry pruned"
eq "$(printf '998200\n' | restarts_in_window $NOW)" "0" "boundary epoch is outside (strict >)"
eq "$(printf 'garbage\n999500\n' | restarts_in_window $NOW)" "1" "garbage line ignored"
eq "$(printf '' | restarts_in_window $NOW)" "0" "empty ledger"

echo; echo "t3-watchdog-gate: pass=$pass fail=$fail"
[ "$fail" = 0 ]
