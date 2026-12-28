#!/usr/bin/env bash
# claude-command-scope, the CLAUDE_CODE_SHELL_PREFIX wrapper (2026-09-27).
#
# Claude Code hands the wrapper one argument: the command string, for Bash tool
# calls, hooks, the status line and stdio MCP server startups alike. Only a Bash
# tool call starts by sourcing a shell snapshot, and only those go into their
# conversation's systemd scope (agent-scope), so a test run or dev server is
# charged to that scope's 6G cap instead of the pane claude lives in.
set -uo pipefail
SUT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/playbooks/files/devvm/claude-command-scope"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fails=0 runs=0
check() { runs=$((runs+1)); if [[ "$1" == "$2" ]]; then echo "  ok   $3"; else echo "  FAIL $3"; echo "       want: $2"; echo "       got:  $1"; fails=$((fails+1)); fi; }

# An agent-scope that records how it was called and then runs the command, and
# a "user shell" that says which shell ran the string.
mkdir -p "$T/bin" "$T/run"
cat > "$T/bin/agent-scope" <<'SR'
#!/usr/bin/env bash
echo "$*" > "$SR_LOG"
shift 2
exec "$@"
SR
cat > "$T/usershell" <<'US'
#!/usr/bin/env bash
[[ "$1" == "-c" ]] && { echo "usershell"; exec bash -c "$2"; }
US
chmod +x "$T/bin/agent-scope" "$T/usershell"
: > "$T/run/bus"   # stands in for the socket; the wrapper tests with -e
export SR_LOG="$T/sr.log" PATH="$T/bin:$PATH" SHELL="$T/usershell"

# A snapshot named for neither bash nor zsh falls back to the user's $SHELL.
snap="source /home/x/.claude/shell-snapshots/snapshot-other-1-a.sh 2>/dev/null || true && eval 'echo hi'"

echo "== a Bash tool call runs in its conversation's scope, under the user's shell =="
rm -f "$SR_LOG"
out="$(XDG_RUNTIME_DIR="$T/run" CLAUDE_CODE_SESSION_ID=s1 "$SUT" "$snap")"
check "$out" $'usershell\nhi' "the command ran under the user's shell"
check "$(cat "$SR_LOG" 2>/dev/null)" "claude-s1 $$ $T/usershell -c $snap" "through agent-scope, named for the session, held by the caller"

echo "== the snapshot's shell runs it, whatever \$SHELL says =="
# CLAUDE_CODE_SHELL=/bin/bash (managed-settings.json) makes Claude write a
# snapshot-bash-* file; a bash snapshot fed to zsh breaks on its first line.
printf '#!/bin/bash\necho fake-$(basename "$0"); exec /bin/bash "$@"\n' > "$T/bin/zsh"
cp "$T/bin/zsh" "$T/bin/bash"; chmod +x "$T/bin/zsh" "$T/bin/bash"
out="$(XDG_RUNTIME_DIR="$T/nothere" "$SUT" "source /x/.claude/shell-snapshots/snapshot-bash-1-a.sh 2>/dev/null || true && eval 'echo hi'")"
check "$out" $'fake-bash\nhi' "a snapshot-bash-* call runs under bash"
out="$(XDG_RUNTIME_DIR="$T/nothere" SHELL=/bin/bash "$SUT" "source /x/.claude/shell-snapshots/snapshot-zsh-1-a.sh 2>/dev/null || true && eval 'echo hi'")"
check "$out" $'fake-zsh\nhi' "a snapshot-zsh-* call runs under zsh"
rm -f "$T/bin/zsh" "$T/bin/bash"

echo "== exit codes come back =="
XDG_RUNTIME_DIR="$T/run" "$SUT" "source /x/.claude/shell-snapshots/snapshot-other-1.sh; exit 7" >/dev/null
check "$?" "7" "a failing command's status reaches Claude"

