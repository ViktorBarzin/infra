#!/usr/bin/env bash
# Tests for claude-command-scope's hand-off to agent-scope.
#
# A Bash tool command goes to agent-scope with its conversation's name,
# claude-<CLAUDE_CODE_SESSION_ID>, and the claude pid, so every command of one
# conversation shares one scope (agent-scope-test.sh tests the scope itself).
# Hooks and the status line stay unscoped (cheap and frequent).
set -uo pipefail
SCRIPT="$(cd "$(dirname "$0")" && pwd)/claude-command-scope"
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL %s\n     %s\n' "$1" "$2"; fail=$((fail+1)); }

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/run" "$tmp/home"
: > "$tmp/run/bus"
cat > "$tmp/bin/agent-scope" <<'AS'
#!/bin/bash
echo "name=$1 agent=$2" >> "$AS_LOG"
shift 2
exec "$@"
AS
chmod +x "$tmp/bin/agent-scope"
snap="$tmp/home/.claude/shell-snapshots/snapshot-bash-1.sh"
mkdir -p "$(dirname "$snap")"; : > "$snap"

# run SESSION COMMAND: the wrapper as claude starts it; $tmp/caller holds the
# pid of its parent, which stands in for claude.
run() { bash -c 'echo $$ > "$0/caller"; env -i PATH="$0/bin:/usr/bin:/bin" HOME="$0/home" SHELL=/bin/bash \
  XDG_RUNTIME_DIR="$0/run" AS_LOG="$0/as.log" ${1:+CLAUDE_CODE_SESSION_ID="$1"} sh "$3" "$2"; :' "$tmp" "$1" "$2" "$SCRIPT"; }

rm -f "$tmp/as.log"
a=$(run sess-1 "source $snap && echo one"); pa=$(cat "$tmp/caller")
b=$(run sess-1 "source $snap && echo two"); pb=$(cat "$tmp/caller")
[ "$a $b" = "one two" ] && ok "Bash tool commands run and print" || bad "Bash tool commands run and print" "got: $a $b"
log=$(cat "$tmp/as.log" 2>/dev/null)
[ "$log" = "name=claude-sess-1 agent=$pa
name=claude-sess-1 agent=$pb" ] \
  && ok "two commands of one conversation ask for the same scope, held by the claude pid" \
  || bad "two commands of one conversation ask for the same scope, held by the claude pid" "agent-scope calls: $log"

rm -f "$tmp/as.log"
run sess-2 "source $snap && true"
log=$(cat "$tmp/as.log" 2>/dev/null)
case "$log" in "name=claude-sess-2 "*) ok "another conversation asks for its own scope" ;; *) bad "another conversation asks for its own scope" "$log" ;; esac

rm -f "$tmp/as.log"
run "" "source $snap && true"
log=$(cat "$tmp/as.log" 2>/dev/null)
case "$log" in "name= "*) ok "without a session id, agent-scope gets no name (a scope of its own)" ;; *) bad "without a session id, agent-scope gets no name" "$log" ;; esac

rm -f "$tmp/as.log"
out=$(run sess-1 "echo hook")
[ "$out" = hook ] && [ ! -e "$tmp/as.log" ] && ok "a hook command is not scoped" || bad "a hook command is not scoped" "out=$out log=$(cat "$tmp/as.log" 2>/dev/null)"

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
