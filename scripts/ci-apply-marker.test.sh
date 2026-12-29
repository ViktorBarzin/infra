#!/usr/bin/env bash
# Unit tests for scripts/ci-apply-marker (infra#286): the base an infra apply
# pipeline diffs from, the stacks still pending, and when the marker moves.
# Each case builds a throwaway git repo and a fake kubectl that keeps the
# ConfigMap in a file, so nothing touches the cluster or this checkout.
#
#   bash scripts/ci-apply-marker.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
source "$HERE/ci-apply-marker"

fails=0 passes=0
ok() { passes=$((passes + 1)); echo "ok   $1"; }
bad() { fails=$((fails + 1)); echo "FAIL $1"; [ $# -gt 1 ] && printf '     %s\n' "${@:2}"; }
eq() { # name want got
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want: $(printf %q "$2")" "got:  $(printf %q "$3")"; fi
}

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
CM="$T/cm.json" # the ConfigMap's .data, or absent
KC_FAIL=""      # set to make every kubectl call fail (API down)

# Fake kubectl: get / apply of the one ConfigMap, nothing else.
kc() {
  [ -n "$KC_FAIL" ] && { echo "connection refused" >&2; return 1; }
  case "$*" in
    *"get configmap $MARKER_CM --ignore-not-found -o json")
      [ -f "$CM" ] && jq -n --slurpfile d "$CM" '{data: $d[0]}'
      return 0 ;;
    *"create configmap $MARKER_CM "*"--dry-run=client -o json")
      # Build the manifest from the --from-literal=key=value arguments.
      local a j='{}'
      for a in "$@"; do
        case "$a" in --from-literal=*) a=${a#--from-literal=}; j=$(jq -c --arg k "${a%%=*}" --arg v "${a#*=}" '.[$k] = $v' <<<"$j") ;; esac
      done
      jq -n --argjson d "$j" '{kind: "ConfigMap", data: $d}'
      return 0 ;;
    *"apply -f -")
      jq '.data' >"$CM"
      return 0 ;;
    *) echo "unexpected kubectl $*" >&2; return 1 ;;
  esac
}

commit() { # stack-file content message
  mkdir -p "$(dirname "$1")"
  echo "$2" >"$1"
  git add -A && git commit -qm "$3"
  git rev-parse HEAD
}

mkrepo() {
  rm -rf "$T/r" "$CM" && mkdir -p "$T/r" && cd "$T/r" || exit 1
  git init -q -b master .
  git config user.name Human && git config user.email human@example.com
  mkdir -p stacks/a stacks/b stacks/c
  touch stacks/a/terragrunt.hcl stacks/b/terragrunt.hcl stacks/c/terragrunt.hcl
  BASE=$(commit stacks/a/main.tf 1 base)
  A=$(commit stacks/a/main.tf 2 "push A changes stack a") # its pipeline is killed
  B=$(commit stacks/b/main.tf 2 "push B changes stack b")
}

# --- base: from the last good apply, or nothing ------------------------------
mkrepo
echo "{\"sha\": \"$BASE\", \"pending\": \"\"}" >"$CM"
eq "base: the marker when it is an ancestor of HEAD" "$BASE" "$(stage_base "$B" 2>/dev/null)"
# The killed run's stack a is in the range, as well as this run's stack b.
eq "changed: the killed run's stack is in the range" "stacks/a/main.tf stacks/b/main.tf" "$(changed_files "$BASE" "$B" | tr '\n' ' ' | sed 's/ $//')"

rm -f "$CM"
eq "base: no marker -> fails, never guesses" "1" "$(stage_base "$B" >/dev/null 2>&1; echo $?)"

echo "{\"sha\": \"$B\", \"pending\": \"\"}" >"$CM"
eq "base: a marker ahead of HEAD (a restarted older pipeline) -> fails" "1" "$(stage_base "$A" >/dev/null 2>&1; echo $?)"

# A marker that is not in master at all (history rewritten), with a working
# fetch: fail. Run in a copy whose origin is a bare clone of it.
echo '{"sha": "0123456789012345678901234567890123456789", "pending": ""}' >"$CM"
rm -rf "$T/r.git" "$T/r2" && git clone -q --bare . "$T/r.git" && cp -r . "$T/r2"
eq "base: a marker not in history -> fails" "1" "$(cd "$T/r2" && git remote add origin "file://$T/r.git" && { stage_base "$B" >/dev/null 2>&1; echo $?; })"

