#!/usr/bin/env bash
# Checks for t3-provision-users.sh's per-user tl-inbox wiring: the user-scope
# stdio MCP server `tl-inbox` that terminal-lobby's agent inbox ships
# (terminal-lobby specs/001-agent-inbox, research R6).
#
# Run: bash scripts/test-t3-provision-inbox.sh
#
# The provisioning script acts on the box when sourced, so this pulls
# install_inbox out of it by name and runs it against stand-ins for claude,
# runuser and agent_state_restored. The stand-in `claude mcp get` prints the
# same lines the real CLI printed on the devvm on 2026-10-01.
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/t3-provision-users.sh"

pass=0 fail=0
ok() { if "${@:2}"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }
no() { if "${@:2}"; then fail=$((fail+1)); echo "FAIL: $1"; else pass=$((pass+1)); fi; }
eq() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1 (want [$2] got [$3])"; fi; }

extract() {  # the text of one top-level function, from its name to its closing brace
  awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" {on=1} on {print} on && /^}/ {exit}' "$SCRIPT"
}
eval "$(extract install_inbox)"
declare -F install_inbox >/dev/null || { echo "FAIL: install_inbox not found"; exit 1; }
eval "$(extract install_inbox_thread_groups)"
declare -F install_inbox_thread_groups >/dev/null || { echo "FAIL: install_inbox_thread_groups not found"; exit 1; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fakebin="$tmp/bin"; mkdir -p "$fakebin" "$tmp/home"
export MCP_STATE="$tmp/mcp" ADDS="$tmp/adds" PATH="$fakebin:$PATH"

# claude stand-in. $MCP_STATE holds the user-scope tl-inbox entry as
# "stdio <command>"; absent means no entry. Every add is counted in $ADDS.
cat > "$fakebin/claude" <<'FAKE'
#!/usr/bin/env bash
[[ "$1" == mcp ]] || exit 1
case "$2" in
  get)
    [[ -s "$MCP_STATE" ]] || { echo "No MCP server named \"$3\"." >&2; exit 1; }
    read -r kind target < "$MCP_STATE"
    echo "$3:"
    echo "  Scope: User config (available in all your projects)"
    printf '  Type: %s\n  Command: %s\n  Args:\n  Environment:\n' "$kind" "$target" ;;
  add)
    echo add >> "$ADDS"
    [[ -s "$MCP_STATE" ]] && exit 1   # the real CLI refuses to clobber
    shift 2
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --scope) shift 2 ;;
        --) shift; echo "stdio $1" > "$MCP_STATE"; exit 0 ;;
        *) shift ;;                    # the server name
      esac
    done ;;
esac
FAKE
chmod +x "$fakebin/claude"

runuser() {                                 # runuser -u U -- CMD...
  shift 3
  if [[ "$1" == bash && "$2" == -lc ]]; then bash -c "$3"; else "$@"; fi
}
getent() { echo "alice:x:1001:1001::$tmp/home:/bin/bash"; }
log() { echo "$*" >> "$tmp/log"; }
run() { "$@"; }
agent_state_restored() { [[ -e "$tmp/restored" ]]; }

export DRY_RUN=0
export TL_INBOX_BIN="$tmp/tl-inbox"
reset() {
  rm -f "$MCP_STATE" "$ADDS" "$tmp/log" "$TL_INBOX_BIN"
  printf '#!/bin/sh\n' > "$TL_INBOX_BIN"; chmod +x "$TL_INBOX_BIN"
  touch "$tmp/restored"
  PATH="$fakebin:${PATH#"$fakebin:"}"
}
entry() { cat "$MCP_STATE" 2>/dev/null; }
adds() { wc -l < "$ADDS" 2>/dev/null | tr -d ' ' || echo 0; }

# --- package not installed: nothing to point at ------------------------------
# One log line per run says why, so "not installed" reads apart from "wired".
reset; rm -f "$TL_INBOX_BIN"; unset INBOX_MISSING_LOGGED
install_inbox alice
install_inbox bob
eq "no binary: no entry" "" "$(entry)"
eq "members.everyone-with-t3: no binary is logged once per run" "1" "$(grep -c "tl-inbox not installed at $TL_INBOX_BIN" "$tmp/log" 2>/dev/null || echo 0)"

