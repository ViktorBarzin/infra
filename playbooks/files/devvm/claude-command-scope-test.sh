#!/usr/bin/env bash
# Tests for claude-command-scope's systemd scope.
#
# iocost (devvm-iocost) shares the devvm disk by io.weight. An agent's Bash
# command must ask for IOWeight=50 so a person's tmux pane (default 100) is
# served first; on 2026-12-27 parallel agent builds stalled every person on the
# box. Hooks and the status line must stay unscoped (cheap and frequent).
set -uo pipefail
SCRIPT="$(cd "$(dirname "$0")" && pwd)/claude-command-scope"
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL %s\n     %s\n' "$1" "$2"; fail=$((fail+1)); }

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/run" "$tmp/home"
: > "$tmp/run/bus"
cat > "$tmp/bin/systemd-run" <<'SR'
#!/bin/bash
echo "$*" > "$SR_LOG"
while [[ "$1" != "--" ]]; do shift; done; shift
exec "$@"
SR
chmod +x "$tmp/bin/systemd-run"
snap="$tmp/home/.claude/shell-snapshots/snapshot-bash-1.sh"
mkdir -p "$(dirname "$snap")"; : > "$snap"

run() { env -i PATH="$tmp/bin:/usr/bin:/bin" HOME="$tmp/home" SHELL=/bin/bash \
  XDG_RUNTIME_DIR="$tmp/run" SR_LOG="$tmp/sr.log" sh "$SCRIPT" "$1"; }

rm -f "$tmp/sr.log"
out=$(run "source $snap && echo scoped")
log=$(cat "$tmp/sr.log" 2>/dev/null)
[ "$out" = scoped ] && ok "a Bash tool command runs and prints" || bad "a Bash tool command runs and prints" "got: $out"
case "$log" in
  *"--user --scope"*"-p IOWeight=50"*"-- /bin/bash -c"*) ok "a Bash tool command runs in a user scope with IOWeight=50" ;;
  *) bad "a Bash tool command runs in a user scope with IOWeight=50" "systemd-run argv: $log" ;;
esac

rm -f "$tmp/sr.log"
out=$(run "echo hook")
[ "$out" = hook ] && [ ! -e "$tmp/sr.log" ] && ok "a hook command is not scoped" || bad "a hook command is not scoped" "out=$out log=$(cat "$tmp/sr.log" 2>/dev/null)"

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
