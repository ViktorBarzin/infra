#!/usr/bin/env bash
# Checks sync_full_name in t3-provision-users.sh: the account's GECOS full name
# follows roster.yaml's full_name, because agent-api's inbox shows its first
# word as the display name (terminal-lobby spec 001-agent-inbox,
# contacts.every-member).
#   - a differing name is written with usermod -c
#   - an equal name, or a row without full_name ("-"), changes nothing
#   - a dry run changes nothing
#   - an account getent cannot find (a dry run's new user) does not stop the
#     run under set -euo pipefail
#
# Run: bash scripts/test-t3-provision-full-name.sh
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/t3-provision-users.sh"

pass=0 fail=0
eq() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1 (want [$2] got [$3])"; fi; }

extract() {
  awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" {on=1} on {print} on && /^}/ {exit}' "$SCRIPT"
}
eval "$(extract sync_full_name)"
declare -F sync_full_name >/dev/null || { echo "FAIL: sync_full_name not found in $SCRIPT"; exit 1; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
CALLS="$tmp/calls"

# GECOS is the stand-in /etc/passwd field; MISSING makes getent fail.
sync() {  # sync DRY_RUN GECOS USER FULL_NAME
  : > "$CALLS"
  bash -euo pipefail -c "$(declare -f sync_full_name)
    log() { :; }
    run() { if [[ \"\$DRY_RUN\" == 1 ]]; then :; else \"\$@\"; fi; }
    getent() { [[ '$2' == MISSING ]] && return 2; echo \"\$2:x:1000:1000:$2:/home/\$2:/bin/bash\"; }
    usermod() { printf '%s|' \"\$@\" >> '$CALLS'; }
    DRY_RUN=$1
    sync_full_name \"\$@\"" _ "$3" "$4"
  echo "rc=$?"
}

eq "differing name: written" "rc=0" "$(sync 0 wizard wizard 'Viktor Barzin')"
eq "differing name: usermod -c" "-c|Viktor Barzin|wizard|" "$(cat "$CALLS")"
eq "empty GECOS: written" "rc=0" "$(sync 0 '' emo 'Emil Barzin')"
eq "empty GECOS: usermod -c" "-c|Emil Barzin|emo|" "$(cat "$CALLS")"
eq "equal name: ok" "rc=0" "$(sync 0 'Ivan Petrov' ivanpetrov 'Ivan Petrov')"
eq "equal name: no usermod" "" "$(cat "$CALLS")"
eq "no full_name: ok" "rc=0" "$(sync 0 wizard wizard -)"
eq "no full_name: no usermod" "" "$(cat "$CALLS")"
eq "dry run: ok" "rc=0" "$(sync 1 wizard wizard 'Viktor Barzin')"
eq "dry run: no usermod" "" "$(cat "$CALLS")"
eq "unknown account under set -e: run continues" "rc=0" "$(sync 1 MISSING newuser 'New User')"

echo "pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
