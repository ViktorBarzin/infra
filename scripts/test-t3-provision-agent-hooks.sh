#!/usr/bin/env bash
# Checks for t3-provision-users.sh's shared agent hooks: the machine-wide
# install of scripts/workstation/agent-hooks (sync_agent_hooks), the Codex
# hooks rendered from its hooks.json (sync_codex_requirements), the retired
# per-user copies (install_memory), the Pi extension link and shellPath
# (install_pi_agent_hooks), the context7 plugin (disable_context7_plugin) and
# the per-user MCP sync (sync_user_mcp).
#
# Run: bash scripts/test-t3-provision-agent-hooks.sh
#
# The provisioning script acts on the box when sourced, so this pulls the
# functions out of it by name and runs them against a throwaway home, with a
# runuser stand-in that just runs the command.
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/t3-provision-users.sh"
HOOKS="$DIR/workstation/agent-hooks"

pass=0 fail=0
ok() { if "${@:2}"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }
no() { if "${@:2}"; then fail=$((fail+1)); echo "FAIL: $1"; else pass=$((pass+1)); fi; }
eq() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1 (want [$2] got [$3])"; fi; }

extract() {  # the text of one top-level function, from its name to its closing brace
  awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" {on=1} on {print} on && /^}/ {exit}' "$SCRIPT"
}
for fn in mkdir_as write_as sync_agent_hooks sync_codex_requirements install_memory \
          managed_agent_hooks_live retire_user_hook_copies install_pi_agent_hooks disable_context7_plugin sync_user_mcp; do
  eval "$(extract "$fn")"
  declare -F "$fn" >/dev/null || { echo "FAIL: $fn not found in $SCRIPT"; exit 1; }
done
eval "$(grep -E '^(AGENT_HOOKS_FORMER_COPIES|PI_CLAUDE_ENV_TS_SHA256)=' "$SCRIPT")"

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home"
printf '#!/usr/bin/env bash\n[[ "$1" == -u ]] && shift 2\n[[ "$1" == -- ]] && shift\nexec "$@"\n' > "$tmp/bin/runuser"
chmod +x "$tmp/bin/runuser"
export PATH="$tmp/bin:$PATH"
LOG="$tmp/log"
log() { echo "$*" >> "$LOG"; }
logged() { grep -qF -- "$1" "$LOG"; }
getent() { echo "alice:x:1001:1001::$tmp/home:/bin/bash"; }
run() { if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] $*"; else "$@"; fi; }
home="$tmp/home"
DRY_RUN=0
WORKSTATION_DIR="$DIR/workstation"

# --- sync_agent_hooks --------------------------------------------------------
HOOKS_SRC="$tmp/src"; cp -r "$HOOKS" "$HOOKS_SRC"; rm -rf "$HOOKS_SRC/__pycache__"
AGENT_HOOKS_DIR="$tmp/libexec/agent-hooks"
: > "$LOG"
sync_agent_hooks
ok "the manifest is installed" cmp -s "$HOOKS_SRC/hooks.json" "$AGENT_HOOKS_DIR/hooks.json"
ok "agent-shell is installed" cmp -s "$HOOKS_SRC/agent-shell" "$AGENT_HOOKS_DIR/agent-shell"
ok "the Pi extension is installed" test -f "$AGENT_HOOKS_DIR/pi-extension.js"
ok "the MCP policy is installed" test -f "$AGENT_HOOKS_DIR/mcp-policy.json"
eq "an executable is 0755" 755 "$(stat -c %a "$AGENT_HOOKS_DIR/agent-shell")"
eq "the manifest is 0644" 644 "$(stat -c %a "$AGENT_HOOKS_DIR/hooks.json")"
no "tests are not installed" compgen -G "$AGENT_HOOKS_DIR/test_*"
no "fixture directories are not installed" test -e "$AGENT_HOOKS_DIR/pi-fixtures"
no "no staging file is left" compgen -G "$AGENT_HOOKS_DIR/.*.new"
ok "the deploy is logged" logged "deployed agent hooks -> $AGENT_HOOKS_DIR"

