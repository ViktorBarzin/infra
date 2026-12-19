#!/usr/bin/env bash
# Checks for t3-provision-users.sh's per-user playwright step: when the shared
# playwright-mcp@ http server may be stopped once the user's Claude entry is
# terminal-lobby's stdio tl-browser launcher. The entry itself comes from
# agent-hooks/mcp-policy.json through mcp_sync.py, so the step only reads it.
#
# Run: bash scripts/test-t3-provision-playwright.sh
#
# The provisioning script acts on the box when sourced, so this pulls the two
# functions out of it by name and runs them against a throwaway ~/.claude.json
# and stand-ins for systemctl and ps.
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/t3-provision-users.sh"

pass=0 fail=0
ok() { if "${@:2}"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }
no() { if "${@:2}"; then fail=$((fail+1)); echo "FAIL: $1"; else pass=$((pass+1)); fi; }
eq() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1 (want [$2] got [$3])"; fi; }

extract() {  # the text of one top-level function, from its name to its closing brace
  awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" {on=1} on {print} on && /^}/ {exit}' "$SCRIPT"
}
eval "$(extract install_playwright)"
eval "$(extract playwright_stdio_settled)"
declare -F install_playwright >/dev/null || { echo "FAIL: install_playwright not found"; exit 1; }
declare -F playwright_stdio_settled >/dev/null || { echo "FAIL: playwright_stdio_settled not found"; exit 1; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/home" "$tmp/env"
CLAUDE_JSON="$tmp/home/.claude.json"

getent() { echo "alice:x:1001:1001::$tmp/home:/bin/bash"; }
id() { echo 1001; }
log() { echo "$*" >> "$tmp/log"; }
run() { "$@"; }
retire_legacy_playwright_units() { :; }
install_chrome_hub() { :; }
systemctl() {
  echo "$*" >> "$tmp/systemctl"
  if [[ "$1" == is-enabled ]]; then [[ -e "$tmp/mcp-enabled" ]]; return; fi
  if [[ "$*" == "disable --now playwright-mcp@alice.service" ]]; then rm -f "$tmp/mcp-enabled"; fi
  if [[ "$*" == "enable --now playwright-mcp@alice.service" ]]; then touch "$tmp/mcp-enabled"; fi
  return 0
}
PS_OUT=""
ps() { [[ -n "$PS_OUT" ]] && printf '%s\n' "$PS_OUT"; return 0; }

export DRY_RUN=0
ENVDIR="$tmp/env"
STATEDIR="$tmp/state"; mkdir -p "$STATEDIR"
echo "PLAYWRIGHT_PORT=8933" > "$ENVDIR/playwright-alice.env"
export TL_BROWSER_BIN="$tmp/tl-browser"
since="$STATEDIR/playwright-stdio-alice.since"
reset() { rm -f "$CLAUDE_JSON" "$since" "$tmp/systemctl" "$tmp/mcp-enabled" "$TL_BROWSER_BIN"; PS_OUT=""; }
tl_browser() { printf '#!/bin/sh\n' > "$TL_BROWSER_BIN"; chmod +x "$TL_BROWSER_BIN"; }
stdio_entry() { jq -n --arg c "$1" '{mcpServers: {playwright: {type: "stdio", command: $c, args: [], env: {}}}}' > "$CLAUDE_JSON"; }
http_entry() { jq -n '{mcpServers: {playwright: {type: "http", url: "http://localhost:8933/mcp"}}}' > "$CLAUDE_JSON"; }
called() { grep -qxF "$1" "$tmp/systemctl" 2>/dev/null; }

# --- the entry is never written here ------------------------------------------
reset; tl_browser
install_playwright alice false
no "no entry: none is written (mcp_sync.py adds it)" test -e "$CLAUDE_JSON"
no "no entry: no switch recorded" test -e "$since"
ok "no entry: shared server enabled until the switch" called "enable --now playwright-mcp@alice.service"
ok "no entry: snapshot timer enabled" called "enable --now playwright-snapshot-refresh@alice.timer"

# --- without tl-browser: the shared server, as before ------------------------
reset; stdio_entry "$TL_BROWSER_BIN"
install_playwright alice false
no "no tl-browser: no switch recorded" test -e "$since"
ok "no tl-browser: shared server enabled" called "enable --now playwright-mcp@alice.service"

# --- an old http entry: the shared server stays ------------------------------
reset; tl_browser; http_entry; touch "$tmp/mcp-enabled"
before="$(cat "$CLAUDE_JSON")"
install_playwright alice false
eq "http entry: left as it is" "$before" "$(cat "$CLAUDE_JSON")"
no "http entry: no switch recorded" test -e "$since"
ok "http entry: shared server kept" test -e "$tmp/mcp-enabled"

# --- the tl-browser entry: record the switch ---------------------------------
reset; tl_browser; stdio_entry "$TL_BROWSER_BIN"; touch "$tmp/mcp-enabled"
PS_OUT="  99999 claude"   # a session started long before the switch
install_playwright alice false
ok "switch: time recorded" test -s "$since"
ok "switch: logged" grep -q "recorded the playwright stdio switch for alice" "$tmp/log"
ok "switch: snapshot timer still enabled" called "enable --now playwright-snapshot-refresh@alice.timer"
no "switch: old session keeps the shared server" called "disable --now playwright-mcp@alice.service"
ok "switch: shared server still enabled" test -e "$tmp/mcp-enabled"

# A second run while the old session lives changes nothing.
first="$(cat "$since")"; : > "$tmp/systemctl"
echo $(( first - 50 )) > "$since"; recorded="$(cat "$since")"
install_playwright alice false
eq "rerun: switch time not rewritten" "$recorded" "$(cat "$since")"
no "rerun: old session still keeps the shared server" called "disable --now playwright-mcp@alice.service"

# Once only sessions started after the switch remain, the shared server stops.
: > "$tmp/systemctl"
PS_OUT="     10 claude
  99999 bash"
install_playwright alice false
ok "settled: shared server disabled" called "disable --now playwright-mcp@alice.service"
no "settled: shared server not re-enabled" called "enable --now playwright-mcp@alice.service"
ok "settled: snapshot timer still enabled" called "enable --now playwright-snapshot-refresh@alice.timer"

# And stays stopped on the next run, without another disable.
: > "$tmp/systemctl"
install_playwright alice false
no "settled rerun: no second disable" called "disable --now playwright-mcp@alice.service"
no "settled rerun: not re-enabled" called "enable --now playwright-mcp@alice.service"

# --- an entry the user chose themselves ---------------------------------------
reset; tl_browser; stdio_entry "npx"
install_playwright alice false
no "own entry: no switch recorded" test -e "$since"
ok "own entry: shared server kept" called "enable --now playwright-mcp@alice.service"

# --- parked users keep the existing behaviour --------------------------------
reset; tl_browser
install_playwright alice true
ok "parked: shared server disabled" called "disable --now playwright-mcp@alice.service"
ok "parked: snapshot timer disabled" called "disable --now playwright-snapshot-refresh@alice.timer"
no "parked: snapshot timer not enabled" called "enable --now playwright-snapshot-refresh@alice.timer"

# --- dry run records nothing -------------------------------------------------
reset; tl_browser; stdio_entry "$TL_BROWSER_BIN"
export DRY_RUN=1
run() { echo "[dry-run] $*" >> "$tmp/log"; }
install_playwright alice false >/dev/null
no "dry run: no switch recorded" test -e "$since"

# --- playwright_stdio_settled on its own -------------------------------------
now="$(date +%s)"
echo "$(( now - 100 ))" > "$since"
PS_OUT=""
ok "settled: no claude running" playwright_stdio_settled alice "$since"
PS_OUT="     50 claude"
ok "settled: claude started after the switch" playwright_stdio_settled alice "$since"
PS_OUT="    500 claude"
no "unsettled: claude started before the switch" playwright_stdio_settled alice "$since"
PS_OUT="    500 node"
ok "settled: other old processes do not count" playwright_stdio_settled alice "$since"
echo "garbage" > "$since"
no "unsettled: unreadable switch time" playwright_stdio_settled alice "$since"
rm -f "$since"
no "unsettled: no switch recorded" playwright_stdio_settled alice "$since"

echo "$pass passed, $fail failed"
[[ "$fail" == 0 ]]
