#!/usr/bin/env bash
# Checks install_pi_defaults in t3-provision-users.sh: each user's
# ~/.pi/agent/settings.json starts on Opus 5.5 at thinking level medium, and a
# model or thinking level the user saved is never overwritten.
#
# Run: bash scripts/test-t3-provision-pi-defaults.sh
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/t3-provision-users.sh"

pass=0 fail=0
eq() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1 (want [$2] got [$3])"; fi; }

extract() {  # the text of one top-level function, from its name to its closing brace
  awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" {on=1} on {print} on && /^}/ {exit}' "$SCRIPT"
}
eval "$(extract install_pi_defaults)"
declare -F install_pi_defaults >/dev/null || { echo "FAIL: install_pi_defaults not found in $SCRIPT"; exit 1; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
printf '#!/usr/bin/env bash\n[[ "$1" == -u ]] && shift 2\n[[ "$1" == -- ]] && shift\nexec "$@"\n' > "$tmp/bin/runuser"
chmod +x "$tmp/bin/runuser"
export PATH="$tmp/bin:$PATH"
getent() { echo "$2:x:1000:1000::$tmp/home/$2:/bin/bash"; }
LOG="$tmp/log"; : > "$LOG"
log() { echo "$*" >> "$LOG"; }
DRY_RUN=0

settings() { echo "$tmp/home/$1/.pi/agent/settings.json"; }
q() { jq -c "$2" "$(settings "$1")"; }

# --- a new user: ~/.pi/agent exists, no settings file ------------------------
mkdir -p "$tmp/home/new/.pi/agent"
install_pi_defaults new
eq "new: Opus 5.5 at medium" '["anthropic","claude-opus-5-5","medium"]' \
  "$(q new '[.defaultProvider, .defaultModel, .defaultThinkingLevel]')"
eq "new: logged" 1 "$(grep -c 'pi default set -> new' "$LOG")"

# --- a second run changes nothing and logs nothing ---------------------------
before="$(cat "$(settings new)")"
install_pi_defaults new
eq "rerun: file unchanged" "$before" "$(cat "$(settings new)")"
eq "rerun: nothing logged" 1 "$(grep -c 'pi default set -> new' "$LOG")"

# --- a user's own choices stay ----------------------------------------------
mkdir -p "$tmp/home/emo/.pi/agent"
echo '{"defaultModel": "claude-sonnet-5-5", "defaultThinkingLevel": "high", "theme": "dark"}' > "$(settings emo)"
install_pi_defaults emo
eq "emo: own model and level kept, no provider paired" '[null,"claude-sonnet-5-5","high","dark"]' \
  "$(q emo '[.defaultProvider, .defaultModel, .defaultThinkingLevel, .theme]')"

# --- dry run writes nothing and names the level ------------------------------
mkdir -p "$tmp/home/dry/.pi/agent"
out="$(DRY_RUN=1 install_pi_defaults dry)"
eq "dry: no file" "" "$(ls -A "$tmp/home/dry/.pi/agent")"
eq "dry: says medium" "[dry-run] pi defaults (opus 5.5, medium) -> dry" "$out"

echo "$pass passed, $fail failed"
[[ "$fail" == 0 ]]