: > "$LOG"
sync_agent_hooks
no "a second run changes nothing and logs nothing" test -s "$LOG"

chmod 0644 "$AGENT_HOOKS_DIR/scan-guard.py"
sync_agent_hooks
eq "a mode drift is repaired" 755 "$(stat -c %a "$AGENT_HOOKS_DIR/scan-guard.py")"

echo '# changed' >> "$HOOKS_SRC/scan-guard.py"
DRY_RUN=1; out="$(sync_agent_hooks)"; DRY_RUN=0
ok "dry run: says what it would deploy" grep -qF "[dry-run] agent hooks -> $AGENT_HOOKS_DIR (scan-guard.py)" <<<"$out"
no "dry run: writes nothing" cmp -s "$HOOKS_SRC/scan-guard.py" "$AGENT_HOOKS_DIR/scan-guard.py"

cp "$AGENT_HOOKS_DIR/hooks.json" "$tmp/hooks.before"
echo '{"version": 1, "hooks": [{"name": "x"}]}' > "$HOOKS_SRC/hooks.json"
: > "$LOG"
sync_agent_hooks
ok "a manifest render.py refuses: warned" logged "does not render -> agent hooks not synced"
ok "a manifest render.py refuses: deployed manifest kept" cmp -s "$tmp/hooks.before" "$AGENT_HOOKS_DIR/hooks.json"
no "a manifest render.py refuses: nothing else deployed either" cmp -s "$HOOKS_SRC/scan-guard.py" "$AGENT_HOOKS_DIR/scan-guard.py"
cp "$HOOKS/hooks.json" "$HOOKS_SRC/hooks.json"

echo 'def broken(:' >> "$HOOKS_SRC/rm-guard.py"
: > "$LOG"
sync_agent_hooks
ok "a script that does not parse: warned" logged "rm-guard.py does not parse -> agent hooks not synced"
no "a script that does not parse: not deployed" cmp -s "$HOOKS_SRC/rm-guard.py" "$AGENT_HOOKS_DIR/rm-guard.py"
cp "$HOOKS/rm-guard.py" "$HOOKS_SRC/rm-guard.py"
sync_agent_hooks
ok "fixed sources deploy" cmp -s "$HOOKS_SRC/scan-guard.py" "$AGENT_HOOKS_DIR/scan-guard.py"

# --- sync_codex_requirements -------------------------------------------------
MANAGED_SRC="$DIR/workstation/managed-settings.json"
export CODEX_REQUIREMENTS="$tmp/codex/requirements.toml" CODEX_BUDGET_DIR="$tmp/codex-budget"
cp "$HOOKS/hooks.json" "$AGENT_HOOKS_DIR/hooks.json"
toml() { python3 -c 'import sys, tomllib, json; print(json.dumps(tomllib.load(open(sys.argv[1], "rb"))))' "$CODEX_REQUIREMENTS"; }
commands() { toml | jq -r --arg e "$1" '.hooks[$e] // [] | map(.hooks[].command) | join("\n")'; }

: > "$LOG"
sync_codex_requirements
ok "no budget dir: the policy is written" grep -q "additional_developer_instructions" "$CODEX_REQUIREMENTS"
eq "no budget dir: no hooks" "null" "$(toml | jq -c '.hooks')"

mkdir -p "$CODEX_BUDGET_DIR"
sync_codex_requirements
eq "hooks: the feature is pinned on" "true" "$(toml | jq -c '.features.hooks')"
ok "hooks: the policy text stays a top-level key" test "$(toml | jq -r '.additional_developer_instructions | length')" -gt 100
ok "hooks: the gate runs before every prompt" grep -q "homelab codex budget gate" <<<"$(commands UserPromptSubmit)"
ok "hooks: turn-end on Stop" grep -q "homelab codex budget turn-end" <<<"$(commands Stop)"
ok "hooks: turn-end on SubagentStop" grep -q "homelab codex budget turn-end" <<<"$(commands SubagentStop)"
ok "hooks: the presence heartbeat after a tool" grep -q "claude-presence/heartbeat" <<<"$(commands PostToolUse)"
eq "hooks: every command sends stderr to /dev/null" "" "$(toml | jq -r '[.hooks[][].hooks[].command | select(startswith("exec 2>/dev/null; ") | not)] | join(",")')"
eq "hooks: every hook continues on failure" '["continue"]' "$(toml | jq -c '[.hooks[][].hooks[].onFailure] | unique')"
eq "hooks: the pending guards are not rendered" "" "$(commands PreToolUse)"