# --- fresh user: the stdio entry ---------------------------------------------
reset
install_inbox alice
eq "members.everyone-with-t3: fresh user gets the stdio entry" "stdio $TL_INBOX_BIN" "$(entry)"
ok "fresh user: logged" grep -q "wired tl-inbox MCP" "$tmp/log"

# A second run finds the entry and adds nothing.
install_inbox alice
eq "rerun: entry unchanged" "stdio $TL_INBOX_BIN" "$(entry)"
eq "rerun: one add in total" "1" "$(adds)"

# --- an entry the user chose themselves is left alone ------------------------
reset
echo "stdio /home/alice/bin/my-inbox" > "$MCP_STATE"
install_inbox alice
eq "own entry: untouched" "stdio /home/alice/bin/my-inbox" "$(entry)"
no "own entry: no add attempted" test -s "$ADDS"

# --- before the session-store restore: wait, so ~/.claude.json is the store's -
reset; rm -f "$tmp/restored"
install_inbox alice
eq "not restored: no entry" "" "$(entry)"

# --- claude not on the user's PATH: warn, retry next run ----------------------
reset
mv "$fakebin/claude" "$tmp/claude.away"
PATH="$fakebin:/usr/bin:/bin"
install_inbox alice
mv "$tmp/claude.away" "$fakebin/claude"
eq "claude missing: no entry" "" "$(entry)"
ok "claude missing: warned" grep -q "WARN: claude not found for alice" "$tmp/log"

# --- add fails: warn, retry next run ------------------------------------------
reset
cat > "$fakebin/claude.fail" <<'FAKE'
#!/usr/bin/env bash
[[ "$2" == get ]] && exit 1
exit 1
FAKE
chmod +x "$fakebin/claude.fail"
mv "$fakebin/claude" "$tmp/claude.ok"; mv "$fakebin/claude.fail" "$fakebin/claude"
install_inbox alice
mv "$tmp/claude.ok" "$fakebin/claude"
ok "add fails: warned" grep -q "WARN: claude mcp add tl-inbox failed for alice" "$tmp/log"

# --- thread groups on in each member's T3 (inbox.new-thread-per-conversation) -
# T3 0.1.17-nightly.20261218 refuses t3_thread_group with capability_denied, and
# drops the group from a new thread, unless threadGroupsEnabled is true in the
# T3 home's userdata/settings.json, and it defaults to false. The step turns it
# on if absent; a member's own choice, on or off, is never rewritten.
ud="$tmp/home/.t3/userdata"; settings="$ud/settings.json"
treset() { rm -rf "$tmp/home/.t3" "$tmp/log"; }
tg() { jq -c '.threadGroupsEnabled' "$settings" 2>/dev/null; }
mode() { stat -c %a "$settings"; }

treset
install_inbox_thread_groups alice
no "inbox.new-thread-per-conversation: no T3 home yet, nothing written" test -e "$tmp/home/.t3"

treset; mkdir -p "$ud"
printf '{\n  "guestSharingEnabled": true,\n  "defaultThreadEnvMode": "local"\n}\n' > "$settings"; chmod 600 "$settings"
install_inbox_thread_groups alice
eq "inbox.new-thread-per-conversation: absent key is turned on" "true" "$(tg)"
eq "inbox.new-thread-per-conversation: other settings kept" '{"guestSharingEnabled":true,"defaultThreadEnvMode":"local","threadGroupsEnabled":true}' "$(jq -c . "$settings")"
eq "inbox.new-thread-per-conversation: file mode kept (600)" "600" "$(mode)"
ok "inbox.new-thread-per-conversation: logged" grep -q "turned on T3 thread groups for alice" "$tmp/log"
before="$(cat "$settings")"; rm -f "$tmp/log"
install_inbox_thread_groups alice
eq "inbox.new-thread-per-conversation: rerun leaves the file byte-identical" "$before" "$(cat "$settings")"
no "inbox.new-thread-per-conversation: rerun logs nothing" test -s "$tmp/log"

