#!/usr/bin/env bash
# Checks install_agent_pool in t3-provision-users.sh (specs/003-agent-pool,
# key.delivery and switch.per-user):
#   - on, with an admin token: the Client key is written 0600 and Claude Code
#     and pi point at the Pool; the key never reaches a log line
#   - on, no key on disk and no admin token: nothing changes, one log line
#   - on, key already on disk: Vault is not asked again
#   - fallback.unit and fallback.clients: with the unit file installed, the
#     user's Fallback proxy and canary timer are enabled; a proxy that answers
#     /healthz gets the clients, otherwise (or with no unit file) the Pool does;
#     so does a listener on the port that another user (or root) owns
#   - off: the Pool and Fallback proxy settings come out, both units are
#     disabled, pi gets its old sign-in back, and the key file goes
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
# systemd and the proxy's /healthz are fakes: UNIT_INSTALLED says whether the
# playbook shipped agent-pool-fallback@.service, HEALTHY whether it answers.
id() { if [[ "$*" == "-u alice" ]]; then echo 1001; else command id "$@"; fi; }
systemctl() {
  echo "systemctl $*" >> "$CALLS"
  [[ "$1" == cat ]] && { [[ "${UNIT_INSTALLED:-0}" == 1 ]]; return; }
  return 0
}
curl() { echo "curl $*" >> "$CALLS"; [[ "${HEALTHY:-0}" == 1 ]] && printf 200 || printf 000; }
sleep() { :; }
# ss lists the port's listeners. OWNER is the uid the listener runs as
# ("root" prints no uid, as ss does for uid 0); SQUAT adds a second listener
# owned by uid 1002.
ss() {
  echo "ss $*" >> "$CALLS"
  [[ "${HEALTHY:-0}" == 1 ]] || return 0
  local owner="uid:${OWNER:-1001} "; [[ "${OWNER:-}" == root ]] && owner=""
  echo "LISTEN 0 5 127.0.0.1:28001 0.0.0.0:* ${owner}ino:1 sk:1 cgroup:/system.slice/x <->"
  [[ "${SQUAT:-0}" == 1 ]] && echo "LISTEN 0 5 [::1]:28001 [::]:* uid:1002 ino:2 sk:2 cgroup:/user.slice/x <->"
  return 0
}
LOCAL_URL="http://127.0.0.1:28001"
pi_url() { jq -r .providers.anthropic.baseUrl "$HOME_DIR/.pi/agent/models.json"; }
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

no "no unit file: systemd is not asked to start anything" grep -q "systemctl enable" "$CALLS"
no "no unit file: the proxy is not probed" grep -q "^curl" "$CALLS"

# 3. key on disk: Vault not asked
: > "$CALLS"
install_agent_pool alice true
no "second run does not ask Vault" grep -q "^vault" "$CALLS"

# 3b. unit installed but the proxy does not answer: the Pool keeps the clients
: > "$CALLS"
UNIT_INSTALLED=1 HEALTHY=0 install_agent_pool alice true
ok "unhealthy: the proxy unit is enabled" grep -q "^systemctl enable --now agent-pool-fallback@alice.service" "$CALLS"
ok "unhealthy: the canary timer is enabled" grep -q "^systemctl enable --now agent-pool-fallback-canary@alice.timer" "$CALLS"
ok "unhealthy: the proxy's own port is probed" grep -q "$LOCAL_URL/healthz" "$CALLS"
ok "unhealthy: Claude Code stays on the Pool" test "$(setting .env.ANTHROPIC_BASE_URL)" = "$AGENT_POOL_URL"
ok "unhealthy: pi stays on the Pool" test "$(pi_url)" = "$AGENT_POOL_URL"
ok "unhealthy: it is logged" grep -q "WARN: Fallback proxy for alice" "$CALLS"

# 3c. unit installed and healthy: the clients move to the Fallback proxy
: > "$CALLS"
UNIT_INSTALLED=1 HEALTHY=1 install_agent_pool alice true
ok "healthy: Claude Code points at the proxy" test "$(setting .env.ANTHROPIC_BASE_URL)" = "$LOCAL_URL"
ok "healthy: pi points at the proxy" test "$(pi_url)" = "$LOCAL_URL"
ok "healthy: the key helper stays" test "$(setting .apiKeyHelper)" = "cat $keyfile"
no "healthy: nothing to warn about" grep -q "WARN" "$CALLS"
ok "healthy: the listener's owner is checked" grep -q "^ss .*sport = :28001" "$CALLS"

# 3d. something answers /healthz on the port, but it is not alice's: the
#     clients go back to the Pool, so no other user sees her key or prompts
for squatter in "OWNER=1002" "OWNER=root" "SQUAT=1"; do
  : > "$CALLS"
  eval "UNIT_INSTALLED=1 HEALTHY=1 $squatter install_agent_pool alice true"
  ok "$squatter: Claude Code goes back to the Pool" test "$(setting .env.ANTHROPIC_BASE_URL)" = "$AGENT_POOL_URL"
  ok "$squatter: pi goes back to the Pool" test "$(pi_url)" = "$AGENT_POOL_URL"
  ok "$squatter: it is logged" grep -q "WARN: .*28001.*not alice's" "$CALLS"
done
UNIT_INSTALLED=1 HEALTHY=1 install_agent_pool alice true  # back on the proxy for step 4
ok "owned again: Claude Code points at the proxy" test "$(setting .env.ANTHROPIC_BASE_URL)" = "$LOCAL_URL"

# 4. off, from the Fallback proxy
: > "$CALLS"
UNIT_INSTALLED=1 install_agent_pool alice false
no "off removes the key file" test -e "$keyfile"
ok "off removes the key helper" test "$(setting .apiKeyHelper)" = null
ok "off removes the base URL" test "$(setting .env.ANTHROPIC_BASE_URL)" = null
ok "off removes pi's proxy base URL" test "$(pi_url)" = null
ok "off stops the proxy unit" grep -q "^systemctl disable --now agent-pool-fallback@alice.service" "$CALLS"
ok "off stops the canary timer" grep -q "^systemctl disable --now agent-pool-fallback-canary@alice.timer" "$CALLS"
ok "off gives pi its old sign-in back" test "$(jq -r .anthropic.key "$HOME_DIR/.pi/agent/auth.json")" = "!old"
ok "off is logged" grep -q "agent pool OFF -> alice" "$CALLS"

# 5. off again: quiet no-op
: > "$CALLS"
install_agent_pool alice false
no "a second off logs nothing" grep -q "OFF" "$CALLS"
no "off with no unit file leaves systemd alone" grep -q "systemctl disable" "$CALLS"

# 5b. off from the Pool URL: pi's Pool base URL goes too
install_agent_pool alice true
: > "$CALLS"
install_agent_pool alice false
ok "off removes pi's Pool base URL" test "$(pi_url)" = null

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
ok "T3 sessions carry the OS user" grep -q 'OTEL_RESOURCE_ATTRIBUTES=.*os.user=%u' "$DIR/../playbooks/files/devvm/t3code-devvm.conf.j2"

echo "agent-pool provisioning: $pass passed, $fail failed"
(( fail == 0 ))