cp "$CODEX_REQUIREMENTS" "$tmp/req.before"
jq '.hooks |= map(select(.name != "codex-budget-gate"))' "$HOOKS/hooks.json" > "$AGENT_HOOKS_DIR/hooks.json"
: > "$LOG"
sync_codex_requirements
ok "a manifest without the gate: the deployed file is kept" cmp -s "$tmp/req.before" "$CODEX_REQUIREMENTS"
ok "a manifest without the gate: warned" logged "WARN: codex requirements not generated"
cp "$HOOKS/hooks.json" "$AGENT_HOOKS_DIR/hooks.json"
unset CODEX_REQUIREMENTS CODEX_BUDGET_DIR

# --- install_memory: per-user copies become forwarders -----------------------
install_agent_api_keys() { :; }
mkdir -p "$home/.claude/hooks"
for h in scan-guard.py pre-compact-backup.sh; do echo "old copy" > "$home/.claude/hooks/$h"; done
echo "mine" > "$home/.claude/hooks/gitleaks-pre-commit.sh"
cat > "$home/.claude/settings.json" <<JSON
{"env": {"MEMORY_API_KEY": "k"},
 "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [
   {"type": "command", "command": "python3 $home/.claude/hooks/scan-guard.py", "timeout": 5},
   {"type": "command", "command": "my-own-hook"}]}]}}
JSON
cp "$home/.claude/settings.json" "$tmp/user-settings.before"

# The per-user hooks are retired only once the managed ones are in force: the
# installed managed settings run every moved script from agent-hooks, and each
# script is on the box. A skipped sync leaves the user's own guards running.
CLAUDE_MANAGED_SETTINGS="$tmp/etc/managed-settings.json"
: > "$LOG"
install_memory alice
eq "managed settings not installed: the per-user copy stays" "old copy" "$(cat "$home/.claude/hooks/scan-guard.py")"
ok "managed settings not installed: the per-user entries stay" cmp -s "$tmp/user-settings.before" "$home/.claude/settings.json"
ok "managed settings not installed: warned" logged "WARN: the managed agent hooks are not in force"
mkdir -p "$tmp/etc"
jq '.hooks.PreToolUse |= map(.hooks |= map(select(.command | contains("scan-guard") | not)))' \
  "$WORKSTATION_DIR/managed-settings.json" > "$CLAUDE_MANAGED_SETTINGS"
: > "$LOG"
install_memory alice
ok "managed settings without scan-guard: the per-user entries stay" cmp -s "$tmp/user-settings.before" "$home/.claude/settings.json"
ok "managed settings without scan-guard: warned" logged "WARN: the managed agent hooks are not in force"
cp "$WORKSTATION_DIR/managed-settings.json" "$CLAUDE_MANAGED_SETTINGS"
mv "$AGENT_HOOKS_DIR/rm-guard.py" "$tmp/rm-guard.away"
: > "$LOG"
install_memory alice
ok "a moved script not installed: the per-user entries stay" cmp -s "$tmp/user-settings.before" "$home/.claude/settings.json"
mv "$tmp/rm-guard.away" "$AGENT_HOOKS_DIR/rm-guard.py"
# Stand-in machine-wide hooks that record how they were called.
cat > "$AGENT_HOOKS_DIR/scan-guard.py" <<'PY'
import sys
print("py", sys.argv[1:], sys.stdin.read())
sys.exit(2)
PY
printf '#!/bin/sh\necho "sh $* $(cat)"\nexit 3\n' > "$AGENT_HOOKS_DIR/pre-compact-backup.sh"
chmod +x "$AGENT_HOOKS_DIR/pre-compact-backup.sh"
: > "$LOG"
install_memory alice
eq "a .py forwarder run by python3 runs the machine-wide script with args and stdin" \
  "py ['a', 'b'] payload" "$(echo -n payload | python3 "$home/.claude/hooks/scan-guard.py" a b)"
