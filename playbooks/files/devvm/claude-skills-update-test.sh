#!/usr/bin/env bash
# Tests for claude-skills-update's reconcile and patch logic.
# Run: bash playbooks/files/devvm/claude-skills-update-test.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$HERE/claude-skills-update"

FAILS=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got [$2] want [$3]"; FAILS=$((FAILS + 1)); fi; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# A home whose lockfile lists three mattpocock skills and one of the user's
# own, with domain-modeling's folder missing (the 2026-11 state: the lock
# said installed, the folder was gone, and nothing ever reinstalled it).
make_home() {
  local home="$1"
  mkdir -p "$home/.agents/skills" "$home/.claude/skills"
  cat > "$home/.agents/.skill-lock.json" <<'JSON'
{"skills": {
  "grilling": {"source": "mattpocock/skills"},
  "teach": {"source": "mattpocock/skills"},
  "domain-modeling": {"source": "mattpocock/skills"},
  "file-issue": {"source": "viktor/own"}
}}
JSON
  for s in grilling teach; do
    mkdir -p "$home/.agents/skills/$s"
    echo "# $s" > "$home/.agents/skills/$s/SKILL.md"
    ln -s "../../.agents/skills/$s" "$home/.claude/skills/$s"
  done
}

# --- 1) a skill counts as installed only when its folder is there ----------
H1="$WORK/h1"; make_home "$H1"
check "lockfile lists all three matt skills" "$(matt_skills "$H1" | tr '\n' ' ')" "domain-modeling grilling teach "
check "only skills with a SKILL.md count as present" "$(present_matt_skills "$H1" | tr '\n' ' ')" "grilling teach "

# --- 2) a patch that no longer applies gets a fresh upstream copy ----------
pristine='line one
If possible, open the lesson file for the user by running a CLI command.
line three'
H2="$WORK/h2"; make_home "$H2"
SHARE="$WORK/share"; mkdir -p "$SHARE/u/patches"
# The live file still carries an OLD version of our edit, so the current patch
# applies neither forwards nor in reverse.
printf 'line one\nPush lessons to ~/code (old edit).\nline three\n' > "$H2/.agents/skills/teach/SKILL.md"
cat > "$SHARE/u/patches/teach.patch" <<'PATCH'
--- a/SKILL.md
+++ b/SKILL.md
@@ -1,3 +1,3 @@
 line one
-If possible, open the lesson file for the user by running a CLI command.
+Push lessons to ~/code/learn (new edit).
 line three
PATCH
REINSTALLED=""
# Stand-in for `npx skills add mattpocock/skills -s <name>`: writes upstream text.
reinstall_skill() { REINSTALLED="$REINSTALLED $2"; printf '%s\n' "$pristine" > "$3/.claude/skills/$2/SKILL.md"; }
chown() { :; }
PROBLEMS=""
apply_patches u "$H2"
check "the stale skill was reinstalled from upstream" "$REINSTALLED" " teach"
check "the new patch is applied after the reinstall" "$(sed -n 2p "$H2/.agents/skills/teach/SKILL.md")" "Push lessons to ~/code/learn (new edit)."
check "no problem is reported when the retry works" "$PROBLEMS" ""

# --- 3) a patch that fails even on fresh upstream text is still reported ---
H3="$WORK/h3"; make_home "$H3"
printf 'something else entirely\n' > "$H3/.agents/skills/teach/SKILL.md"
pristine='upstream rewrote the whole file'
REINSTALLED=""; PROBLEMS=""
apply_patches u "$H3"
check "it still tried a fresh copy once" "$REINSTALLED" " teach"
case "$PROBLEMS" in *"NO LONGER APPLIES"*) got=reported ;; *) got=silent ;; esac
check "a real conflict is reported" "$got" "reported"

# --- 4) an already-applied patch is left alone, no reinstall ---------------
H4="$WORK/h4"; make_home "$H4"
printf 'line one\nPush lessons to ~/code/learn (new edit).\nline three\n' > "$H4/.agents/skills/teach/SKILL.md"
REINSTALLED=""; PROBLEMS=""
apply_patches u "$H4"
check "an applied patch needs no reinstall" "$REINSTALLED" ""
check "and reports nothing" "$PROBLEMS" ""

# --- 5) an update with no problem logs only; a problem still posts --------
# Viktor, 2026-11-10: success and info go to the log, failures still post.
POSTED="$WORK/posted"
slack() { printf '%s\n' "$1" >> "$POSTED"; }
fetch_promoted() { echo grilling; }
export CLAUDE_SKILLS_USERS="u"
process_user() { note "u: content changed in grilling"; }
: > "$POSTED"; PROBLEMS=""  # main runs in a subshell, so REPORT stays empty here
out=$( (main) 2>&1 )
check "a clean update does not post to Slack" "$(cat "$POSTED")" ""
case "$out" in *"u: content changed in grilling"*) got=logged ;; *) got=missing ;; esac
check "and the change is in the log" "$got" "logged"
process_user() { problem "u: teach patch NO LONGER APPLIES"; }
: > "$POSTED"; PROBLEMS=""  # main runs in a subshell, so REPORT stays empty here
(main) >/dev/null 2>&1
case "$(cat "$POSTED")" in *"needs a look"*"NO LONGER APPLIES"*) got=posted ;; *) got=quiet ;; esac
check "a patch that no longer applies still posts" "$got" "posted"