KC_FAIL=1
eq "base: the API does not answer -> fails, never guesses" "1" "$(stage_base "$B" >/dev/null 2>&1; echo $?)"
KC_FAIL=""

# --- changed_files: every commit in the range, not only the tree diff --------
# A killed run may have applied stack c at C1 before C2 put it back; the tree
# diff shows no change to c, but live may hold C1, so c is applied again.
mkrepo
commit stacks/c/main.tf 2 "change c" >/dev/null
C2=$(commit stacks/c/main.tf "" "put c back")
eq "changed: a change undone later in the range still counts" "stacks/c/main.tf" "$(changed_files "$B" "$C2" | tr '\n' ' ' | sed 's/ $//')"

# --- pending stacks -----------------------------------------------------------
mkrepo
echo "{\"sha\": \"$A\", \"pending\": \"b gone c\"}" >"$CM"
eq "pending: listed stacks that still exist" "b c" "$(stage_pending "$B" | tr '\n' ' ' | sed 's/ $//')"
# A restarted older pipeline (HEAD behind the marker) must not apply pending
# stacks from its stale tree.
echo "{\"sha\": \"$B\", \"pending\": \"b c\"}" >"$CM"
eq "pending: none when the marker is not an ancestor of HEAD" "" "$(stage_pending "$A")"
rm -f "$CM"
eq "pending: none without a marker" "" "$(stage_pending "$B")"
KC_FAIL=1
eq "pending: the API does not answer -> fails" "1" "$(stage_pending "$B" >/dev/null 2>&1; echo $?)"
KC_FAIL=""

# --- save: the marker moves, the failed stacks stay pending -------------------
mkrepo
owned_stacks() { echo "${STUB_OWNED:-}"; }
echo " b" >.platform_failed; echo " c a" >.app_failed; : >.held_stacks
STUB_OWNED=a CI_PIPELINE_NUMBER=7 stage_save "$B" >/dev/null 2>&1
eq "save: marker -> this pipeline's commit" "$B" "$(jq -r .sha "$CM")"
eq "save: failed stacks stay pending; a rails-owned one does not" "b c" "$(jq -r .pending "$CM")"
eq "save: names the pipeline" "7" "$(jq -r .pipeline "$CM")"

# A stack the maintenance gate held back (cloudflared) stays pending too.
: >.platform_failed; : >.app_failed; echo cloudflared >.held_stacks
STUB_OWNED="" stage_save "$B" >/dev/null 2>&1
eq "save: held stacks stay pending" "cloudflared" "$(jq -r .pending "$CM")"

# The rails could not revert a held bump (mode stuck) and took its stacks off
# the apply lists: they stay pending.
: >.held_stacks; echo stuck >.rails_mode; echo c >.rails_stacks
stage_save "$B" >/dev/null 2>&1
eq "save: a stuck Renovate bump's stacks stay pending" "c" "$(jq -r .pending "$CM")"
rm -f .rails_mode .rails_stacks

# All applied: nothing pending.
: >.platform_failed; : >.app_failed; : >.held_stacks
stage_save "$B" >/dev/null 2>&1
eq "save: all applied -> nothing pending" "" "$(jq -r .pending "$CM")"

# Never backwards: a restarted older pipeline leaves a newer marker alone.
stage_save "$A" >/dev/null 2>&1
eq "save: never moves the marker back" "$B" "$(jq -r .sha "$CM")"