echo -n payload | python3 "$home/.claude/hooks/scan-guard.py" >/dev/null; rc=$?
eq "a .py forwarder passes the exit status back" 2 "$rc"
eq "a .sh forwarder run directly runs the machine-wide script with args and stdin" \
  "sh x payload" "$(echo -n payload | "$home/.claude/hooks/pre-compact-backup.sh" x)"
"$home/.claude/hooks/pre-compact-backup.sh" </dev/null >/dev/null; rc=$?
eq "a .sh forwarder passes the exit status back" 3 "$rc"
ok "a forwarder names its removal date" grep -q "2026-12-26" "$home/.claude/hooks/scan-guard.py"
no "a copy the user never had is not created" test -e "$home/.claude/hooks/rm-guard.py"
eq "the user's own hook files stay" "mine" "$(cat "$home/.claude/hooks/gitleaks-pre-commit.sh")"
ok "the replacement is logged" logged "replaced alice:~/.claude/hooks/scan-guard.py with a forwarder"
eq "the per-user entry is unwired, the user's own hook kept" '["my-own-hook"]' \
  "$(jq -c '[.hooks.PreToolUse[].hooks[].command]' "$home/.claude/settings.json")"
eq "the env block is kept" '{"MEMORY_API_KEY":"k"}' "$(jq -c '.env' "$home/.claude/settings.json")"
eq "settings.json stays 600" 600 "$(stat -c %a "$home/.claude/settings.json")"

mv "$AGENT_HOOKS_DIR/scan-guard.py" "$tmp/scan-guard.away"
echo '{}' | python3 "$home/.claude/hooks/scan-guard.py"; rc=$?
eq "a forwarder whose target is missing exits 0, never 2" 0 "$rc"
mv "$AGENT_HOOKS_DIR/pre-compact-backup.sh" "$tmp/pcb.away"
"$home/.claude/hooks/pre-compact-backup.sh" </dev/null; rc=$?
eq "a .sh forwarder whose target is missing exits 0" 0 "$rc"

: > "$LOG"
install_memory alice
no "a second run rewrites nothing" logged "replaced alice"

DRY_RUN=1; echo "old copy" > "$home/.claude/hooks/zsh-guard.py"; out="$(install_memory alice)"; DRY_RUN=0
eq "dry run: the copy is left" "old copy" "$(cat "$home/.claude/hooks/zsh-guard.py")"
ok "dry run: says what it would do" grep -q "\[dry-run\] memory:" <<<"$out"

# --- install_pi_agent_hooks --------------------------------------------------
pi="$home/.pi/agent"; ext="$pi/extensions/agent-hooks.js"
mkdir -p "$pi/extensions"
echo '{"defaultModel": "claude-opus-5-5", "theme": "dark"}' > "$pi/settings.json"
: > "$LOG"
install_pi_agent_hooks alice
eq "the extension link is made" "$AGENT_HOOKS_DIR/pi-extension.js" "$(readlink "$ext")"
eq "shellPath is agent-shell" "$AGENT_HOOKS_DIR/agent-shell" "$(jq -r '.shellPath' "$pi/settings.json")"
eq "the user's other Pi settings stay" '"claude-opus-5-5" "dark"' "$(jq -c '.defaultModel, .theme' "$pi/settings.json" | paste -sd' ')"
eq "pi-subagents' foreground children load the subagent entry" "[\"$AGENT_HOOKS_DIR/pi-subagent-extension.js\"]" \
  "$(jq -c '.subagents.defaultSubagentOnlyExtensions' "$pi/settings.json")"
ok "the subagent default is logged" logged "pi subagents.defaultSubagentOnlyExtensions += $AGENT_HOOKS_DIR/pi-subagent-extension.js for alice"
ok "the shellPath change is logged" logged "pi shellPath -> $AGENT_HOOKS_DIR/agent-shell for alice (was unset)"

