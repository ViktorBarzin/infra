#!/usr/bin/env bash
# Checks for t3-provision-users.sh's part in the shared agent hooks: it writes
# no machine-wide agent file (the playbook is their only writer since
# 2026-12-19), it leaves the per-user forwarders alone (install_memory), and
# it keeps the Pi extension link and shellPath (install_pi_agent_hooks), the
# shared Pi packages such as the web tools (install_pi_packages), and
# the per-user MCP sync (sync_user_mcp). The one-shot migrations of 2026-12
# are gone (plan P8).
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
for fn in mkdir_as write_as install_memory install_pi_agent_hooks install_pi_packages sync_user_mcp; do
  eval "$(extract "$fn")"
  declare -F "$fn" >/dev/null || { echo "FAIL: $fn not found in $SCRIPT"; exit 1; }
done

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

# --- no machine-wide agent file ----------------------------------------------
# playbooks/devvm.yml installs the hook scripts, the org policy and the
# rendered hook files; a second writer here once put an older copy back.
code="$(grep -vE '^[[:space:]]*#' "$SCRIPT")"
for path in /etc/claude-code /etc/codex /etc/pi; do
  no "the provisioner names no path under $path" grep -qF "$path" <<<"$code"
done
for fn in sync_agent_hooks sync_managed_config sync_codex_requirements sync_pi_org_policy \
          managed_agent_hooks_live retire_user_hook_copies disable_context7_plugin; do
  no "the provisioner has no $fn" grep -qE "(^|[^[:alnum:]_])$fn([^[:alnum:]_]|$)" <<<"$code"
done
# One-shot migrations done in every roster home by 2026-12-19 (plan P8).
for gone in claude-env.ts PI_CLAUDE_ENV_TS_SHA256 plugins/claude-memory "10-homelab 20-execution" "5e) per-user agent skills"; do
  no "the provisioner no longer carries $gone" grep -qF -- "$gone" "$SCRIPT"
done
no "the provisioner takes no agent-hooks tree from origin/master" grep -qF 'agent-hooks.committed"' <<<"$(grep -F 'committed' <<<"$code" | grep -v 'rm -rf')"

HOOKS_SRC="$tmp/src"; cp -r "$HOOKS" "$HOOKS_SRC"; rm -rf "$HOOKS_SRC/__pycache__"
AGENT_HOOKS_DIR="$tmp/libexec/agent-hooks"; mkdir -p "$AGENT_HOOKS_DIR"
for f in "$HOOKS_SRC"/*; do [[ -f "$f" && "${f##*/}" != test_* ]] && cp -p "$f" "$AGENT_HOOKS_DIR/"; done
snapshot() { (cd "$AGENT_HOOKS_DIR" && find . -printf '%p %m %s\n' | sort && cat ./* 2>/dev/null | sha256sum); }
hooks_before="$(snapshot)"

# --- install_memory: the forwarders and the user's settings stay ------------
# The 21 one-line forwarders in homes stay (plan D4): a Claude session from
# before 2026-12-19 still calls them, and each exits 0 when its target is gone.
install_agent_keys() { :; }
mkdir -p "$home/.claude/hooks" "$home/.claude/plugins/claude-memory"   # left alone now
fwd='#!/usr/bin/env python3
# Forwarder to the machine-wide agent hook (t3-provision-users install_memory); remove after 2026-12-26.'
printf '%s\n' "$fwd" > "$home/.claude/hooks/scan-guard.py"
echo "mine" > "$home/.claude/hooks/gitleaks-pre-commit.sh"
cat > "$home/.claude/settings.json" <<JSON
{"env": {"MEMORY_API_KEY": "k"},
 "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "my-own-hook"}]}]}}
JSON
chmod 644 "$home/.claude/settings.json"
cp "$home/.claude/settings.json" "$tmp/user-settings.before"
: > "$LOG"
install_memory alice
eq "a forwarder is left as it is" "$fwd" "$(cat "$home/.claude/hooks/scan-guard.py")"
eq "the user's own hook files stay" "mine" "$(cat "$home/.claude/hooks/gitleaks-pre-commit.sh")"
ok "the user's settings stay" cmp -s "$tmp/user-settings.before" "$home/.claude/settings.json"
eq "settings.json becomes 600" 600 "$(stat -c %a "$home/.claude/settings.json")"
ok "a plugin dir is not the provisioner's business" test -d "$home/.claude/plugins/claude-memory"
no "no line about the managed hooks" logged "managed agent hooks"

DRY_RUN=1; out="$(install_memory alice)"; DRY_RUN=0
ok "dry run: says what it would do" grep -q "\[dry-run\] memory:" <<<"$out"
no "dry run: names no plugin" grep -qi "plugin" <<<"$out"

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

# A claude-env.ts in Pi's extensions is the user's file now.
echo "// mine" > "$pi/extensions/claude-env.ts"
install_pi_agent_hooks alice
ok "a claude-env.ts is left alone" test -e "$pi/extensions/claude-env.ts"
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

eq "install_memory and install_pi_agent_hooks write nothing into the agent hooks directory" \
  "$hooks_before" "$(snapshot)"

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
# --- install_pi_packages -----------------------------------------------------
# A fake pi that records its arguments and HOME, and adds the source to
# settings.json as `pi install` does.
cat > "$tmp/bin/fake-pi" <<'SH'
#!/usr/bin/env bash
echo "$HOME $*" >> "$PI_ARGS"
[[ "$1" == install ]] || exit 0
[[ -n "${PI_FAIL:-}" ]] && exit 1
f="$HOME/.pi/agent/settings.json"
jq --arg s "$2" '.packages = ((.packages // []) + [$s])' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
SH
chmod +x "$tmp/bin/fake-pi"
PI_BIN="$tmp/bin/fake-pi"; export PI_ARGS="$tmp/pi.args"
PI_SHARED_PACKAGES=(npm:pi-web-access)
echo '{"theme": "dark", "packages": ["npm:pi-fabric"]}' > "$pi/settings.json"
: > "$LOG"; rm -f "$PI_ARGS"
install_pi_packages alice
eq "pi install runs as the user, in the user's home" "$home install npm:pi-web-access" "$(cat "$PI_ARGS")"
eq "the package joins the user's own" '["npm:pi-fabric","npm:pi-web-access"]' "$(jq -c '.packages' "$pi/settings.json")"
ok "the install is logged" logged "pi package npm:pi-web-access installed for alice"

: > "$LOG"; rm -f "$PI_ARGS"
install_pi_packages alice
no "a package already listed is not installed again" test -e "$PI_ARGS"
no "and nothing is logged" test -s "$LOG"

echo '{"packages": [{"source": "npm:pi-web-access", "skills": []}]}' > "$pi/settings.json"
install_pi_packages alice
no "a package listed in the object form counts as listed" test -e "$PI_ARGS"

echo '{}' > "$pi/settings.json"
: > "$LOG"
PI_FAIL=1 install_pi_packages alice; rc=$?
eq "a failed install still returns 0" 0 "$rc"
ok "a failed install is warned" logged "WARN: pi install npm:pi-web-access failed for alice"

rm -f "$PI_ARGS"
out="$(DRY_RUN=1 install_pi_packages alice)"
ok "dry run: says what it would install" grep -qF "[dry-run] pi install npm:pi-web-access for alice" <<<"$out"
no "dry run: installs nothing" test -e "$PI_ARGS"

PI_BIN="$tmp/bin/no-such-pi"
install_pi_packages alice; rc=$?
eq "without pi on the box it does nothing and returns 0" 0 "$rc"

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