treset; mkdir -p "$ud"; echo '{"favorites": []}' > "$settings"; chmod 644 "$settings"
install_inbox_thread_groups alice
eq "inbox.new-thread-per-conversation: file mode kept (644)" "644" "$(mode)"

treset; mkdir -p "$ud"; printf '{\n  "threadGroupsEnabled": false\n}\n' > "$settings"
before="$(cat "$settings")"
install_inbox_thread_groups alice
eq "inbox.new-thread-per-conversation: a member who turned it off keeps it off" "$before" "$(cat "$settings")"

treset; mkdir -p "$ud"
install_inbox_thread_groups alice
eq "inbox.new-thread-per-conversation: no settings file yet, one is written" '{"threadGroupsEnabled":true}' "$(jq -c . "$settings")"
eq "inbox.new-thread-per-conversation: a new settings file is 600" "600" "$(mode)"

treset; mkdir -p "$ud"; echo '{"broken":' > "$settings"
install_inbox_thread_groups alice
eq "inbox.new-thread-per-conversation: malformed settings left alone" '{"broken":' "$(cat "$settings")"
ok "inbox.new-thread-per-conversation: malformed settings warned" grep -q "WARN: could not turn on T3 thread groups for alice" "$tmp/log"
eq "inbox.new-thread-per-conversation: no temp file left behind" "1" "$(find "$ud" -mindepth 1 | wc -l | tr -d ' ')"

treset; mkdir -p "$ud"; echo '{}' > "$settings"
export DRY_RUN=1
out="$(install_inbox_thread_groups alice)"
export DRY_RUN=0
eq "inbox.new-thread-per-conversation: dry run writes nothing" "{}" "$(cat "$settings")"
ok "inbox.new-thread-per-conversation: dry run says what it would do" grep -q "\[dry-run\] turn on T3 thread groups" <<<"$out"

# --- managed allow rules (scripts/workstation/managed-settings.json) ----------
# reply and contacts run in a Supervised Inbox thread without a click. send
# stays off the allow list: agent-api refuses a new conversation from a
# Supervised thread whatever the owner approves (supervised_no_new). It is not
# denied either, so a person's own full-access threads still start conversations.
MANAGED="$DIR/workstation/managed-settings.json"
allowed() { jq -e --arg t "$1" '.permissions.allow // [] | index($t) != null' "$MANAGED" >/dev/null; }
denied() { jq -e --arg t "$1" '.permissions.deny // [] | map(. as $r | select($t | startswith($r | sub("\\*$"; "")))) | length > 0' "$MANAGED" >/dev/null; }
valid() { jq -e . "$MANAGED" >/dev/null; }
ok "inbox.supervised: managed settings are valid JSON" valid
ok "inbox.supervised: reply is allowed" allowed mcp__tl-inbox__reply
ok "inbox.supervised: contacts is allowed" allowed mcp__tl-inbox__contacts
no "inbox.no-new-from-supervised: send is not allowed" allowed mcp__tl-inbox__send
no "inbox.no-new-from-supervised: send is not denied" denied mcp__tl-inbox__send
no "inbox.supervised: no wildcard allows the whole server" allowed mcp__tl-inbox
no "inbox.supervised: no wildcard allows the whole server (*)" allowed 'mcp__tl-inbox__*'
eq "managed settings: Artifact deny kept" '["Artifact","ArtifactComments","ArtifactData"]' "$(jq -c '.permissions.deny' "$MANAGED")"

# --- dry run mutates nothing --------------------------------------------------
reset
export DRY_RUN=1
out="$(install_inbox alice)"
export DRY_RUN=0
eq "dry run: no entry" "" "$(entry)"
ok "dry run: says what it would do" grep -q "\[dry-run\] wire tl-inbox MCP" <<<"$out"

echo "$pass passed, $fail failed"
[[ "$fail" == 0 ]]