: > "$LOG"
install_pi_agent_hooks alice
no "a second run changes nothing and logs nothing" test -s "$LOG"

jq '.shellPath = "/bin/bash"' "$pi/settings.json" > "$pi/s.tmp" && mv "$pi/s.tmp" "$pi/settings.json"
install_pi_agent_hooks alice
eq "a changed shellPath is put back" "$AGENT_HOOKS_DIR/agent-shell" "$(jq -r '.shellPath' "$pi/settings.json")"
ok "the old value is logged" logged "(was /bin/bash)"

ln -sfn "$AGENT_HOOKS_DIR/old-extension.js" "$ext"
install_pi_agent_hooks alice
eq "a link of ours to an old file is repointed" "$AGENT_HOOKS_DIR/pi-extension.js" "$(readlink "$ext")"
ln -sfn "$home/src/my-hooks.js" "$ext"
install_pi_agent_hooks alice
eq "a link of the user's own is left alone" "$home/src/my-hooks.js" "$(readlink "$ext")"
rm -f "$ext"; echo "// mine" > "$ext"
install_pi_agent_hooks alice
eq "a file of the user's own is left alone" "// mine" "$(cat "$ext")"
rm -f "$ext"

jq '.subagents = {"defaultSubagentOnlyExtensions": ["/home/alice/mine.ts"], "asyncByDefault": true}' "$pi/settings.json" > "$pi/s.tmp" \
  && mv "$pi/s.tmp" "$pi/settings.json"
: > "$LOG"
install_pi_agent_hooks alice
eq "a user's own subagent default keeps its entries, ours is added" \
  "[\"/home/alice/mine.ts\",\"$AGENT_HOOKS_DIR/pi-subagent-extension.js\"]" \
  "$(jq -c '.subagents.defaultSubagentOnlyExtensions' "$pi/settings.json")"
eq "the user's other subagent settings stay" "true" "$(jq -r '.subagents.asyncByDefault' "$pi/settings.json")"
: > "$LOG"
install_pi_agent_hooks alice
no "a present subagent entry is not added twice" test -s "$LOG"

mv "$AGENT_HOOKS_DIR/pi-subagent-extension.js" "$tmp/pi-subagent-extension.js.away"
jq 'del(.subagents)' "$pi/settings.json" > "$pi/s.tmp" && mv "$pi/s.tmp" "$pi/settings.json"
install_pi_agent_hooks alice
eq "no subagent default while the subagent entry is not installed" "null" "$(jq -r '.subagents' "$pi/settings.json")"
mv "$tmp/pi-subagent-extension.js.away" "$AGENT_HOOKS_DIR/pi-subagent-extension.js"
install_pi_agent_hooks alice

mv "$AGENT_HOOKS_DIR/agent-shell" "$tmp/agent-shell.away"
jq 'del(.shellPath)' "$pi/settings.json" > "$pi/s.tmp" && mv "$pi/s.tmp" "$pi/settings.json"
install_pi_agent_hooks alice
eq "no shellPath while agent-shell is not installed" "null" "$(jq -r '.shellPath' "$pi/settings.json")"
mv "$tmp/agent-shell.away" "$AGENT_HOOKS_DIR/agent-shell"

# wizard's hand-made claude-env.ts, exactly as it was on 2026-12-18.
cat > "$pi/extensions/claude-env.ts" <<'TS'
// Gives Pi the same environment Claude Code gets from the "env" block of
// ~/.claude/settings.json: agent-tool keys such as PAGES_API_KEY (homelab pages
// publish) and MEMORY_API_KEY (homelab memory). t3-provision-users writes them
// there, and only Claude Code reads that file, so Pi sessions lacked them.
// Reads the file once at load; a variable already set in the environment wins.
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

