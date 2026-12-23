#!/usr/bin/env bash
# Checks install_session_viewer in t3-provision-users.sh (specs/006-session-viewer,
# sources.per-user-switch, sources.devvm-claude, sources.devvm-pi,
# sources.devvm-codex):
#   - on, scheduled run (no admin token): Vault is not asked, nothing is
#     written, one log line says it waits for an admin run
#   - on, admin run, no keys in Vault: nothing is written, one log line says it
#     waits for keys
#   - on, admin run, keys in Vault: Claude Code, pi and Codex get the keys,
#     0600, the pi package is installed as the user, and no key reaches a log
#     line or a command line
#   - on, scheduled run after that: the keys stay, Vault is not asked, no log
#   - off: the keys come out, the pi package is removed, one log line
#   - off again: a quiet no-op
#
# Run: bash scripts/test-t3-provision-session-viewer.sh
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/t3-provision-users.sh"
pass=0 fail=0
ok() { if "${@:2}"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }
no() { if "${@:2}"; then fail=$((fail+1)); echo "FAIL: $1"; else pass=$((pass+1)); fi; }
extract() {
  awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" {on=1} on {print} on && /^}/ {exit}' "$SCRIPT"
}
eval "$(extract install_session_viewer)"
declare -F install_session_viewer >/dev/null || { echo "FAIL: install_session_viewer not found in $SCRIPT"; exit 1; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
CALLS="$tmp/calls"
HOME_DIR="$tmp/home/alice"
mkdir -p "$HOME_DIR/.claude" "$HOME_DIR/.pi/agent" "$HOME_DIR/.codex"
echo '{"theme":"dark"}' > "$HOME_DIR/.claude/settings.json"
echo '{"packages":["npm:pi-web-access"]}' > "$HOME_DIR/.pi/agent/settings.json"

DRY_RUN=0
STATEDIR="$tmp/state"
WORKSTATION_DIR="$DIR/workstation"
SESSION_VIEWER_URL="https://langfuse-ingest.example"
PI_LANGFUSE_PACKAGE="npm:@langfuse/pi-observability-plugin@0.1.2"
PK="pk-lf-alice-0123456789abcdef"
SK="sk-lf-alice-fedcba9876543210"
# A fake pi that edits settings.json the way `pi install|remove` does.
PI_BIN="$tmp/bin/pi"
mkdir -p "$tmp/bin"
cat > "$PI_BIN" <<'PI'
#!/bin/sh
f="$HOME/.pi/agent/settings.json"
echo "pi $*" >> "$CALLS"
case "$1" in
  install) jq --arg s "$2" '.packages += [$s]' "$f" > "$f.tmp" && mv "$f.tmp" "$f" ;;
  remove) jq --arg s "$2" '.packages -= [$s]' "$f" > "$f.tmp" && mv "$f.tmp" "$f" ;;
esac
PI
chmod +x "$PI_BIN"
export CALLS
log() { echo "[t3-provision] $*" >> "$CALLS"; }
getent() { echo "alice:x:1001:1001::$HOME_DIR:/bin/bash"; }
runuser() { shift 3; echo "runuser $*" >> "$CALLS"; "$@"; }  # runuser -u alice -- CMD...
vault_admin() {
  echo "vault $*" >> "$CALLS"
  [[ "${NO_KEYS:-0}" == 1 ]] && return 2
  case "$*" in
    "kv get -field=public_key_alice secret/langfuse") echo "$PK" ;;
    "kv get -field=secret_key_alice secret/langfuse") echo "$SK" ;;
    *) return 2 ;;
  esac
}
setting() { jq -r "$1" "$HOME_DIR/.claude/settings.json"; }
claude_key() { jq -r "$1" "$HOME_DIR/.claude/langfuse.json"; }
pi_listed() { jq -e --arg s "$PI_LANGFUSE_PACKAGE" '.packages | index($s) != null' "$HOME_DIR/.pi/agent/settings.json" >/dev/null; }

# 1. on, scheduled run: no admin token, nothing written, Vault not asked
: > "$CALLS"
ADMIN_VAULT_TOKEN="" install_session_viewer alice true
no "sources.per-user-switch: a scheduled run does not ask Vault" grep -q "^vault" "$CALLS"
ok "sources.per-user-switch: a scheduled run leaves settings alone" test "$(setting .env)" = null
ok "sources.per-user-switch: a scheduled run waits for an admin run" grep -q "waits for an admin run" "$CALLS"
no "sources.devvm-pi: no pi package before there are keys" pi_listed

# 2. on, admin run, no keys in Vault: nothing written, one line
: > "$CALLS"
ADMIN_VAULT_TOKEN=t NO_KEYS=1 install_session_viewer alice true
ok "sources.per-user-switch: absent keys leave settings alone" test "$(setting .env)" = null
no "sources.per-user-switch: absent keys write no Codex config" test -e "$HOME_DIR/.codex/langfuse.json"
no "sources.per-user-switch: absent keys write no Claude Code key file" test -e "$HOME_DIR/.claude/langfuse.json"
ok "sources.per-user-switch: absent keys say it waits for keys" grep -q "waits for keys" "$CALLS"
no "sources.devvm-pi: absent keys install no pi package" pi_listed

