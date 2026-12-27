#!/usr/bin/env bash
# Checks install_t3_defaults in t3-provision-users.sh: the machine's T3 baseline
# lands in each user's ~/.t3/userdata/settings.json, and a value the user set
# in T3's Settings is never overwritten.
#
# Run: bash scripts/test-t3-provision-t3-defaults.sh
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/t3-provision-users.sh"

pass=0 fail=0
eq() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1 (want [$2] got [$3])"; fi; }

extract() {  # the text of one top-level function, from its name to its closing brace
  awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" {on=1} on {print} on && /^}/ {exit}' "$SCRIPT"
}
eval "$(extract install_t3_defaults)"
declare -F install_t3_defaults >/dev/null || { echo "FAIL: install_t3_defaults not found in $SCRIPT"; exit 1; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
printf '#!/usr/bin/env bash\n[[ "$1" == -u ]] && shift 2\n[[ "$1" == -- ]] && shift\nexec "$@"\n' > "$tmp/bin/runuser"
chmod +x "$tmp/bin/runuser"
export PATH="$tmp/bin:$PATH"
getent() { echo "$2:x:1000:1000::$tmp/home/$2:/bin/bash"; }
LOG="$tmp/log"; : > "$LOG"
log() { echo "$*" >> "$LOG"; }
DRY_RUN=0

settings() { echo "$tmp/home/$1/.t3/userdata/settings.json"; }
q() { jq -c "$2" "$(settings "$1")"; }

# --- a new user: no settings file, no ~/.t3 yet ------------------------------
mkdir -p "$tmp/home/new"
install_t3_defaults new
eq "new: thread groups on" true "$(q new .threadGroupsEnabled)"
eq "new: guest sharing on" true "$(q new .guestSharingEnabled)"
eq "new: Opus 5.5 at medium" '{"instanceId":"claudeAgent","model":"claude-opus-5-5","options":[{"id":"effort","value":"medium"}]}' "$(q new .defaultModelSelection)"
eq "new: Pi provider on" '{"driver":"pi","enabled":true,"config":{"binaryPath":"/usr/bin/pi"}}' "$(q new .providerInstances.pi)"
eq "new: logged" 1 "$(grep -c 't3 defaults set -> new' "$LOG")"

# --- a second run changes nothing and logs nothing ---------------------------
before="$(cat "$(settings new)")"
install_t3_defaults new
eq "rerun: file unchanged" "$before" "$(cat "$(settings new)")"
eq "rerun: nothing logged" 1 "$(grep -c 't3 defaults set -> new' "$LOG")"

# --- a user's own choices stay ----------------------------------------------
mkdir -p "$tmp/home/emo/.t3/userdata"
cat > "$(settings emo)" <<'JSON'
{"threadGroupsEnabled": false, "idleCompaction": "onReturn",
 "defaultModelSelection": {"instanceId": "claudeAgent", "model": "claude-opus-4-8"},
 "providerInstances": {"codex": {"driver": "codex", "enabled": false}}}
JSON
install_t3_defaults emo
eq "emo: own thread groups off kept" false "$(q emo .threadGroupsEnabled)"
eq "emo: own model kept whole" '{"instanceId":"claudeAgent","model":"claude-opus-4-8"}' "$(q emo .defaultModelSelection)"
eq "emo: other keys kept" '"onReturn"' "$(q emo .idleCompaction)"
eq "emo: other providers kept" '{"driver":"codex","enabled":false}' "$(q emo .providerInstances.codex)"
eq "emo: missing guest sharing added" true "$(q emo .guestSharingEnabled)"
eq "emo: missing Pi added" true "$(q emo .providerInstances.pi.enabled)"

# --- a Pi provider the user turned off stays off -----------------------------
mkdir -p "$tmp/home/anca/.t3/userdata"
echo '{"providerInstances": {"pi": {"driver": "pi", "enabled": false}}}' > "$(settings anca)"
install_t3_defaults anca
eq "anca: own Pi off kept" false "$(q anca .providerInstances.pi.enabled)"

# --- unreadable JSON is left alone and does not fail the reconcile -----------
mkdir -p "$tmp/home/broken/.t3/userdata"
echo '{not json' > "$(settings broken)"
install_t3_defaults broken; rc=$?
eq "broken: returns 0" 0 "$rc"
eq "broken: file untouched" '{not json' "$(cat "$(settings broken)")"
eq "broken: warned" 1 "$(grep -c 'WARN: t3 defaults failed for broken' "$LOG")"

# --- a linked ~/.t3 is skipped -----------------------------------------------
mkdir -p "$tmp/home/linked" "$tmp/elsewhere"
ln -s "$tmp/elsewhere" "$tmp/home/linked/.t3"
install_t3_defaults linked
eq "linked: nothing written" "" "$(ls -A "$tmp/elsewhere")"

echo "$pass passed, $fail failed"
[[ "$fail" == 0 ]]