export default function claudeEnv(): void {
  let env: unknown;
  try {
    env = (JSON.parse(readFileSync(join(homedir(), ".claude", "settings.json"), "utf8")) as { env?: unknown }).env;
  } catch {
    return;
  }
  if (typeof env !== "object" || env === null) return;
  for (const [key, value] of Object.entries(env)) {
    if (typeof value === "string" && process.env[key] === undefined) process.env[key] = value;
  }
}
TS
: > "$LOG"
install_pi_agent_hooks alice
no "the known claude-env.ts is removed" test -e "$pi/extensions/claude-env.ts"
ok "its removal is logged" logged "removed alice:~/.pi/agent/extensions/claude-env.ts"
echo "// edited" > "$pi/extensions/claude-env.ts"
install_pi_agent_hooks alice
ok "an edited claude-env.ts is the user's and stays" test -e "$pi/extensions/claude-env.ts"
rm -f "$pi/extensions/claude-env.ts"

rm -f "$ext"; jq 'del(.shellPath)' "$pi/settings.json" > "$pi/s.tmp" && mv "$pi/s.tmp" "$pi/settings.json"
DRY_RUN=1; out="$(install_pi_agent_hooks alice)"; DRY_RUN=0
no "dry run: no link" test -L "$ext"
eq "dry run: no shellPath" "null" "$(jq -r '.shellPath' "$pi/settings.json")"
ok "dry run: says it would link" grep -q "\[dry-run\] pi agent-hooks extension link (create)" <<<"$out"
ok "dry run: says it would set shellPath" grep -q "\[dry-run\] pi shellPath -> $AGENT_HOOKS_DIR/agent-shell" <<<"$out"
jq 'del(.subagents)' "$pi/settings.json" > "$pi/s.tmp" && mv "$pi/s.tmp" "$pi/settings.json"
DRY_RUN=1; out="$(install_pi_agent_hooks alice)"; DRY_RUN=0
eq "dry run: no subagent default" "null" "$(jq -r '.subagents' "$pi/settings.json")"
ok "dry run: says it would add the subagent entry" grep -q "\[dry-run\] pi subagents.defaultSubagentOnlyExtensions += $AGENT_HOOKS_DIR/pi-subagent-extension.js for alice" <<<"$out"

mv "$home/.pi" "$tmp/pi.real"; ln -s "$tmp/pi.real" "$home/.pi"
: > "$LOG"
install_pi_agent_hooks alice
ok "a symlinked ~/.pi is refused" logged "is a symlink -> pi agent hooks for alice skipped"
rm "$home/.pi"; mv "$tmp/pi.real" "$home/.pi"

# --- disable_context7_plugin -------------------------------------------------
cat > "$home/.claude/settings.json" <<'JSON'
{"env": {"MEMORY_API_KEY": "k"}, "enabledPlugins": {"frontend-design@claude-plugins-official": true, "context7@claude-plugins-official": true}}
JSON
chmod 600 "$home/.claude/settings.json"
: > "$LOG"
disable_context7_plugin alice
eq "the context7 plugin is turned off, others kept" '{"frontend-design@claude-plugins-official":true,"context7@claude-plugins-official":false}' \
  "$(jq -c '.enabledPlugins' "$home/.claude/settings.json")"
eq "the env block is kept" '{"MEMORY_API_KEY":"k"}' "$(jq -c '.env' "$home/.claude/settings.json")"
eq "settings.json stays 600" 600 "$(stat -c %a "$home/.claude/settings.json")"
ok "logged" logged "turned off the context7 Claude plugin for alice"
: > "$LOG"
disable_context7_plugin alice
no "a second run logs nothing" test -s "$LOG"
echo '{"env": {}}' > "$home/.claude/settings.json"
before="$(cat "$home/.claude/settings.json")"
disable_context7_plugin alice
eq "no enabledPlugins: the file is untouched" "$before" "$(cat "$home/.claude/settings.json")"

# --- sync_user_mcp -----------------------------------------------------------
cat > "$AGENT_HOOKS_DIR/mcp_sync.py" <<PY
import os, sys
with open("$tmp/mcp-sync.args", "w") as f:
    f.write(" ".join(sys.argv[1:]) + "\n" + os.environ.get("HOME", "") + "\n" + os.environ.get("VAULT_TOKEN", "none") + "\n")