# --- shallow clones: CI clones master at depth 2 -------------------------------
# A pushed merge brings its side parent in as a shallow boundary commit, which
# git log shows as a root (the whole tree changed). changed_files deepens first.
rm -rf "$T/o" "$T/s"; mkdir -p "$T/o" && cd "$T/o" || exit 1
git init -q -b master . && git config user.name H && git config user.email h@x
mkdir -p stacks/a stacks/b stacks/c modules/m && touch stacks/a/x stacks/b/x stacks/c/x modules/m/x
git add -A && git commit -qm base
git checkout -qb side && echo 1 >stacks/b/x && git commit -qam "side changes b"
git checkout -q master && echo 1 >stacks/a/x && git commit -qam "master changes a"
P1=$(git rev-parse HEAD)
git merge -q --no-edit side && M=$(git rev-parse HEAD)
git clone -q --depth 2 "file://$T/o" "$T/s" 2>/dev/null; cd "$T/s" || exit 1
eq "shallow: the side parent is a boundary before deepening" "yes" "$(shallow_in_range "$P1" "$M" && echo yes || echo no)"
eq "shallow: a merge range lists only what changed" "stacks/b/x" "$(changed_files "$P1" "$M" | tr '\n' ' ' | sed 's/ $//')"
# A fetch that fails while looking for the marker fails the step.
cd "$T" && rm -rf "$T/s"; git clone -q --depth 1 "file://$T/o" "$T/s" 2>/dev/null; cd "$T/s" || exit 1
git remote set-url origin "file://$T/nowhere"
OLD=$(git -C "$T/o" rev-list --max-parents=0 HEAD)
echo "{\"sha\": \"$OLD\", \"pending\": \"\"}" >"$CM"
eq "shallow: a failed fetch for the marker fails" "1" "$(stage_base "$M" >/dev/null 2>&1; echo $?)"
eq "shallow: a failed fetch while deepening fails" "1" "$(changed_files "$OLD" "$M" >/dev/null 2>&1; echo $?)"

# Woodpecker clones the GitHub mirror, which can lag, and ci-run then fetches
# Forgejo master at depth 2. The mirror's commit J already holds the marker MK,
# but the depth-2 fetch makes J a boundary, so MK is here yet not reachable
# from HEAD until a deeper fetch (pipeline #9141, 2026-12-28).
rm -rf "$T/o" "$T/s"; mkdir -p "$T/o" && cd "$T/o" || exit 1
git init -q -b master . && git config user.name H && git config user.email h@x
mkdir -p stacks/a && touch stacks/a/x && git add -A && git commit -qm base
git checkout -qb side && echo 1 >stacks/a/s && git add -A && git commit -qm "side work"
git checkout -q master && echo 1 >stacks/a/x && git commit -qam "applied" && MK=$(git rev-parse HEAD)
git checkout -q side && git merge -q --no-edit master && git branch -q mirror
git checkout -q master && git checkout -qb land && echo 2 >stacks/a/l && git add -A && git commit -qm "land"
git merge -q --no-edit mirror && H=$(git rev-parse HEAD) && git checkout -q master && git reset -q --hard "$H"
git clone -q --depth 2 --branch mirror "file://$T/o" "$T/s" 2>/dev/null; cd "$T/s" || exit 1
git fetch -q --depth=2 origin master && git checkout -q --detach FETCH_HEAD
echo "{\"sha\": \"$MK\", \"pending\": \"\"}" >"$CM"
eq "shallow: a marker hidden behind a depth-2 boundary is found" "$MK" "$(stage_base "$H" 2>/dev/null)"

