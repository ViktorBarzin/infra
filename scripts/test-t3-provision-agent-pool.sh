#!/usr/bin/env bash
# Checks install_agent_pool in t3-provision-users.sh (specs/003-agent-pool,
# key.delivery and switch.per-user):
#   - on, with an admin token: the Client key is written 0600 and Claude Code
#     and pi point at the Pool; the key never reaches a log line
#   - on, no key on disk and no admin token: nothing changes, one log line
#   - on, key already on disk: Vault is not asked again
#   - off: the Pool settings come out, pi gets its old sign-in back, and the
#     key file goes
#   - the shell loaders (profile.d and start-claude.sh) skip the user's
#     setup-token while the key file exists, so a new session does not warn
#     that both it and apiKeyHelper are set (switch.no-notice)
#   - the telemetry attribute script copies its value into the tmux session,
#     so a lobby restart or resume keeps os.user (switch.telemetry-user)
#
# Run: bash scripts/test-t3-provision-agent-pool.sh
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/t3-provision-users.sh"
pass=0 fail=0
ok() { if "${@:2}"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }
no() { if "${@:2}"; then fail=$((fail+1)); echo "FAIL: $1"; else pass=$((pass+1)); fi; }
extract() {
  awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" {on=1} on {print} on && /^}/ {exit}' "$SCRIPT"
}
eval "$(extract install_agent_pool)"
declare -F install_agent_pool >/dev/null || { echo "FAIL: install_agent_pool not found in $SCRIPT"; exit 1; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
CALLS="$tmp/calls"
HOME_DIR="$tmp/home/alice"
mkdir -p "$HOME_DIR/.claude" "$HOME_DIR/.pi/agent"
echo '{"theme":"dark"}' > "$HOME_DIR/.claude/settings.json"
echo '{"anthropic":{"type":"api_key","key":"!old"}}' > "$HOME_DIR/.pi/agent/auth.json"

DRY_RUN=0
STATEDIR="$tmp/state"
WORKSTATION_DIR="$DIR/workstation"
AGENT_POOL_URL="https://agent-pool.example"
KEY="pool-alice-0123456789abcdef0123456789abcdef01234567"
log() { echo "[t3-provision] $*" >> "$CALLS"; }
getent() { echo "alice:x:1001:1001::$HOME_DIR:/bin/bash"; }
runuser() { shift 3; "$@"; }  # runuser -u alice -- CMD...
mkdir_as() { local _u=$1 _m=$2; shift 2; mkdir -p "$@"; }
write_as() { (umask 077; cat > "$3"); chmod "$2" "$3"; }
vault_admin() {
  echo "vault $*" >> "$CALLS"
  [[ "${NO_TOKEN:-0}" == 1 ]] && return 2
  [[ "$*" == "kv get -field=client_key_alice secret/agent-pool" ]] && echo "$KEY"
}
keyfile="$HOME_DIR/.config/agent-pool/client-key"
setting() { jq -r "$1" "$HOME_DIR/.claude/settings.json"; }

# 1. no token, no key: nothing changes
: > "$CALLS"
NO_TOKEN=1 install_agent_pool alice true
no "no token leaves no key file" test -e "$keyfile"
ok "no token leaves settings alone" test "$(setting .apiKeyHelper)" = null
ok "no token says it waits for an admin run" grep -q "waits for an admin run" "$CALLS"

# 2. on, with a token
: > "$CALLS"
install_agent_pool alice true
ok "key file written" test "$(cat "$keyfile")" = "$KEY"
ok "key file is 0600" test "$(stat -c %a "$keyfile")" = 600
ok "Claude Code base URL" test "$(setting .env.ANTHROPIC_BASE_URL)" = "$AGENT_POOL_URL"
ok "Claude Code key helper" test "$(setting .apiKeyHelper)" = "cat $keyfile"
ok "other settings kept" test "$(setting .theme)" = dark
ok "pi base URL" test "$(jq -r .providers.anthropic.baseUrl "$HOME_DIR/.pi/agent/models.json")" = "$AGENT_POOL_URL"
ok "pi key reads the file" test "$(jq -r .anthropic.key "$HOME_DIR/.pi/agent/auth.json")" = "!cat $keyfile"
no "the key never reaches a log line" grep -q "$KEY" "$CALLS"

# 3. key on disk: Vault not asked
: > "$CALLS"
install_agent_pool alice true
no "second run does not ask Vault" grep -q "^vault" "$CALLS"

# 4. off
: > "$CALLS"
install_agent_pool alice false
no "off removes the key file" test -e "$keyfile"
ok "off removes the key helper" test "$(setting .apiKeyHelper)" = null
ok "off removes the base URL" test "$(setting .env.ANTHROPIC_BASE_URL)" = null
ok "off gives pi its old sign-in back" test "$(jq -r .anthropic.key "$HOME_DIR/.pi/agent/auth.json")" = "!old"
ok "off is logged" grep -q "agent pool OFF -> alice" "$CALLS"

# 5. off again: quiet no-op
: > "$CALLS"
install_agent_pool alice false
no "a second off logs nothing" grep -q "OFF" "$CALLS"

# 6. the setup-token loaders: skipped while switched, loaded again after off
LOADER="$DIR/../playbooks/files/devvm/25-claude-oauth-token.sh"
LAUNCHER="$DIR/workstation/skel/start-claude.sh"
mkdir -p "$HOME_DIR/.config/claude-auth-sync"
echo "CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-test" > "$HOME_DIR/.config/claude-auth-sync/claude-oauth.env"
loaded() { HOME="$HOME_DIR" CLAUDE_CODE_OAUTH_TOKEN="${1:-}" sh -c '. "$0"; echo "${CLAUDE_CODE_OAUTH_TOKEN:-}"' "$LOADER"; }
ok "off: profile.d loads the setup-token" test "$(loaded)" = sk-ant-oat01-test
mkdir -p "$HOME_DIR/.config/agent-pool"; echo "$KEY" > "$HOME_DIR/.config/agent-pool/client-key"
ok "on: profile.d leaves the setup-token out" test -z "$(loaded)"
ok "on: profile.d drops an inherited setup-token" test -z "$(loaded sk-ant-oat01-inherited)"
ok "start-claude.sh checks the key file before loading the token" \
  grep -q 'agent-pool/client-key' "$LAUNCHER"
rm -f "$HOME_DIR/.config/agent-pool/client-key"

# 7. telemetry attributes survive a respawn: the script stores them in the
#    tmux session's environment, which respawn-pane hands to the new process
ATTRS="$DIR/../playbooks/files/devvm/26-claude-otel-attrs.sh"
mkdir -p "$tmp/bin"
cat > "$tmp/bin/tmux" <<'TMUX'
#!/bin/sh
case "$1" in
  display-message) echo "Hunter" ;;
  set-environment) echo "$*" >> "$TMUX_LOG" ;;