print("claude: added context7")
PY
restored=1
agent_state_restored() { [[ "$restored" == 1 ]]; }
CLAUDE_SESSIONS_RESTORED_DIR="$tmp/restored"; CLAUDE_SESSIONS_MCP_FILLED_DIR="$tmp/mcp-filled"
export AGENT_MCP_SYNC_UNIT="$tmp/agent-mcp-sync@.path"; touch "$AGENT_MCP_SYNC_UNIT" "$tmp/agent-mcp-sync@.timer"
systemctl() { echo "$*" >> "$tmp/systemctl"; }
: > "$LOG"; rm -f "$tmp/systemctl"
VAULT_TOKEN=admin-secret sync_user_mcp alice
eq "the sync runs for the user's home" "--home $home" "$(sed -n 1p "$tmp/mcp-sync.args")"
eq "with HOME set to it" "$home" "$(sed -n 2p "$tmp/mcp-sync.args")"
eq "with an emptied environment" "none" "$(sed -n 3p "$tmp/mcp-sync.args")"
ok "its output is logged per user" logged "alice: mcp: claude: added context7"
ok "the path unit is enabled" grep -qx "enable --now agent-mcp-sync@alice.path" "$tmp/systemctl"
ok "the hourly timer is enabled" grep -qx "enable --now agent-mcp-sync@alice.timer" "$tmp/systemctl"

rm -f "$tmp/mcp-sync.args" "$tmp/systemctl"
DRY_RUN=1; out="$(sync_user_mcp alice)"; DRY_RUN=0
eq "dry run: the sync runs with --dry-run" "--home $home --dry-run" "$(sed -n 1p "$tmp/mcp-sync.args")"
no "dry run: the path unit is not enabled" test -e "$tmp/systemctl"
ok "dry run: says it would enable it" grep -q "\[dry-run\] enable agent-mcp-sync@alice.path" <<<"$out"

rm -f "$tmp/mcp-sync.args"; restored=0
sync_user_mcp alice
no "before the session-store restore: no sync" test -e "$tmp/mcp-sync.args"
restored=1

# A home rebuilt from the session store holds ~/.claude.json and config.toml
# without their MCP secrets until an admin pass runs mcp-secrets fill. A sync
# before that would import the stripped entries into ~/.agents/mcp.json, and
# the sync after the fill would push them back over the filled secrets.
mkdir -p "$CLAUDE_SESSIONS_RESTORED_DIR"
echo "restored 2026-12-18T10:00:00Z" > "$CLAUDE_SESSIONS_RESTORED_DIR/alice"
rm -f "$tmp/mcp-sync.args" "$tmp/systemctl"; : > "$LOG"
sync_user_mcp alice
no "a rebuilt home waits for the MCP secret fill" test -e "$tmp/mcp-sync.args"
no "and its path unit is not enabled yet" test -e "$tmp/systemctl"
ok "the wait is logged" logged "alice: MCP sync waits for an admin pass to fill the MCP secrets"
mkdir -p "$CLAUDE_SESSIONS_MCP_FILLED_DIR"; date > "$CLAUDE_SESSIONS_MCP_FILLED_DIR/alice"
sync_user_mcp alice
ok "after the fill the rebuilt home syncs" test -e "$tmp/mcp-sync.args"
rm -f "$CLAUDE_SESSIONS_MCP_FILLED_DIR/alice" "$tmp/mcp-sync.args"
echo "already ingesting 2026-12-18T10:00:00Z" > "$CLAUDE_SESSIONS_RESTORED_DIR/alice"
sync_user_mcp alice
ok "a live home (already ingesting) syncs without a fill" test -e "$tmp/mcp-sync.args"

printf 'import sys\nprint("boom", file=sys.stderr)\nsys.exit(1)\n' > "$AGENT_HOOKS_DIR/mcp_sync.py"
: > "$LOG"
sync_user_mcp alice; rc=$?
eq "a failed sync still returns 0" 0 "$rc"
ok "a failed sync is warned" logged "WARN: MCP sync failed for alice"

echo "$pass passed, $fail failed"
[[ "$fail" == 0 ]]
