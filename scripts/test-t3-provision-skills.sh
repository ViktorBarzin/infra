#!/usr/bin/env bash
# Checks link_claude_skills in t3-provision-users.sh: every skill in a user's
# ~/.agents/skills, the folder Pi and Codex read, gets a ~/.claude/skills link
# for Claude Code; a real skill folder found only in ~/.claude/skills moves to
# ~/.agents/skills (never over one already there); a link of ours whose skill
# is gone is dropped. Nothing is ever deleted.
#
# Run: bash scripts/test-t3-provision-skills.sh
#
# The provisioning script acts on the box when sourced, so this pulls the
# function out of it by name and runs it against throwaway homes, with a
# runuser stand-in that just runs the command.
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
eval "$(extract link_claude_skills)"
declare -F link_claude_skills >/dev/null || { echo "FAIL: link_claude_skills not found in $SCRIPT"; exit 1; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
printf '#!/usr/bin/env bash\n[[ "$1" == -u ]] && shift 2\n[[ "$1" == -- ]] && shift\nexec "$@"\n' > "$tmp/bin/runuser"
chmod +x "$tmp/bin/runuser"
export PATH="$tmp/bin:$PATH"
LOG="$tmp/log"; : > "$LOG"
log() { echo "$*" >> "$LOG"; }
logged() { grep -qF -- "$1" "$LOG"; }
HOME_DIR=""
getent() { echo "alice:x:1001:1001::$HOME_DIR:/bin/bash"; }
DRY_RUN=0

skill() { mkdir -p "$1"; echo "# $2" > "$1/SKILL.md"; }
newhome() {
  HOME_DIR="$tmp/$1"; mkdir -p "$HOME_DIR/.claude/skills" "$HOME_DIR/.agents/skills"
}

# --- every skill in ~/.agents/skills gets a Claude link -----------------------
newhome a
skill "$HOME_DIR/.agents/skills/grilling" grilling
skill "$HOME_DIR/.agents/skills/teach" teach
mkdir -p "$HOME_DIR/.agents/skills/not-a-skill"            # no SKILL.md
skill "$tmp/elsewhere/lesson" lesson
ln -s "$tmp/elsewhere/lesson" "$HOME_DIR/.agents/skills/lesson"   # a link to a skill counts
ln -s ../../.agents/skills/teach "$HOME_DIR/.claude/skills/teach" # already linked
link_claude_skills alice
eq "a new skill is linked relative to ~/.agents" "../../.agents/skills/grilling" "$(readlink "$HOME_DIR/.claude/skills/grilling")"
eq "a skill that is itself a link is linked too" "../../.agents/skills/lesson" "$(readlink "$HOME_DIR/.claude/skills/lesson")"
ok "Claude reads the linked skill" test -f "$HOME_DIR/.claude/skills/grilling/SKILL.md"
no "a folder with no SKILL.md is not linked" test -e "$HOME_DIR/.claude/skills/not-a-skill"
eq "an existing link is kept" "../../.agents/skills/teach" "$(readlink "$HOME_DIR/.claude/skills/teach")"
ok "the link is logged" logged "linked ~/.claude/skills/grilling for alice"
: > "$LOG"; link_claude_skills alice
eq "a second run changes nothing" "" "$(cat "$LOG")"

# --- a real folder only in ~/.claude/skills moves, then is linked --------------
newhome b
skill "$HOME_DIR/.claude/skills/cluster-health" cluster-health
echo extra > "$HOME_DIR/.claude/skills/cluster-health/notes.md"
: > "$LOG"; link_claude_skills alice
ok "the folder now lives in ~/.agents/skills" test -f "$HOME_DIR/.agents/skills/cluster-health/notes.md"
ok "~/.claude/skills holds a link in its place" test -L "$HOME_DIR/.claude/skills/cluster-health"
eq "Claude gets a link to the moved folder" "../../.agents/skills/cluster-health" "$(readlink "$HOME_DIR/.claude/skills/cluster-health")"
ok "the move is logged" logged "moved ~/.claude/skills/cluster-health to ~/.agents/skills for alice"

# A user with no ~/.agents/skills yet (Ivan): it is made for the move.
HOME_DIR="$tmp/c"; mkdir -p "$HOME_DIR/.claude/skills"
skill "$HOME_DIR/.claude/skills/grill-me" grill-me
link_claude_skills alice
ok "~/.agents/skills is made when missing" test -f "$HOME_DIR/.agents/skills/grill-me/SKILL.md"
eq "and the skill is linked back" "../../.agents/skills/grill-me" "$(readlink "$HOME_DIR/.claude/skills/grill-me")"

# --- a clash keeps both copies and logs it -------------------------------------
newhome d
skill "$HOME_DIR/.claude/skills/teach" "claude copy"
skill "$HOME_DIR/.agents/skills/teach" "agents copy"
: > "$LOG"; link_claude_skills alice
eq "the Claude copy stays where it is" "# claude copy" "$(cat "$HOME_DIR/.claude/skills/teach/SKILL.md")"
no "and is still a folder, not a link" test -L "$HOME_DIR/.claude/skills/teach"
eq "the ~/.agents copy is untouched" "# agents copy" "$(cat "$HOME_DIR/.agents/skills/teach/SKILL.md")"
ok "the clash is logged" logged "teach is in both ~/.claude/skills and ~/.agents/skills for alice"

# --- a link of ours to a skill that is gone is dropped; others stay ------------
newhome e
ln -s ../../.agents/skills/gone "$HOME_DIR/.claude/skills/gone"
ln -s /nowhere/else "$HOME_DIR/.claude/skills/theirs"
: > "$LOG"; link_claude_skills alice
no "our dangling link is removed" test -L "$HOME_DIR/.claude/skills/gone"
ok "a dangling link of the user's own stays" test -L "$HOME_DIR/.claude/skills/theirs"
ok "the removal is logged" logged "dropped ~/.claude/skills/gone for alice"

# --- hidden entries and files are left alone ------------------------------------
newhome f
mkdir -p "$HOME_DIR/.claude/skills/.backup/x"; echo '# x' > "$HOME_DIR/.claude/skills/.backup/x/SKILL.md"
echo '{}' > "$HOME_DIR/.claude/skills/.manager.json"
link_claude_skills alice
ok "a hidden folder stays in ~/.claude/skills" test -d "$HOME_DIR/.claude/skills/.backup/x"
no "and is not moved" test -e "$HOME_DIR/.agents/skills/.backup"

# --- symlinked parents are refused, as elsewhere in the provisioner ------------
HOME_DIR="$tmp/g"; mkdir -p "$HOME_DIR/.claude" "$tmp/other/skills"
ln -s "$tmp/other" "$HOME_DIR/.agents"
skill "$HOME_DIR/.claude/skills/x" x
: > "$LOG"; link_claude_skills alice
ok "a symlinked ~/.agents is refused" logged "is a symlink"
ok "and nothing moved through it" test -d "$HOME_DIR/.claude/skills/x"
no "and nothing landed in the link's target" test -e "$tmp/other/skills/x"
HOME_DIR="$tmp/h"; mkdir -p "$HOME_DIR/.claude" "$HOME_DIR/.agents/skills" "$tmp/wiz-skills"
ln -s "$tmp/wiz-skills" "$HOME_DIR/.claude/skills"
skill "$HOME_DIR/.agents/skills/y" y
link_claude_skills alice
no "a symlinked ~/.claude/skills gets no links" test -e "$tmp/wiz-skills/y"

# --- no ~/.claude yet: nothing is made -----------------------------------------
HOME_DIR="$tmp/i"; mkdir -p "$HOME_DIR/.agents/skills"; skill "$HOME_DIR/.agents/skills/z" z
link_claude_skills alice
no "a user without ~/.claude gets no skills folder there" test -e "$HOME_DIR/.claude"

# --- a user with ~/.claude but no skills folder gets one -----------------------
HOME_DIR="$tmp/j"; mkdir -p "$HOME_DIR/.claude" "$HOME_DIR/.agents/skills"; skill "$HOME_DIR/.agents/skills/z" z
link_claude_skills alice
eq "~/.claude/skills is made and linked" "../../.agents/skills/z" "$(readlink "$HOME_DIR/.claude/skills/z")"

# --- dry run touches nothing ---------------------------------------------------
newhome k
skill "$HOME_DIR/.claude/skills/m" m
skill "$HOME_DIR/.agents/skills/n" n
out="$(DRY_RUN=1 link_claude_skills alice)"
no "dry run moves nothing" test -e "$HOME_DIR/.agents/skills/m"
no "dry run links nothing" test -e "$HOME_DIR/.claude/skills/n"
case "$out" in *"[dry-run] move ~/.claude/skills/m"*"[dry-run] link ~/.claude/skills/n"*) got=said ;; *) got="$out" ;; esac
eq "dry run says what it would do" said "$got"

# --- the reconcile calls it for every roster user ------------------------------
ok "the per-user loop calls link_claude_skills" grep -qE '^  link_claude_skills "\$os_user"$' "$SCRIPT"

echo "t3-provision skills: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