# --- followers: cloudflared and cloud follow a pending stack's host change ----
# Run N changes a host in stack web and applies cloudflared and cloud after
# it, but web fails and stays pending. Run N+1 diffs from N's commit, so the
# host line is outside its range; when web applies there, cloudflared and
# cloud must follow it again (they read the live Ingresses).
mkrepo
owned_stacks() { echo ""; }
mkdir -p stacks/web stacks/cloud stacks/cloudflared
touch stacks/web/terragrunt.hcl stacks/cloud/terragrunt.hcl stacks/cloudflared/terragrunt.hcl
W0=$(commit stacks/web/main.tf 'name = "web"' "web stack")
W1=$(commit stacks/web/main.tf '  host = "web.example.com"' "web: new host")
echo "{\"sha\": \"$W0\", \"pending\": \"\"}" >"$CM"
eq "followers: a host line in the range -> cloudflared and cloud" "cloudflared cloud" "$(stage_followers "$W0" "$W1" | tr '\n' ' ' | sed 's/ $//')"
# Run N (base W0, head W1): web fails.
echo "$W0" >.apply_base; echo " web" >.app_failed; : >.platform_failed; : >.held_stacks
stage_save "$W1" >/dev/null 2>&1
eq "save: a new pending stack records the base it is pending since" "web $W0" "$(jq -r .pending_since "$CM" | cut -d' ' -f1,2)"
FIRST=$(jq -r .pending_since "$CM" | cut -d' ' -f3)
eq "save: and when it went pending" "yes" "$([ "$FIRST" -gt 1700000000 ] 2>/dev/null && echo yes)"
W2=$(commit stacks/a/main.tf 3 "unrelated change")
eq "followers: a pending stack's host change since its base -> cloudflared and cloud" "cloudflared cloud" "$(stage_followers "$W1" "$W2" | tr '\n' ' ' | sed 's/ $//')"
# Run N+1 (base W1) fails web again: it keeps its first base.
echo "$W1" >.apply_base
stage_save "$W2" >/dev/null 2>&1
sleep 1
stage_save "$W2" >/dev/null 2>&1
eq "save: a stack still pending keeps the base and time it first went pending at" "web $W0 $FIRST" "$(jq -r .pending_since "$CM")"
# Metrics for the Pushgateway: how many stacks are pending, the oldest's age.
eq "metrics: count and oldest age" "ci_pending_stacks 1
ci_oldest_pending_seconds 100" "$(stage_metrics "$((FIRST + 100))" | grep -v '^#')"
# web applies: nothing pending, no followers from it any more.
: >.app_failed
stage_save "$W2" >/dev/null 2>&1
eq "save: nothing pending -> no pending_since" "" "$(jq -r .pending_since "$CM")"
eq "followers: none once nothing is pending" "" "$(stage_followers "$W2" "$W2")"
# A pending stack whose change since its base touched no route or host.
echo " a" >.app_failed; echo "$W2" >.apply_base
stage_save "$W2" >/dev/null 2>&1
W3=$(commit stacks/a/main.tf 4 "a again")
eq "followers: a pending stack without a host change -> none" "" "$(stage_followers "$W2" "$W3")"
# A pending stack with no recorded base (a marker from before pending_since):
# its change cannot be read, so the followers apply.
echo "{\"sha\": \"$W2\", \"pending\": \"web\"}" >"$CM"
eq "followers: a pending stack without a recorded base -> both apply" "cloudflared cloud" "$(stage_followers "$W2" "$W3" | tr '\n' ' ' | sed 's/ $//')"
rm -f .apply_base .app_failed .platform_failed .held_stacks

eq "metrics: nothing pending -> zero" "ci_pending_stacks 0
ci_oldest_pending_seconds 0" "$(echo '{"sha": "x", "pending": ""}' >"$CM"; stage_metrics 2000000000 | grep -v '^#')"

# --- unapplied: what drift-detection leaves out --------------------------------
# The marker's pending stacks, plus every stack the range marker..head changes
# directly or through a module it uses: those wait for the next scheduled run.
mkrepo
mkdir -p modules/kubernetes/m stacks/d
touch stacks/d/terragrunt.hcl
echo 'source = "../../modules/kubernetes/m"' >stacks/d/main.tf
M0=$(commit modules/kubernetes/m/main.tf 1 "module m")
M1=$(commit modules/kubernetes/m/main.tf 2 "module m changes")
M2=$(commit stacks/a/main.tf 9 "a changes")
echo "{\"sha\": \"$M0\", \"pending\": \"c\"}" >"$CM"
eq "unapplied: pending + changed since the marker + module consumers" "a c d" "$(stage_unapplied "$M2" | tr '\n' ' ' | sed 's/ $//')"

# The flow of infra#286: A's run is killed (no save), the next run diffs
# from the last good apply and applies both stacks.
mkrepo
echo "{\"sha\": \"$BASE\", \"pending\": \"\"}" >"$CM"
base=$(stage_base "$B" 2>/dev/null)
eq "flow: B's pipeline applies a and b" "a b" "$(changed_files "$base" "$B" | grep '^stacks/' | cut -d/ -f2 | sort -u | tr '\n' ' ' | sed 's/ $//')"

echo
echo "$passes passed, $fails failed"
[ "$fails" -eq 0 ]