# 3. on, admin run, keys in Vault
: > "$CALLS"
ADMIN_VAULT_TOKEN=t install_session_viewer alice true
ok "sources.devvm-claude: Claude Code gets the public key" test "$(claude_key .public_key)" = "$PK"
ok "sources.devvm-claude: Claude Code gets the secret key" test "$(claude_key .secret_key)" = "$SK"
ok "sources.devvm-claude: Claude Code sends to the intake host" test "$(claude_key .base_url)" = "$SESSION_VIEWER_URL"
ok "sources.devvm-claude: traces carry the OS user" test "$(claude_key .user_id)" = alice
ok "sources.devvm-claude: the Claude Code key file is 0600" test "$(stat -c %a "$HOME_DIR/.claude/langfuse.json")" = 600
no "sources.devvm-claude: no key in the settings.json env" grep -q -e "$SK" -e "$PK" "$HOME_DIR/.claude/settings.json"
ok "sources.never-blocks: the SessionEnd budget is raised" test "$(setting .env.CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS)" = 5000
ok "sources.devvm-claude: other settings kept" test "$(setting .theme)" = dark
ok "sources.devvm-claude: settings.json is 0600" test "$(stat -c %a "$HOME_DIR/.claude/settings.json")" = 600
ok "sources.devvm-pi: pi config written" test "$(jq -r .secretKey "$HOME_DIR/.pi/agent/langfuse.json")" = "$SK"
ok "sources.devvm-pi: pi config is 0600" test "$(stat -c %a "$HOME_DIR/.pi/agent/langfuse.json")" = 600
ok "sources.devvm-pi: the pi package is installed" pi_listed
ok "sources.devvm-pi: the pi package is installed as the user" grep -q "^runuser env HOME=$HOME_DIR timeout 300 $PI_BIN install $PI_LANGFUSE_PACKAGE" "$CALLS"
ok "sources.devvm-codex: Codex config enabled" test "$(jq -r .enabled "$HOME_DIR/.codex/langfuse.json")" = true
ok "sources.devvm-codex: Codex config is 0600" test "$(stat -c %a "$HOME_DIR/.codex/langfuse.json")" = 600
no "sources.per-user-switch: no key reaches a log line or a command line" grep -q -e "$SK" -e "$PK" "$CALLS"
ok "sources.per-user-switch: the switch is logged" grep -q "session viewer ON -> alice" "$CALLS"

# 4. scheduled run after that: keys stay, Vault not asked, quiet
: > "$CALLS"
ADMIN_VAULT_TOKEN="" install_session_viewer alice true
no "sources.per-user-switch: a later scheduled run does not ask Vault" grep -q "^vault" "$CALLS"
ok "sources.per-user-switch: a later scheduled run keeps the keys" test "$(claude_key .secret_key)" = "$SK"
no "sources.per-user-switch: a later scheduled run logs nothing" grep -q "^\[t3-provision\]" "$CALLS"
no "sources.devvm-pi: an installed package is not installed again" grep -q "pi install" "$CALLS"

# 5. off
: > "$CALLS"
ADMIN_VAULT_TOKEN=t install_session_viewer alice false
no "sources.per-user-switch: off removes the Claude Code keys" test -e "$HOME_DIR/.claude/langfuse.json"
ok "sources.per-user-switch: off removes the SessionEnd budget" test "$(setting .env)" = null
ok "sources.per-user-switch: off keeps other settings" test "$(setting .theme)" = dark
no "sources.per-user-switch: off removes the pi config" test -e "$HOME_DIR/.pi/agent/langfuse.json"
no "sources.per-user-switch: off removes the Codex config" test -e "$HOME_DIR/.codex/langfuse.json"
no "sources.per-user-switch: off removes the pi package" pi_listed
no "sources.per-user-switch: off does not ask Vault" grep -q "^vault" "$CALLS"
ok "sources.per-user-switch: off is logged" grep -q "session viewer OFF -> alice" "$CALLS"

# 6. off again: quiet no-op
: > "$CALLS"
ADMIN_VAULT_TOKEN=t install_session_viewer alice false
no "sources.per-user-switch: a second off logs nothing" grep -q "^\[t3-provision\]" "$CALLS"
no "sources.per-user-switch: a second off runs no pi remove" grep -q "pi remove" "$CALLS"

# 7. dry run touches nothing
: > "$CALLS"
DRY_RUN=1 ADMIN_VAULT_TOKEN=t install_session_viewer alice true
no "dry run asks no Vault" grep -q "^vault" "$CALLS"
ok "dry run leaves settings alone" test "$(setting .env)" = null

echo "session-viewer provisioning: $pass passed, $fail failed"
(( fail == 0 ))