esac
TMUX
chmod +x "$tmp/bin/tmux"
TMUX_LOG="$tmp/tmux.log"; : > "$TMUX_LOG"
attrs="$(PATH="$tmp/bin:$PATH" TMUX=/tmp/fake,1,0 TMUX_LOG="$TMUX_LOG" sh -c '. "$0"; echo "$OTEL_RESOURCE_ATTRIBUTES"' "$ATTRS")"
ok "attributes name the OS user and the session" test "$attrs" = "host.name=devvm,deployment.environment=homelab,os.user=$(id -un),tmux.session=Hunter"
ok "attributes are copied into the tmux session" grep -qx "set-environment OTEL_RESOURCE_ATTRIBUTES $attrs" "$TMUX_LOG"
: > "$TMUX_LOG"
PATH="$tmp/bin:$PATH" TMUX_LOG="$TMUX_LOG" sh -c 'unset TMUX; . "$0"' "$ATTRS"
no "outside tmux nothing is copied" test -s "$TMUX_LOG"
ok "T3 sessions carry the OS user" grep -q 'OTEL_RESOURCE_ATTRIBUTES=.*os.user=%i' "$DIR/../playbooks/files/devvm/t3-serve-otel.conf"

echo "agent-pool provisioning: $pass passed, $fail failed"
(( fail == 0 ))