echo "== a hook is not scoped and runs under bash =="
rm -f "$SR_LOG"
out="$(XDG_RUNTIME_DIR="$T/run" "$SUT" 'echo "$0"')"
check "$out" "bash" "a hook runs under bash -c"
check "$(cat "$SR_LOG" 2>/dev/null || echo none)" "none" "and never touches agent-scope"

echo "== with no user bus, a Bash tool call still runs =="
rm -f "$SR_LOG"
out="$(XDG_RUNTIME_DIR="$T/nothere" "$SUT" "$snap")"
check "$out" $'usershell\nhi' "it runs under the user's shell without a scope"
check "$(cat "$SR_LOG" 2>/dev/null || echo none)" "none" "and does not try agent-scope"

echo "== with XDG_RUNTIME_DIR unset, the user's own runtime dir is used =="
if [[ -e "/run/user/$(id -u)/bus" ]]; then
  rm -f "$SR_LOG"
  out="$(env -u XDG_RUNTIME_DIR "$SUT" "source /x/.claude/shell-snapshots/snapshot-other-1-a.sh 2>/dev/null || true && eval 'echo \$XDG_RUNTIME_DIR'")"
  check "$out" $'usershell\n'"/run/user/$(id -u)" "the scoped command sees the defaulted runtime dir"
  check "$(test -s "$SR_LOG" && echo scoped || echo none)" "scoped" "and went through agent-scope"
else
  echo "  skip no user manager for this uid"
fi

echo "== the user's agent-tool keys reach every command =="
H="$T/home"; mkdir -p "$H/.config/agents"
printf '# written by t3-provision-users\nMEMORY_API_KEY=mem-k\nPAGES_API_KEY=a=b\nlower=x\njunk\n' > "$H/.config/agents/keys.env"
chmod 600 "$H/.config/agents/keys.env"
out="$(HOME="$H" XDG_RUNTIME_DIR="$T/run" env -u MEMORY_API_KEY -u PAGES_API_KEY "$SUT" "source /x/.claude/shell-snapshots/snapshot-other-1.sh 2>/dev/null; echo \"\$MEMORY_API_KEY \$PAGES_API_KEY \${lower:-none}\"")"
check "$out" $'usershell\nmem-k a=b none' "a Bash tool call gets keys.env, assignments only"
out="$(HOME="$H" env -u MEMORY_API_KEY "$SUT" 'echo "$MEMORY_API_KEY"')"
check "$out" "mem-k" "a hook gets it too (auto-learn, skills)"
out="$(HOME="$H" MEMORY_API_KEY=from-env "$SUT" 'echo "$MEMORY_API_KEY"')"
check "$out" "from-env" "a variable already set wins"
out="$(HOME="$T/nohome" env -u MEMORY_API_KEY "$SUT" 'echo "${MEMORY_API_KEY:-unset}"')"
check "$out" "unset" "no keys.env: the command still runs"
printf 'ANTHROPIC_API_KEY=leak\nANTHROPIC_BASE_URL=http://x\nMEMORY_API_URL=mem-u\nPAGES_API_URL=pages-u\n' >> "$H/.config/agents/keys.env"
out="$(HOME="$H" env -u ANTHROPIC_API_KEY -u ANTHROPIC_BASE_URL -u MEMORY_API_URL -u PAGES_API_URL "$SUT" 'echo "${ANTHROPIC_API_KEY:-unset} ${ANTHROPIC_BASE_URL:-unset} $MEMORY_API_URL $PAGES_API_URL"')"
check "$out" "unset unset mem-u pages-u" "only the agent-tool key names are exported, never a name such as ANTHROPIC_API_KEY"
chmod 644 "$H/.config/agents/keys.env"
out="$(HOME="$H" env -u MEMORY_API_KEY "$SUT" 'echo "${MEMORY_API_KEY:-unset}"')"
check "$out" "unset" "a keys.env others can read is not used"

echo
(( fails == 0 )) && echo "all $runs passed" || { echo "$fails/$runs FAILED"; exit 1; }