# --- a new user has no ~/.claude/skills yet; the run makes it, as them ------
# (2026-12-16: ivanpetrov was skipped on his first run for want of the folder.)
H9="$WORK/h9"; mkdir -p "$H9/.claude"
as_user() { HOME="$H9" bash -c "$2"; }
ensure_skills_dir u "$H9"; rc=$?
check "missing skills dir is created" "$rc:$([ -d "$H9/.claude/skills" ] && echo dir)" "0:dir"
H10="$WORK/h10"; mkdir -p "$H10/.claude"; ln -s "$WORK/elsewhere" "$H10/.claude/skills"
as_user() { HOME="$H10" bash -c "$2"; }
ensure_skills_dir u "$H10"
check "a skills symlink is left alone" "$([ -L "$H10/.claude/skills" ] && echo link)" "link"

# --- every user's upstream skills install for Claude Code and Codex ----------
# With two harnesses the CLI keeps the real copy in ~/.agents/skills, which Pi
# and Codex read, and links ~/.claude/skills/<name> to it (plan P5). A user's
# own agents file still overrides the default.
SHARE="$WORK/share-agents"; mkdir -p "$SHARE/v"
PROBLEMS=""
agent_args nobody
check "the default installs for both agents" "$AGENT_ARGS" " -a claude-code -a codex"
printf '# only claude\nclaude-code\n' > "$SHARE/v/agents"
agent_args v
check "a user's agents file still wins" "$AGENT_ARGS" " -a claude-code"

# --- the CLI's Pi links into ~/.agents/skills are dropped -------------------
# `skills update` reinstalls with -y and no -a, so the CLI targets every agent
# it detects, Pi included, and links ~/.pi/agent/skills/<name> into
# ~/.agents/skills, which Pi already reads: Pi then loads the skill twice.
H11="$WORK/h11"; mkdir -p "$H11/.agents/skills/grilling" "$H11/.pi/agent/skills" "$H11/elsewhere/mine"
echo '# g' > "$H11/.agents/skills/grilling/SKILL.md"
echo '# m' > "$H11/elsewhere/mine/SKILL.md"
ln -s ../../../.agents/skills/grilling "$H11/.pi/agent/skills/grilling"
ln -s "$H11/elsewhere/mine" "$H11/.pi/agent/skills/mine"
mkdir -p "$H11/.pi/agent/skills/own"; echo '# o' > "$H11/.pi/agent/skills/own/SKILL.md"
ln -s ../../../.agents/skills/gone "$H11/.pi/agent/skills/gone"
as_user() { HOME="$H11" bash -c "$2"; }
REPORT=""
drop_pi_skill_links u "$H11" >/dev/null
check "a Pi link into ~/.agents/skills is dropped" "$([ -L "$H11/.pi/agent/skills/grilling" ] && echo kept || echo gone)" "gone"
check "the skill itself stays" "$(cat "$H11/.agents/skills/grilling/SKILL.md")" "# g"
check "a Pi link elsewhere stays" "$([ -L "$H11/.pi/agent/skills/mine" ] && echo kept)" "kept"
check "a real Pi skill folder stays" "$([ -d "$H11/.pi/agent/skills/own" ] && echo kept)" "kept"
check "a dangling link of the CLI's shape stays (no skill to duplicate)" "$([ -L "$H11/.pi/agent/skills/gone" ] && echo kept)" "kept"
case "$REPORT" in *"u: dropped Pi's duplicate link to 'grilling'"*) got=noted ;; *) got="$REPORT" ;; esac
check "the drop is noted" "$got" "noted"
H12="$WORK/h12"; mkdir -p "$H12/.pi/agent" "$WORK/target12"; ln -s "$WORK/target12" "$H12/.pi/agent/skills"
mkdir -p "$H12/.agents/skills/x"; echo '# x' > "$H12/.agents/skills/x/SKILL.md"; ln -s "$H12/.agents/skills/x" "$WORK/target12/x"
drop_pi_skill_links u "$H12" >/dev/null
check "a symlinked ~/.pi/agent/skills is left alone" "$([ -L "$WORK/target12/x" ] && echo kept)" "kept"

[ "$FAILS" -eq 0 ] && echo "all passed" || { echo "$FAILS failed"; exit 1; }
