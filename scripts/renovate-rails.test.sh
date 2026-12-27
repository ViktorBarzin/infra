#!/usr/bin/env bash
# Unit tests for scripts/renovate-rails: the parts that decide what the rails
# act on (pending commits, stacks, trailers, ignore entries, gate allowlist,
# revert commit, marker base). Each case builds a throwaway git repo, so the
# tests touch neither the cluster nor this checkout.
#
#   bash scripts/renovate-rails.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/.." && pwd)
RAILS="$HERE/renovate-rails"
# shellcheck source=/dev/null
source "$RAILS"

fails=0 passes=0
ok() { passes=$((passes + 1)); echo "ok   $1"; }
bad() { fails=$((fails + 1)); echo "FAIL $1"; [ $# -gt 1 ] && printf '     %s\n' "${@:2}"; }
eq() { # name want got
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want: $(printf %q "$2")" "got:  $(printf %q "$3")"; fi
}

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# A repo with two stacks, a renovate commit per stack, a human commit and an
# ignore list, laid out like the infra repo.
mkrepo() {
  rm -rf "$T/r" && mkdir -p "$T/r" && cd "$T/r" || exit 1
  git init -q -b master .
  git config user.name Human && git config user.email human@example.com
  mkdir -p stacks/app stacks/chart renovate stacks/docsonly
  touch stacks/app/terragrunt.hcl stacks/chart/terragrunt.hcl
  echo 'tag: v1.0.0' >stacks/app/values.yaml
  echo 'version = "1.0.0"' >stacks/chart/main.tf
  printf '{\n  "packageRules": []\n}\n' >renovate/ignored-versions.json
  git add -A && git commit -qm base
  BASE=$(git rev-parse HEAD)
  echo 'tag: v1.1.0' >stacks/app/values.yaml
  git add -A
  git -c user.name='Renovate Bot' -c user.email=renovate-bot@viktorbarzin.me commit -qm "app: bump ghcr.io/x/app v1.0.0 -> v1.1.0

Why: upstream released.

Renovate-Dep: docker ghcr.io/x/app v1.1.0
"
  R1=$(git rev-parse HEAD)
  echo 'note' >stacks/app/verify.sh
  git add -A && git commit -qm "human: verify script only"
  H1=$(git rev-parse HEAD)
  echo 'version = "1.2.0"' >stacks/chart/main.tf
  git add -A
  git -c user.name='Renovate Bot' -c user.email=renovate-bot@viktorbarzin.me commit -qm "chart: bump chart 1.0.0 -> 1.2.0

Renovate-Dep: helm chart 1.2.0
Renovate-Dep: docker example/sidecar sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
"
  R2=$(git rev-parse HEAD)
}

# --- pending_commits ---------------------------------------------------------
mkrepo
eq "pending: both renovate commits, oldest first" "$R1 $R2" "$(pending_commits "$BASE" HEAD | tr '\n' ' ' | sed 's/ $//')"
eq "pending: range starts after the marker" "$R2" "$(pending_commits "$H1" HEAD | tr '\n' ' ' | sed 's/ $//')"
git revert --no-edit "$R1" >/dev/null
eq "pending: a reverted renovate commit is no longer pending" "$R2" "$(pending_commits "$BASE" HEAD | tr '\n' ' ' | sed 's/ $//')"

# --- renovate_pushed_commits (infra#197) --------------------------------------
# A renovate-bot push counts its own commits, never a human commit in range.
mkrepo
eq "pushed: trailer commits only, the human one left out" "$R1 $R2" "$(renovate_pushed_commits "$BASE" HEAD "$R2" | tr '\n' ' ' | sed 's/ $//')"
eq "pushed: the pushed commit counts without a trailer" "$R1 $H1 $R2" "$(renovate_pushed_commits "$BASE" HEAD "$H1" | tr '\n' ' ' | sed 's/ $//')"

# --- commit_stacks -----------------------------------------------------------
mkrepo
eq "stacks: renovate commit -> its stack" "app" "$(commit_stacks "$R1")"
eq "stacks: verify.sh-only commit applies nothing" "" "$(commit_stacks "$H1")"
eq "stacks: chart commit" "chart" "$(commit_stacks "$R2")"

# --- commit_deps -------------------------------------------------------------
eq "deps: one trailer" "docker ghcr.io/x/app v1.1.0" "$(commit_deps "$R1")"
eq "deps: two trailers" "2" "$(commit_deps "$R2" | wc -l | tr -d ' ')"
eq "deps: helm datasource detected" "yes" "$(commits_have_helm "$R1" "$R2" && echo yes || echo no)"
eq "deps: docker-only commit is not a chart change" "no" "$(commits_have_helm "$R1" && echo yes || echo no)"

# --- ignore entries ----------------------------------------------------------
f=renovate/ignored-versions.json
add_ignore_entries "$f" "$R2" "test reason" || bad "add_ignore_entries returned non-zero"
eq "ignore: two rules appended" "2" "$(jq '.packageRules | length' "$f")"
eq "ignore: version pin uses matchNewValue" '{"description":"test reason","matchDatasources":["helm"],"matchPackageNames":["chart"],"matchNewValue":"1.2.0","enabled":false}' "$(jq -c '.packageRules[0]' "$f")"
eq "ignore: digest pin disables digest updates for the package" '{"description":"test reason","matchDatasources":["docker"],"matchPackageNames":["example/sidecar"],"matchUpdateTypes":["digest"],"enabled":false}' "$(jq -c '.packageRules[1]' "$f")"
git checkout -q -- "$f"
eq "ignore: a commit without trailers adds nothing and fails" "1 0" "$(add_ignore_entries "$f" "$H1" x >/dev/null 2>&1; echo "$? $(jq '.packageRules|length' "$f")")"
eq "ignore: the real repo file stays valid JSON with packageRules" "array" "$(jq -r '.packageRules|type' "$REPO/renovate/ignored-versions.json")"

# --- revert_commit -----------------------------------------------------------
mkrepo
revert_commit fail "$R2" "chart failed its verify checks" "Snapshot: none" >/dev/null 2>&1 || bad "revert_commit fail returned non-zero"
eq "revert: tree back to the old version" 'version = "1.0.0"' "$(cat stacks/chart/main.tf)"
eq "revert: ignore entries in the same commit" "renovate/ignored-versions.json stacks/chart/main.tf" "$(git show --name-only --format= HEAD | sort | tr '\n' ' ' | sed 's/ $//')"
eq "revert: message names the reverted commit" "This reverts commit $R2." "$(git log -1 --format=%B | grep '^This reverts commit')"
eq "revert: authored by the CI identity" "ci@viktorbarzin.me" "$(git log -1 --format=%ae)"
eq "revert: subject" "Revert \"chart: bump chart 1.0.0 -> 1.2.0\"" "$(git log -1 --format=%s)"
eq "revert: not pending any more" "$R1" "$(pending_commits "$BASE" HEAD | tr '\n' ' ' | sed 's/ $//')"
revert_commit hold "$R1" "gate held" "Snapshot: none" >/dev/null 2>&1 || bad "revert_commit hold returned non-zero"
eq "hold: no ignore entry for a held bump" "2" "$(jq '.packageRules|length' renovate/ignored-versions.json)"
eq "hold: tree back to the old version" "tag: v1.0.0" "$(cat stacks/app/values.yaml)"
if git log -1 --format=%B | grep -qi 'ci skip'; then bad "revert commits must not skip CI"; else ok "revert commits do not skip CI"; fi

# A revert that conflicts fails cleanly and leaves other uncommitted work alone.
mkrepo
echo 'tag: v1.1.0-human' >stacks/app/values.yaml && git commit -qam "human edits the same line"
echo "uncommitted" >stacks/chart/notes.txt
before=$(git rev-parse HEAD)
eq "conflict: revert_commit fails" "1" "$(revert_commit fail "$R1" x y >/dev/null 2>&1; echo $?)"
eq "conflict: no commit made" "$before" "$(git rev-parse HEAD)"
eq "conflict: tree as before" "tag: v1.1.0-human" "$(cat stacks/app/values.yaml)"
eq "conflict: unrelated uncommitted file kept" "uncommitted" "$(cat stacks/chart/notes.txt 2>/dev/null)"

# --- roll_forward ------------------------------------------------------------
# The rails reverted R1, then found the old version would not run: the bump
# goes back on and its ignore entry comes out, in one CI commit.
mkrepo
revert_commit fail "$R1" "app failed its verify checks" "Snapshot: none" >/dev/null 2>&1 || bad "revert_commit fail returned non-zero"
add_ignore_entries renovate/ignored-versions.json "$R2" "rails revert (commit ${R2:0:8})" && git commit -qam "another revert's entry"
roll_forward "$R1" "the previous version did not run after the rollback" >/dev/null 2>&1 || bad "roll_forward returned non-zero"
eq "roll forward: bump back on" "tag: v1.1.0" "$(cat stacks/app/values.yaml)"
eq "roll forward: its ignore entry removed, others kept" "chart example/sidecar" "$(jq -r '[.packageRules[].matchPackageNames[0]] | join(" ")' renovate/ignored-versions.json)"
eq "roll forward: authored by the CI identity" "ci@viktorbarzin.me" "$(git log -1 --format=%ae)"
eq "roll forward: subject" "Roll forward \"app: bump ghcr.io/x/app v1.0.0 -> v1.1.0\"" "$(git log -1 --format=%s)"
if git log -1 --format=%B | grep -q '^This reverts commit'; then bad "roll forward: must not read as a revert of a Renovate commit"; else ok "roll forward: no 'This reverts commit' line"; fi
eq "roll forward: the Renovate commit stays handled (not pending)" "$R2" "$(pending_commits "$BASE" HEAD | tr '\n' ' ' | sed 's/ $//')"

# --- stack_namespaces --------------------------------------------------------
mkrepo
eq "namespaces: no verify.sh, no namespace in source -> stack name" "app" "$(stack_namespaces app)"
printf 'resource "kubernetes_namespace" "a" {\n  metadata {\n    name = "aiostreams"\n  }\n}\n' >stacks/app/aio.tf
printf 'resource "kubernetes_namespace" "s" {\n  metadata {\n    name = "servarr"\n  }\n}\n' >stacks/app/main.tf
eq "namespaces: no verify.sh -> namespaces read from the source, like the verify runner" "aiostreams servarr" "$(stack_namespaces app)"

# Backups the Proxmox host's nightly-chain runs are suspended CronJobs carrying
# backup.viktorbarzin.me/nightly-chain. They are still live backups, so the
# pre-apply snapshot must keep running them; other suspended ones are retired.
got=$(
  kc() { echo '{"items":[
    {"metadata":{"namespace":"dbaas","name":"postgresql-backup","annotations":{"backup.viktorbarzin.me/nightly-chain":"daily"}},"spec":{"suspend":true}},
    {"metadata":{"namespace":"dbaas","name":"retired-backup"},"spec":{"suspend":true}},
    {"metadata":{"namespace":"dbaas","name":"live-backup"},"spec":{"suspend":false}},
    {"metadata":{"namespace":"dbaas","name":"cleanup"},"spec":{}}]}'; }
  stack_namespaces() { echo dbaas; }
  snapshot_targets 0 dbaas | tr '\n' ' '
)
eq "snapshots: nightly-chain backups count though suspended, retired ones do not" "dbaas/live-backup dbaas/postgresql-backup " "$got"
# Several push pipelines see the same pending Renovate commit; the second
# must wait on the first one's snapshot Job, not start another copy.
SHA=0e592ce59aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
got=$(
  kc() {
    case "$*" in
      "get job -n garage -l renovate-rails/commit=$SHA -o json") echo '{"items":[
        {"metadata":{"name":"rails-garage-backup-0e592ce-5096","creationTimestamp":"2026-12-27T01:31:36Z"},"status":{"conditions":[{"type":"Failed","status":"True"}]}},
        {"metadata":{"name":"rails-garage-backup-0e592ce-4806","creationTimestamp":"2026-12-27T01:26:46Z"},"status":{}},
        {"metadata":{"name":"rails-other-backup-0e592ce-1111","creationTimestamp":"2026-12-27T01:40:00Z"},"status":{}}]}' ;;
      "get job -n garage rails-garage-backup-0e592ce-4806 "*) echo "Complete " ;;
      "create "*) echo "CREATED" >>"$T/created" ;;
      *) : ;;
    esac
  }
  cj_location() { echo nfs:/x; }
  log() { :; }
  cd "$T" && rm -f created && run_snapshots "$SHA" garage/garage-backup >/dev/null
  echo "rc=$? $(cat .rails_snapshots | cut -d' ' -f1) created=$(cat created 2>/dev/null | wc -l)"
)
eq "snapshots: a Job another pipeline started for the commit is reused, a failed one is not" "rc=0 garage/rails-garage-backup-0e592ce-4806 created=0" "$got"
got=$(
  kc() { case "$*" in "get job -n garage -l "*) echo '{"items":[]}' ;; *) : ;; esac; }
  log() { :; }
  existing_snapshot garage rails-garage-backup-0e592ce- "$SHA"
)
eq "snapshots: no earlier Job -> nothing to reuse" "" "$got"
printf 'VERIFY_NAMESPACES="traefik"\n' >stacks/app/verify.sh
eq "namespaces: verify.sh wins" "traefik" "$(stack_namespaces app)"

# --- baseline: blame only checks the bump broke --------------------------------
mkrepo
printf '00:00:01 PASS  floor: scope\n00:00:02 failed: floor: ingress immich/frame\n00:00:02 failed: component: smtp\nVERIFY RESULT: FAIL app\n' >base.log
printf '00:10:01 failed: floor: ingress immich/frame\nVERIFY RESULT: FAIL app\n' >same.log
printf '00:10:01 failed: floor: ingress immich/frame\n00:10:02 failed: floor: rollout immich/Deployment/server\nVERIFY RESULT: FAIL app\n' >new.log
printf 'verify: job did not finish\n' >crashed.log
failed_checks base.log >base.failed
eq "failed_checks: names from the summary lines" "component: smtp|floor: ingress immich/frame" "$(failed_checks base.log | paste -sd'|' -)"
eq "new_failures: none when every failure was there before" "" "$(new_failures base.failed same.log)"
eq "new_failures: the check that newly fails" "floor: rollout immich/Deployment/server" "$(new_failures base.failed new.log)"
eq "bump_caused: verify passed" "no" "$(bump_caused 0 same.log base.failed && echo yes || echo no)"
eq "bump_caused: only pre-existing failures" "no" "$(bump_caused 1 same.log base.failed && echo yes || echo no)"
eq "bump_caused: a new failure" "yes" "$(bump_caused 1 new.log base.failed && echo yes || echo no)"
eq "bump_caused: no baseline -> every failure counts" "yes" "$(bump_caused 1 same.log /nonexistent && echo yes || echo no)"
eq "bump_caused: verify crashed without a result -> counts" "yes" "$(bump_caused 1 crashed.log base.failed && echo yes || echo no)"
eq "bump_caused: failed with no named check -> counts" "yes" "$(printf 'VERIFY RESULT: FAIL app\n' >noname.log; bump_caused 1 noname.log base.failed && echo yes || echo no)"

# --- restarted_pods: is the rolled-back version running? ---------------------
# since = 2026-10-14T00:45:00Z. Only pods created at or after it count, so the
# failed bump's own pods (still crash-looping while they terminate) do not.
since=$(jq -n '"2026-10-14T00:45:00Z" | fromdateiso8601')
pods='{"items":[
 {"metadata":{"name":"aiostreams-57595dbff6-2frkw","namespace":"aiostreams","creationTimestamp":"2026-10-14T00:45:50Z","labels":{"pod-template-hash":"57595dbff6"},"ownerReferences":[{"kind":"ReplicaSet","name":"aiostreams-57595dbff6"}]},
  "status":{"containerStatuses":[{"name":"aiostreams","restartCount":3,"state":{"waiting":{"reason":"CrashLoopBackOff"}}}]}},
 {"metadata":{"name":"aiostreams-98bd79f58-abcde","namespace":"aiostreams","creationTimestamp":"2026-10-14T00:34:48Z","labels":{"pod-template-hash":"98bd79f58"},"ownerReferences":[{"kind":"ReplicaSet","name":"aiostreams-98bd79f58"}]},
  "status":{"containerStatuses":[{"name":"aiostreams","restartCount":5,"state":{"waiting":{"reason":"CrashLoopBackOff"}}}]}},
 {"metadata":{"name":"web-0","namespace":"aiostreams","creationTimestamp":"2026-10-14T00:46:00Z","deletionTimestamp":"2026-10-14T00:47:00Z","ownerReferences":[{"kind":"StatefulSet","name":"web"}]},
  "status":{"containerStatuses":[{"name":"web","restartCount":2,"state":{"running":{}}}]}},
 {"metadata":{"name":"probe-28866860-x1","namespace":"aiostreams","creationTimestamp":"2026-10-14T00:46:00Z","ownerReferences":[{"kind":"Job","name":"probe-28866860"}]},
  "status":{"containerStatuses":[{"name":"p","restartCount":0,"state":{"terminated":{"reason":"Completed"}}}]}},
 {"metadata":{"name":"db-0","namespace":"aiostreams","creationTimestamp":"2026-10-14T00:46:10Z","ownerReferences":[{"kind":"StatefulSet","name":"db"}]},
  "status":{"initContainerStatuses":[{"name":"init","restartCount":0,"state":{"waiting":{"reason":"ImagePullBackOff"}}}],"containerStatuses":[{"name":"db","restartCount":0,"state":{"waiting":{"reason":"PodInitializing"}}}]}},
 {"metadata":{"name":"ok-5d8f7c9b4-zzzzz","namespace":"aiostreams","creationTimestamp":"2026-10-14T00:46:20Z","labels":{"pod-template-hash":"5d8f7c9b4"},"ownerReferences":[{"kind":"ReplicaSet","name":"ok-5d8f7c9b4"}]},
  "status":{"containerStatuses":[{"name":"ok","restartCount":0,"state":{"running":{}}}]}}]}'
eq "restarted_pods: new pods that restart or cannot start, by workload" \
  "aiostreams/aiostreams container aiostreams: 3 restarts, CrashLoopBackOff|aiostreams/db container init: 0 restarts, ImagePullBackOff" \
  "$(restarted_pods "$since" <<<"$pods" | paste -sd'|' -)"
eq "restarted_pods: nothing new and broken" "" "$(restarted_pods "$since" <<<'{"items":[]}')"

# --- marker base -------------------------------------------------------------
mkrepo
eq "base: marker that is an ancestor of HEAD" "$H1" "$(choose_base "$H1" "$R1" HEAD)"
eq "base: empty marker falls back to the diff base" "$R1" "$(choose_base "" "$R1" HEAD)"
eq "base: unknown marker falls back" "$R1" "$(choose_base 0000000000000000000000000000000000000000 "$R1" HEAD)"
git checkout -q -b side "$BASE" && echo x >other && git add other && git commit -qm side && SIDE=$(git rev-parse HEAD) && git checkout -q master
eq "base: marker on another lineage falls back" "$R1" "$(choose_base "$SIDE" "$R1" HEAD)"

# --- stages: catch-up after a cancelled Renovate pipeline ------------------
# R1 (app) was pushed by Renovate, its pipeline was cancelled by the human push
# H1, so H1's pipeline (diff base R1, not a renovate-bot push) must still pick
# up R1 from the marker and verify stack app.
mkrepo
git reset -q --hard "$H1"
mkdir -p scripts/verify
printf '#!/bin/bash\necho "stub verify $*"; exit ${STUB_VERIFY_RC:-0}\n' >scripts/verify/run
MARKER=$BASE SLACKED="" MARKED="" METRIC=""
get_marker() { echo "$MARKER"; }
set_marker() { MARKED=$1; }
# No hand-offs open; any other kubectl call is a test bug, never the cluster.
kc() { case "$*" in *"get configmap -l renovate-rails/handoff=true -o json") echo '{"items":[]}' ;; *) echo "unexpected kubectl $*" >&2; return 1 ;; esac; }
gate_blocking() { echo "${STUB_GATE:-}"; }
snapshot_targets() { :; }
slack() { SLACKED=$1; }
file_issue() { FILED="${FILED:-}${FILED:+|}$1"; FILED_BODY=$2; }
push_metrics() { METRIC=$1; }
tg_apply() { echo "stub apply $1"; APPLIED="${APPLIED:-} $1"; }
# The rolled-back version runs unless a test says otherwise.
rollback_broken() { [ -n "${STUB_ROLLBACK_BROKEN:-}" ] && { echo "$STUB_ROLLBACK_BROKEN"; return 0; }; return 1; }
echo "$R1" >.diff_base; echo "" >.platform_stacks; : >.platform_apply; : >.app_apply; : >.platform_failed; : >.app_failed
CI_COMMIT_AUTHOR=viktor CI_COMMIT_SHA=$H1 stage_prepare >/dev/null
eq "catch-up: renovate commit from the cancelled pipeline is pending" "$R1" "$(cat .rails_commits)"
eq "catch-up: its stack is added to the apply list" "app" "$(cat .app_apply)"
eq "catch-up: mode verify" "verify" "$(cat .rails_mode)"
eq "catch-up: owned stacks" "app" "$(stage_owned)"
FILED=""
CI_COMMIT_SHA=$H1 STUB_VERIFY_RC=0 stage_finish >/dev/null
eq "catch-up: verified -> finish leaves the marker alone (it moved at the hand-off)" "" "$MARKED"
eq "catch-up: verified -> no issue filed" "" "$FILED"
eq "catch-up: verified -> outcome 0" "0" "$METRIC"
eq "catch-up: verified -> no failure exit" "0" "$(stage_exit >/dev/null; echo $?)"

# Same, but verify fails: revert + ignore entry, marker moves past it.
MARKED="" SLACKED="" FILED="" FILED_BODY=""
CI_COMMIT_SHA=$H1 stage_prepare >/dev/null
CI_COMMIT_SHA=$H1 STUB_VERIFY_RC=1 CI_PIPELINE_URL=https://ci.example/p/9 stage_finish >/dev/null
eq "verify fail: one broken issue, titled after the bump" "Renovate rails reverted: app: bump ghcr.io/x/app v1.0.0 -> v1.1.0" "$FILED"
case "$FILED_BODY" in *"verify checks failed"*"https://ci.example/p/9"*"renovate/ignored-versions.json"*) ok "verify fail: issue body has the reason, the pipeline and the ignore file" ;; *) bad "verify fail: issue body has the reason, the pipeline and the ignore file" "$FILED_BODY" ;; esac
eq "verify fail: revert commit on top" "This reverts commit $R1." "$(git log -1 --format=%B | grep '^This reverts')"
eq "verify fail: ignore entry for the exact version" "v1.1.0" "$(jq -r '.packageRules[0].matchNewValue' renovate/ignored-versions.json)"
eq "verify fail: app back on the old tag" "tag: v1.0.0" "$(cat stacks/app/values.yaml)"
case "$SLACKED" in *"reverted"*"ghcr.io/x/app v1.1.0"*) ok "verify fail: Slack names the ignored version" ;; *) bad "verify fail: Slack names the ignored version" "$SLACKED" ;; esac
eq "verify fail: finish leaves the marker alone" "" "$MARKED"
eq "verify fail: outcome 1" "1" "$METRIC"
eq "verify fail: pipeline exits non-zero" "1" "$(stage_exit >/dev/null; echo $?)"

# Verify runs stacks in parallel (RAILS_VERIFY_JOBS): two stacks whose checks
# take 2 s each finish in under 4 s, and a failing stack does not fail the other.
mkrepo; git reset -q --hard "$H1"; mkdir -p scripts/verify
cat >scripts/verify/run <<'STUB'
#!/bin/bash
stack=${@: -1}
echo "start $stack $(date +%s.%N)" >>"$VERIFY_LOG"
sleep 2
[ "$stack" = "${STUB_FAIL_STACK:-}" ] && exit 1
exit 0
STUB
echo "$R1" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; : >.app_failed; MARKER=$BASE MARKED="" METRIC=""
CI_COMMIT_AUTHOR=viktor CI_COMMIT_SHA=$H1 stage_prepare >/dev/null
echo chart >>.rails_stacks
VERIFY_LOG=$(mktemp); export VERIFY_LOG
t0=$(date +%s)
CI_COMMIT_SHA=$H1 RAILS_VERIFY_JOBS=2 STUB_FAIL_STACK=app stage_finish >/dev/null
t1=$(date +%s)
eq "parallel verify: both stacks verified" "2" "$(wc -l <"$VERIFY_LOG" | tr -d ' ')"
# reverting and applying the rollback adds a little; 2 s of checks each run in
# sequence would take at least 4 s before that.
[ $((t1 - t0)) -lt 4 ] && ok "parallel verify: ran concurrently ($((t1 - t0))s)" || bad "parallel verify: ran concurrently" "$((t1 - t0))s"
eq "parallel verify: the failing stack's commit is reverted" "This reverts commit $R1." "$(git log -1 --format=%B | grep '^This reverts')"
eq "parallel verify: outcome 1" "1" "$METRIC"
rm -f "$VERIFY_LOG"; unset VERIFY_LOG

# Apply failure of a rails-owned stack goes the same way, without running verify.
mkrepo; git reset -q --hard "$R1"; mkdir -p scripts/verify
printf '#!/bin/bash\necho SHOULD-NOT-RUN; exit 0\n' >scripts/verify/run
echo "$BASE" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; echo " app" >.app_failed; MARKER=""
CI_COMMIT_AUTHOR=renovate-bot CI_COMMIT_SHA=$R1 stage_prepare >/dev/null
out=$(CI_COMMIT_SHA=$R1 stage_finish)
case "$out" in *SHOULD-NOT-RUN*) bad "apply fail: verify skipped" ;; *) ok "apply fail: verify skipped" ;; esac
eq "apply fail: reverted" "This reverts commit $R1." "$(git log -1 --format=%B | grep '^This reverts')"
eq "apply fail: ignore entry" "v1.1.0" "$(jq -r '.packageRules[0].matchNewValue' renovate/ignored-versions.json)"

# infra#197: a renovate-bot push whose diff-base range also holds a human
# commit (a [ci skip] push no pipeline ran) must not make that commit pending.
mkrepo; mkdir -p scripts/verify
printf '#!/bin/bash\nexit 0\n' >scripts/verify/run
echo "$BASE" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; : >.app_failed; MARKER=""
CI_COMMIT_AUTHOR=renovate-bot CI_COMMIT_SHA=$R2 stage_prepare >/dev/null
eq "renovate push: the human commit in range is not pending" "$R1 $R2" "$(tr '\n' ' ' <.rails_commits | sed 's/ $//')"

# Apply failed on a CI-side error after the loop's retries (the loop lists the
# stack in .apply_transient: provider download, Vault): the bump was never
# tried, so it is reverted like a hold, without an ignore entry.
mkrepo; git reset -q --hard "$R1"; mkdir -p scripts/verify
printf '#!/bin/bash\necho SHOULD-NOT-RUN; exit 0\n' >scripts/verify/run
echo "$BASE" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; echo " app" >.app_failed; MARKER="" MARKED="" METRIC="" SLACKED="" FILED=""
CI_COMMIT_AUTHOR=renovate-bot CI_COMMIT_SHA=$R1 stage_prepare >/dev/null
echo app >.apply_transient
CI_COMMIT_SHA=$R1 stage_finish >"$T/finish.out"
out=$(cat "$T/finish.out")
case "$out" in *SHOULD-NOT-RUN*) bad "transient apply fail: verify skipped" ;; *) ok "transient apply fail: verify skipped" ;; esac
eq "transient apply fail: reverted" "This reverts commit $R1." "$(git log -1 --format=%B | grep '^This reverts')"
eq "transient apply fail: no ignore entry" "0" "$(jq '.packageRules|length' renovate/ignored-versions.json)"
case "$(git log -1 --format=%B)" in *"without an ignore entry"*) ok "transient apply fail: revert says no ignore entry" ;; *) bad "transient apply fail: revert says no ignore entry" "$(git log -1 --format=%B)" ;; esac
eq "transient apply fail: no issue filed (Renovate offers it again)" "" "$FILED"
case "$SLACKED" in *"ignored: docker"*) bad "transient apply fail: Slack names no ignored version" "$SLACKED" ;; *"not ignored"*) ok "transient apply fail: Slack names no ignored version" ;; *) bad "transient apply fail: Slack says not ignored" "$SLACKED" ;; esac
eq "transient apply fail: outcome 2 (held)" "2" "$METRIC"
eq "transient apply fail: finish leaves the marker alone" "" "$MARKED"
eq "transient apply fail: pipeline stays green" "0" "$(stage_exit >/dev/null; echo $?)"

# A stale .apply_transient from an earlier run does not survive prepare.
mkrepo; git reset -q --hard "$R1"
echo "$BASE" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; echo " app" >.app_failed; MARKER=""
echo app >.apply_transient
CI_COMMIT_AUTHOR=renovate-bot CI_COMMIT_SHA=$R1 stage_prepare >/dev/null
CI_COMMIT_SHA=$R1 stage_finish >/dev/null
eq "stale .apply_transient: a real apply failure still writes the ignore entry" "v1.1.0" "$(jq -r '.packageRules[0].matchNewValue' renovate/ignored-versions.json)"

# Gate blocked: hold = revert without ignore entry, applied by the normal loop.
mkrepo; git reset -q --hard "$R1"
echo "$BASE" >.diff_base; : >.platform_apply; echo app >.app_apply; : >.platform_failed; : >.app_failed; MARKER="" MARKED=""
RAILS_GATE_WAIT=0 GATE_WAIT=0 STUB_GATE=NodeDown CI_COMMIT_AUTHOR=renovate-bot CI_COMMIT_SHA=$R1 stage_prepare >/dev/null
eq "hold: mode" "hold" "$(cat .rails_mode)"
eq "hold: reverted before the apply" "tag: v1.0.0" "$(cat stacks/app/values.yaml)"
eq "hold: no ignore entry" "0" "$(jq '.packageRules|length' renovate/ignored-versions.json)"
eq "hold: stack still applied (reverted tree)" "app" "$(cat .app_apply)"
eq "hold: nothing owned" "" "$(stage_owned)"
CI_COMMIT_SHA=$R1 stage_settle >/dev/null
eq "hold: outcome 2" "2" "$METRIC"
eq "hold: pipeline stays green" "0" "$(stage_exit >/dev/null; echo $?)"

# Baseline: the stack already failed a check before the bump. The same failure
# after the apply is not the bump's fault: no revert, the bump is verified.
stub_verify_with_baseline() { # writes a verify/run stub: baseline and post-apply output
  mkdir -p scripts/verify
  cat >scripts/verify/run <<STUB
#!/bin/bash
case " \$* " in
  *" --baseline "*) printf '%b' "$1"; exit ${3:-1} ;;
  *) printf '%b' "$2"; exit ${4:-1} ;;
esac
STUB
}
mkrepo; git reset -q --hard "$H1"
stub_verify_with_baseline '00:00:01 failed: floor: ingress immich/frame\nVERIFY RESULT: FAIL app\n' '00:10:01 failed: floor: ingress immich/frame\nVERIFY RESULT: FAIL app\n'
echo "$R1" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; : >.app_failed; MARKER=$BASE MARKED="" METRIC="" SLACKED=""
CI_COMMIT_AUTHOR=viktor CI_COMMIT_SHA=$H1 stage_prepare >/dev/null
CI_COMMIT_SHA=$H1 stage_finish >/dev/null
eq "baseline: pre-existing failure only -> no revert" "$H1" "$(git rev-parse HEAD)"
eq "baseline: pre-existing failure only -> outcome 0" "0" "$METRIC"
eq "baseline: pre-existing failure only -> finish leaves the marker alone" "" "$MARKED"
eq "baseline: pre-existing failure only -> pipeline green" "0" "$(stage_exit >/dev/null; echo $?)"

# A check that passed before the apply and fails after it is the bump's fault.
mkrepo; git reset -q --hard "$H1"
stub_verify_with_baseline '00:00:01 failed: floor: ingress immich/frame\nVERIFY RESULT: FAIL app\n' '00:10:01 failed: floor: ingress immich/frame\n00:10:02 failed: floor: rollout app/Deployment/app\nVERIFY RESULT: FAIL app\n'
echo "$R1" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; : >.app_failed; MARKER=$BASE MARKED="" METRIC=""
CI_COMMIT_AUTHOR=viktor CI_COMMIT_SHA=$H1 stage_prepare >/dev/null
CI_COMMIT_SHA=$H1 stage_finish >/dev/null
eq "baseline: a new failure -> reverted" "This reverts commit $R1." "$(git log -1 --format=%B | grep '^This reverts')"
eq "baseline: a new failure -> outcome 1" "1" "$METRIC"

# RAILS_BASELINE=0 skips the baseline run: every failure counts, as before.
mkrepo; git reset -q --hard "$H1"
stub_verify_with_baseline '00:00:01 failed: floor: ingress immich/frame\nVERIFY RESULT: FAIL app\n' '00:10:01 failed: floor: ingress immich/frame\nVERIFY RESULT: FAIL app\n'
echo "$R1" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; : >.app_failed; MARKER=$BASE METRIC=""
RAILS_BASELINE=0 CI_COMMIT_AUTHOR=viktor CI_COMMIT_SHA=$H1 stage_prepare >/dev/null
CI_COMMIT_SHA=$H1 stage_finish >/dev/null
eq "baseline off: same failure -> reverted" "This reverts commit $R1." "$(git log -1 --format=%B | grep '^This reverts')"

# A stack that fails closed (chart stack with no verify.sh) fails the baseline
# without naming a check. The log must not call that a pass, and the failure
# after the apply still reverts (pipeline #2502, technitium, 2026-10-15).
mkrepo; git reset -q --hard "$H1"
stub_verify_with_baseline 'verify: stacks/app has no verify.sh; it is in the chart/database/GPU groups, so it fails closed\nVERIFY RESULT: FAIL app\n' 'verify: stacks/app has no verify.sh; it is in the chart/database/GPU groups, so it fails closed\nVERIFY RESULT: FAIL app\n' 3 3
echo "$R1" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; : >.app_failed; MARKER=$BASE METRIC=""
out=$(CI_COMMIT_AUTHOR=viktor CI_COMMIT_SHA=$H1 stage_prepare 2>&1)
case "$out" in *"every check passes"*) bad "baseline: fails closed -> not logged as a pass" "$out" ;; *"fails closed"*) ok "baseline: fails closed -> not logged as a pass" ;; *) bad "baseline: fails closed -> not logged as a pass" "$out" ;; esac
CI_COMMIT_SHA=$H1 stage_finish >/dev/null
eq "baseline: fails closed -> still reverted" "This reverts commit $R1." "$(git log -1 --format=%B | grep '^This reverts')"

# Rollback broken: the previous version does not run after the revert (it
# refuses a database the bump migrated). The rails roll forward and page.
mkrepo; git reset -q --hard "$H1"
stub_verify_with_baseline 'VERIFY RESULT: PASS app\n' '00:10:01 failed: floor: ingress app/app\nVERIFY RESULT: FAIL app\n' 0 1
echo "$R1" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; : >.app_failed; MARKER=$BASE MARKED="" METRIC="" SLACKED="" APPLIED=""
CI_COMMIT_AUTHOR=viktor CI_COMMIT_SHA=$H1 stage_prepare >/dev/null
FILED=""
CI_COMMIT_SHA=$H1 STUB_ROLLBACK_BROKEN="app/app container app: 3 restarts, CrashLoopBackOff" stage_finish >/dev/null
eq "roll forward: one broken issue" "Renovate rails reverted: app: bump ghcr.io/x/app v1.0.0 -> v1.1.0" "$FILED"
eq "roll forward: HEAD is the roll-forward commit" "Roll forward \"app: bump ghcr.io/x/app v1.0.0 -> v1.1.0\"" "$(git log -1 --format=%s)"
eq "roll forward: the revert is underneath" "This reverts commit $R1." "$(git log -1 --skip=1 --format=%B | grep '^This reverts')"
eq "roll forward: app on the new tag again" "tag: v1.1.0" "$(cat stacks/app/values.yaml)"
eq "roll forward: no ignore entry left" "0" "$(jq '.packageRules|length' renovate/ignored-versions.json)"
eq "roll forward: rollback applied, then the bump again" " app app" "$APPLIED"
case "$SLACKED" in *"rolled"*"forward"*"CrashLoopBackOff"*) ok "roll forward: Slack says so and names the broken pod" ;; *) bad "roll forward: Slack says so and names the broken pod" "$SLACKED" ;; esac
eq "roll forward: outcome 4" "4" "$METRIC"
eq "roll forward: pipeline red (a human must look)" "1" "$(stage_exit >/dev/null; echo $?)"
eq "roll forward: finish leaves the marker alone" "" "$MARKED"

# --- one-way apps (infra#189): a failed bump is kept, never reverted ---------
# The old version cannot read data the new one migrated (Nextcloud occ
# upgrade, Langfuse ClickHouse migrations), so a revert causes the outage it
# should prevent. The rails keep the bump, page and file an issue instead.
oneway_file() { # package...
  jq -n --args '{apps: [{app: "x-app", packages: $ARGS.positional, why: "test", evidence: "test"}]}' "$@" >renovate/one-way.json
  git add renovate/one-way.json && git commit -qm "mark one-way"
}
mkrepo; git reset -q --hard "$H1"; oneway_file ghcr.io/x/app
stub_verify_with_baseline 'VERIFY RESULT: PASS app\n' '00:10:01 failed: floor: ingress app/app\nVERIFY RESULT: FAIL app\n' 0 1
echo "$R1" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; : >.app_failed; MARKER=$BASE MARKED="" METRIC="" SLACKED="" APPLIED="" FILED="" FILED_BODY=""
CI_COMMIT_AUTHOR=viktor CI_COMMIT_SHA=$H1 stage_prepare >/dev/null
before=$(git rev-parse HEAD)
CI_COMMIT_SHA=$H1 CI_PIPELINE_URL=https://ci.example/p/11 stage_finish >/dev/null
eq "one-way: verify fail -> no revert commit" "$before" "$(git rev-parse HEAD)"
eq "one-way: verify fail -> app stays on the new tag" "tag: v1.1.0" "$(cat stacks/app/values.yaml)"
eq "one-way: verify fail -> no ignore entry" "0" "$(jq '.packageRules|length' renovate/ignored-versions.json)"
eq "one-way: verify fail -> no rollback apply" "" "$APPLIED"
eq "one-way: verify fail -> one broken issue saying the bump was kept" "Renovate rails kept a one-way bump that failed: app: bump ghcr.io/x/app v1.0.0 -> v1.1.0" "$FILED"
case "$FILED_BODY" in *"renovate/one-way.json"*"verify checks failed"*"https://ci.example/p/11"*) ok "one-way: issue body has the reason, the pipeline and the one-way file" ;; *) bad "one-way: issue body has the reason, the pipeline and the one-way file" "$FILED_BODY" ;; esac
case "$SLACKED" in *"kept"*"ghcr.io/x/app v1.1.0"*) ok "one-way: Slack says the bump was kept" ;; *) bad "one-way: Slack says the bump was kept" "$SLACKED" ;; esac
eq "one-way: outcome 5 (kept a one-way bump; pages)" "5" "$METRIC"
eq "one-way: pipeline red (a human must look)" "1" "$(stage_exit >/dev/null; echo $?)"

# The apply failed (Nextcloud 2026-11-14: a killed pipeline's helm leftover,
# after the new pod had migrated): kept as well, never rolled back.
mkrepo; git reset -q --hard "$R1"; oneway_file ghcr.io/x/app; mkdir -p scripts/verify
printf '#!/bin/bash\necho SHOULD-NOT-RUN; exit 0\n' >scripts/verify/run
echo "$BASE" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; echo " app" >.app_failed; MARKER="" METRIC="" APPLIED="" FILED=""
CI_COMMIT_AUTHOR=renovate-bot CI_COMMIT_SHA=$R1 stage_prepare >/dev/null
before=$(git rev-parse HEAD)
CI_COMMIT_SHA=$R1 stage_finish >/dev/null
eq "one-way: apply fail -> no revert commit" "$before" "$(git rev-parse HEAD)"
eq "one-way: apply fail -> no rollback apply" "" "$APPLIED"
eq "one-way: apply fail -> outcome 5" "5" "$METRIC"
# A held apply (CI-side error) of a one-way app is kept too: a killed
# pipeline may have applied it already.
mkrepo; git reset -q --hard "$R1"; oneway_file ghcr.io/x/app; mkdir -p scripts/verify
printf '#!/bin/bash\nexit 0\n' >scripts/verify/run
echo "$BASE" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; echo " app" >.app_failed; MARKER="" METRIC="" APPLIED=""
CI_COMMIT_AUTHOR=renovate-bot CI_COMMIT_SHA=$R1 stage_prepare >/dev/null
echo app >.apply_transient
before=$(git rev-parse HEAD)
CI_COMMIT_SHA=$R1 stage_finish >/dev/null
eq "one-way: transient apply fail -> no revert commit" "$before" "$(git rev-parse HEAD)"
eq "one-way: transient apply fail -> outcome 5" "5" "$METRIC"

# Only the marked package is kept: in the same run another stack's bump that
# is not one-way is still reverted with its ignore entry.
mkrepo; oneway_file ghcr.io/x/app
stub_verify_with_baseline 'VERIFY RESULT: PASS\n' '00:10:01 failed: floor: ingress x/x\nVERIFY RESULT: FAIL\n' 0 1
echo "$BASE" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; : >.app_failed; MARKER="" METRIC="" APPLIED="" FILED=""
CI_COMMIT_AUTHOR=renovate-bot CI_COMMIT_SHA=$(git rev-parse HEAD) stage_prepare >/dev/null
CI_COMMIT_SHA=$(git rev-parse HEAD) stage_finish >/dev/null
eq "one-way mixed: the chart bump is reverted" "This reverts commit $R2." "$(git log -1 --format=%B | grep '^This reverts')"
eq "one-way mixed: only one revert (the app bump is kept)" "1" "$(git log --format=%B "$R2..HEAD" | grep -c '^This reverts')"
eq "one-way mixed: app stays on the new tag" "tag: v1.1.0" "$(cat stacks/app/values.yaml)"
eq "one-way mixed: only the reverted stack is applied again" " chart" "$APPLIED"
eq "one-way mixed: ignore entries only for the chart bump" "chart example/sidecar" "$(jq -r '[.packageRules[].matchPackageNames[0]] | join(" ")' renovate/ignored-versions.json)"
case "$FILED" in *"reverted: chart"*"kept a one-way bump that failed: app"*|*"kept a one-way bump that failed: app"*"reverted: chart"*) ok "one-way mixed: one issue each" ;; *) bad "one-way mixed: one issue each" "$FILED" ;; esac
eq "one-way mixed: outcome 5 wins over 1 (it pages)" "5" "$METRIC"

# one_way_app: matched by package name from the commit's Renovate-Dep trailers.
mkrepo; oneway_file ghcr.io/x/app other/pkg
eq "one_way_app: marked package -> its app" "x-app" "$(one_way_app "$R1")"
eq "one_way_app: unmarked packages -> nothing" "" "$(one_way_app "$R2")"
rm renovate/one-way.json
eq "one_way_app: no file -> nothing" "" "$(one_way_app "$R1")"
# The real file: valid, every app has packages, a why and evidence.
eq "one-way file: every app has packages, why and evidence" "true" "$(jq '.apps | length > 0 and all(.[]; (.packages | length > 0) and all(.packages[]; type == "string" and length > 0) and (.why | length > 0) and (.evidence | length > 0))' "$REPO/renovate/one-way.json")"
case " $(jq -r '[.apps[].packages[]] | join(" ")' "$REPO/renovate/one-way.json") " in *" nextcloud "*" langfuse/langfuse "*) ok "one-way file: nextcloud and langfuse are marked" ;; *) bad "one-way file: nextcloud and langfuse are marked" ;; esac

# No Renovate commits: nothing to do, marker moves.
mkrepo; git reset -q --hard "$H1"; echo "$R1" >.diff_base; MARKER=$R1 MARKED=""
CI_COMMIT_AUTHOR=viktor CI_COMMIT_SHA=$H1 stage_prepare >/dev/null
eq "idle: no commits" "" "$(cat .rails_commits)"
CI_COMMIT_SHA=$H1 stage_settle >/dev/null
eq "idle: marker moves" "$H1" "$MARKED"

# --- locked state: the bump was never applied, so it is held -----------------
# The apply loops wait up to 10 minutes for a state lock; a stack still locked
# lands in .apply_locked and fails the step. The rails hold its bump.
mkrepo; git reset -q --hard "$R1"; mkdir -p scripts/verify
printf '#!/bin/bash\necho SHOULD-NOT-RUN; exit 0\n' >scripts/verify/run
echo "$BASE" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; echo " app" >.app_failed; MARKER="" METRIC="" FILED=""
CI_COMMIT_AUTHOR=renovate-bot CI_COMMIT_SHA=$R1 stage_prepare >/dev/null
echo app >.apply_locked
CI_COMMIT_SHA=$R1 stage_finish >"$T/finish.out"
out=$(cat "$T/finish.out")
case "$out" in *SHOULD-NOT-RUN*) bad "locked: verify skipped" ;; *) ok "locked: verify skipped" ;; esac
eq "locked: reverted" "This reverts commit $R1." "$(git log -1 --format=%B | grep '^This reverts')"
eq "locked: no ignore entry (held)" "0" "$(jq '.packageRules|length' renovate/ignored-versions.json)"
case "$(git log -1 --format=%B)" in *"locked"*) ok "locked: the revert says the state was locked" ;; *) bad "locked: the revert says the state was locked" "$(git log -1 --format=%B)" ;; esac
eq "locked: outcome 2 (held)" "2" "$METRIC"

# --- a revert already on master is not made twice ----------------------------
# A verify killed after its push is dispatched again; its commits must not be
# reverted a second time.
mkrepo; git reset -q --hard "$H1"
stub_verify_with_baseline 'VERIFY RESULT: PASS app\n' '00:10:01 failed: floor: ingress app/app\nVERIFY RESULT: FAIL app\n' 0 1
echo "$R1" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; : >.app_failed; MARKER=$BASE METRIC=""
CI_COMMIT_AUTHOR=viktor CI_COMMIT_SHA=$H1 stage_prepare >/dev/null
git revert --no-edit "$R1" >/dev/null
before=$(git rev-parse HEAD)
APPLIED=""
CI_COMMIT_SHA=$H1 stage_finish >/dev/null
eq "already reverted: no second revert commit" "$before" "$(git rev-parse HEAD)"
eq "already reverted: the reverted tree is still applied (a verify killed after its push)" " app" "$APPLIED"

# already_reverted reads the whole log: piped into grep -q under pipefail, a
# match followed by a long log killed git log with SIGPIPE and read as false.
mkrepo
head -c 400000 /dev/zero | tr '\0' 'x' | fold -w 100 >"$T/big"
git commit -q --allow-empty -F "$T/big"
git revert --no-edit "$R1" >/dev/null
eq "already_reverted: found above a long log" "yes" "$(already_reverted "$R1" && echo yes || echo no)"
eq "already_reverted: a commit not reverted" "no" "$(already_reverted "$R2" && echo yes || echo no)"

# --- prev_push_commit: the diff base skips manual and cron pipelines ----------
list='[{"number":12,"event":"manual","branch":"master","commit":"m12"},{"number":11,"event":"cron","branch":"master","commit":"c11"},
 {"number":10,"event":"push","branch":"master","commit":"p10"},{"number":9,"event":"push","branch":"master","commit":"p9"},
 {"number":14,"event":"push","branch":"master","commit":"p14"}]'
eq "prev push: newest push pipeline below this one" "p10" "$(prev_push_commit 13 <<<"$list")"
eq "prev push: none -> empty" "" "$(prev_push_commit 9 <<<"$list")"

# --- ci_push: CI SKIP head, rebase and retry ---------------------------------
# Two writers push to master (the push pipeline's state push, the verify
# pipeline's revert). A push that loses the race fetches, rebases and retries.
rm -rf "$T/origin.git" "$T/w" "$T/other"
git init -q --bare -b master "$T/origin.git"
git clone -q "$T/origin.git" "$T/w" 2>/dev/null; cd "$T/w" || exit 1
git config user.name Human && git config user.email human@example.com
echo a >a && git add a && git commit -qm base && git push -q origin HEAD:master
git clone -q "$T/origin.git" "$T/other" 2>/dev/null
echo b >b && git add b && git commit -qm "state(dbaas): update encrypted state"
RACES=1
git_push_master() {
  if [ "$RACES" -gt 0 ]; then
    RACES=$((RACES - 1))
    (cd "$T/other" && git -c user.name=H -c user.email=h@x commit -q --allow-empty -m "human push meanwhile" && git push -q origin HEAD:master)
  fi
  git push -q origin HEAD:master 2>/dev/null
}
ci_push "deploy" >"$T/push.out" 2>&1
eq "ci_push: pushed after losing one race" "0" "$?"
eq "ci_push: master has the human commit, then ours" "Woodpecker CI: deploy [CI SKIP]|state(dbaas): update encrypted state|human push meanwhile" "$(git --git-dir="$T/origin.git" log --format=%s -3 master | paste -sd'|' -)"
case "$(git --git-dir="$T/origin.git" log -1 --format=%s master)" in *"[CI SKIP]"*) ok "ci_push: the pushed head skips CI" ;; *) bad "ci_push: the pushed head skips CI" "$(git --git-dir="$T/origin.git" log -1 --format=%s master)" ;; esac
grep -q 'attempt 1' "$T/push.out" && ok "ci_push: logs the retry" || bad "ci_push: logs the retry" "$(cat "$T/push.out")"
head_before=$(git --git-dir="$T/origin.git" rev-parse master)
ci_push "deploy" >/dev/null 2>&1
eq "ci_push: nothing to push makes no commit" "$head_before" "$(git --git-dir="$T/origin.git" rev-parse master)"
git -c user.name=CI -c user.email=ci@x commit -q --allow-empty -m "Woodpecker CI deploy [CI SKIP]"
RACES=0 ci_push "deploy" >/dev/null 2>&1
eq "ci_push: a head that already skips CI gets no extra commit" "Woodpecker CI deploy [CI SKIP]" "$(git --git-dir="$T/origin.git" log -1 --format=%s master)"
(cd "$T/other" && git pull -q --rebase origin master && echo x >c && git add c && git commit -qm "human c" && git push -q origin HEAD:master)
echo y >c && git add c && git commit -qm "ours c"
RACES=0 ci_push "deploy" >/dev/null 2>&1; rc=$?
eq "ci_push: a rebase conflict fails without pushing" "1 human c" "$rc $(git --git-dir="$T/origin.git" log -1 --format=%s master)"
eq "ci_push: the conflict leaves no rebase in progress" "no" "$([ -d .git/rebase-merge ] || [ -d .git/rebase-apply ] && echo yes || echo no)"
unset -f git_push_master
git_push_master() { git push -q origin HEAD:master; }

# --- hand-off: write, read, dispatch, re-dispatch, claim ---------------------
# A fake kubectl keeps the hand-off ConfigMaps as JSON files, and a fake
# Woodpecker API answers pipeline states and records the pipelines started.
CMS="$T/cms" WP_POSTS="$T/wp_posts" WP_STATES="$T/wp_states" WP_NEXT="$T/wp_next"
reset_fakes() { rm -rf "$CMS"; mkdir -p "$CMS"; : >"$WP_POSTS"; echo '{}' >"$WP_STATES"; echo 700 >"$WP_NEXT"; }
kc() {
  local verb=$3 name f j
  shift 3
  case "$verb" in
    create)
      j=$(cat); name=$(jq -r .metadata.name <<<"$j"); f="$CMS/$name"
      [ -e "$f" ] && { echo "Error: configmaps \"$name\" already exists" >&2; return 1; }
      printf '%s' "$j" >"$f" ;;
    get)
      if [ "$1" = pod ]; then
        case " ${PODS:-} " in *" $2 "*) echo "pod/$2" ;; esac; return 0
      fi
      if [ "$1" = pods ]; then # --field-selector status.podIP=<ip>,... -> names from POD_IPS="<ip>=<pod> ..."
        local ip=${3#status.podIP=} e
        ip=${ip%%,*}
        for e in ${POD_IPS:-}; do [ "${e%%=*}" = "$ip" ] && printf '%s' "${e#*=}"; done
        return 0
      fi
      if [ "$2" = -l ]; then
        if compgen -G "$CMS/renovate-rails-*" >/dev/null; then jq -s '{items: .}' "$CMS"/renovate-rails-*; else echo '{"items":[]}'; fi
      else
        [ ! -e "$CMS/$2" ] || cat "$CMS/$2"
      fi ;;
    patch)
      f="$CMS/$2"; [ -e "$f" ] || { echo "Error: configmaps \"$2\" not found" >&2; return 1; }
      case "$4" in
        merge) jq --argjson p "$6" '.data += $p.data' "$f" >"$f.tmp" && mv "$f.tmp" "$f" ;;
        json)
          local key; key=$(jq -r '.[0].path | ltrimstr("/data/")' <<<"$6")
          [ "$(jq -r --arg k "$key" '.data[$k]' "$f")" = "$(jq -r '.[0].value' <<<"$6")" ] || { echo "Error: the test operation failed" >&2; return 1; }
          jq --arg k "$key" --arg v "$(jq -r '.[1].value' <<<"$6")" '.data[$k] = $v' "$f" >"$f.tmp" && mv "$f.tmp" "$f" ;;
      esac ;;
    delete) rm -f "$CMS/$2" ;;
    *) echo "fake kc: unexpected $verb $*" >&2; return 1 ;;
  esac
}
fake_wp_api() {
  local n
  case "$1 $2" in
    "POST /repos/1/pipelines")
      n=$(cat "$WP_NEXT"); echo $((n + 1)) >"$WP_NEXT"; echo "$3" >>"$WP_POSTS"
      jq --arg n "$n" '.[$n] = "pending"' "$WP_STATES" >"$WP_STATES.tmp" && mv "$WP_STATES.tmp" "$WP_STATES"
      echo "{\"number\":$n}" ;;
    "GET /repos/1/pipelines/"*)
      n=${2##*/}
      jq -e --arg n "$n" 'has($n)' "$WP_STATES" >/dev/null || return 22
      jq -c --arg n "$n" '{number: ($n|tonumber), status: .[$n]}' "$WP_STATES" ;;
    *) echo "fake wp_api: unexpected $*" >&2; return 1 ;;
  esac
}
wp_api() { fake_wp_api "$@"; }
wp_state() { jq --arg n "$1" --arg s "$2" '.[$n] = $s' "$WP_STATES" >"$WP_STATES.tmp" && mv "$WP_STATES.tmp" "$WP_STATES"; }
cm_field() { jq -r --arg k "$2" '.data[$k] // empty' "$CMS/$1" 2>/dev/null; }

# Round trip: every workspace file finish reads comes back byte for byte.
mkrepo; git reset -q --hard "$H1"; reset_fakes
stub_verify_with_baseline '00:00:01 failed: floor: ingress immich/frame\nVERIFY RESULT: FAIL app\n' 'VERIFY RESULT: PASS app\n'
echo "$R1" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; : >.app_failed; MARKER=$BASE MARKED=""
CI_COMMIT_AUTHOR=viktor CI_COMMIT_SHA=$H1 stage_prepare >/dev/null
printf 'app' >.apply_transient; echo " app" >.app_failed; : >.apply_locked
files=".rails_mode .rails_commits .rails_stacks .rails_since .rails_snapshots .rails_reason .platform_failed .app_failed .apply_transient .apply_locked .rails_baseline_app"
manifest=$(CI_PIPELINE_NUMBER=77 handoff_manifest renovate-rails-77 "$H1")
mkdir -p "$T/restore" && (cd "$T/restore" && handoff_restore <<<"$manifest")
same=yes; for f in $files; do cmp -s "$f" "$T/restore/$f" || { same="no: $f"; break; }; done
eq "hand-off: workspace files restored byte for byte" "yes" "$same"
eq "hand-off: pinned commit" "$H1" "$(jq -r .data.sha <<<"$manifest")"
eq "hand-off: labelled for listing" "true" "$(jq -r '.metadata.labels["renovate-rails/handoff"]' <<<"$manifest")"
eq "hand-off: namespaces per stack" "app" "$(jq -r '.data["ns.app"]' <<<"$manifest")"
eq "hand-off: no verify pipeline yet" "" "$(jq -r .data.verify_pipeline <<<"$manifest")"
rm -rf "$T/restore"

# stage_handoff after the state push: one ConfigMap, the marker, one dispatch.
CI_PIPELINE_NUMBER=77 CI_COMMIT_SHA=$H1 stage_handoff >/dev/null
eq "handoff: ConfigMap written" "renovate-rails-77" "$(ls "$CMS")"
eq "handoff: pinned to the pushed HEAD" "$(git rev-parse HEAD)" "$(cm_field renovate-rails-77 sha)"
eq "handoff: marker moves at dispatch" "$H1" "$MARKED"
eq "handoff: one verify pipeline started" "1" "$(wc -l <"$WP_POSTS" | tr -d ' ')"
eq "handoff: started with the hand-off name" "renovate-verify renovate-rails-77 master" "$(jq -r '[.variables.PIPELINE, .variables.RAILS_HANDOFF, .branch] | join(" ")' "$WP_POSTS")"
eq "handoff: the verify pipeline is recorded" "700" "$(cm_field renovate-rails-77 verify_pipeline)"
eq "handoff: the marker ConfigMap is not touched by it" "renovate-rails-77" "$(ls "$CMS" | paste -sd' ' -)"

# The next pipeline does not prepare the handed-off commits again, even when
# the marker did not move (pipeline killed between hand-off and marker).
MARKER=$BASE
CI_COMMIT_AUTHOR=viktor CI_COMMIT_SHA=$H1 stage_prepare >/dev/null
eq "prepare: commits in an open hand-off are not pending" "" "$(cat .rails_commits)"

# Re-dispatch is idempotent: a live verify pipeline is left alone.
: >"$WP_POSTS"
stage_redispatch >/dev/null
eq "redispatch: live verify pipeline -> nothing started" "0" "$(wc -l <"$WP_POSTS" | tr -d ' ')"
wp_state 700 killed
stage_redispatch >/dev/null
eq "redispatch: verify ended without a verdict -> one new pipeline" "1" "$(wc -l <"$WP_POSTS" | tr -d ' ')"
eq "redispatch: the new pipeline is recorded" "701" "$(cm_field renovate-rails-77 verify_pipeline)"
stage_redispatch >/dev/null
eq "redispatch: run twice -> still one" "1" "$(wc -l <"$WP_POSTS" | tr -d ' ')"
wp_api() { case "$1" in POST) return 22 ;; *) echo '{"status":"killed"}' ;; esac; }
eq "redispatch: a failed start fails the run" "1" "$(stage_redispatch >/dev/null 2>&1; echo $?)"
wp_api() { fake_wp_api "$@"; }

# The hourly redispatch reports how many hand-offs are open and the age of the
# oldest, so an alert sees a hand-off no verify pipeline finishes.
list='{"items":[{"metadata":{"name":"renovate-rails-1","creationTimestamp":"2026-12-26T10:00:00Z"}},{"metadata":{"name":"renovate-rails-2","creationTimestamp":"2026-12-26T11:00:00Z"}}]}'
got=$(handoff_metrics "$(jq -n '"2026-12-26T12:00:00Z" | fromdateiso8601')" <<<"$list")
eq "metrics: open count, oldest age, run time" "renovate_rails_handoffs_open 2|renovate_rails_handoff_oldest_age_seconds 7200|renovate_rails_redispatch_last_run_timestamp_seconds 1798286400" "$(paste -sd'|' <<<"$got")"
eq "metrics: none open -> age 0" "renovate_rails_handoffs_open 0|renovate_rails_handoff_oldest_age_seconds 0" "$(handoff_metrics 100 <<<'{"items":[]}' | head -2 | paste -sd'|' -)"
PUSHED=$(mktemp)
pgw_push() { cat >"$PUSHED"; echo "$1" >>"$PUSHED"; }
reset_fakes; wp_api() { fake_wp_api "$@"; }
stage_redispatch_cron >/dev/null
case "$(cat "$PUSHED")" in *"renovate_rails_handoffs_open 0"*renovate-rails-redispatch*) ok "redispatch cron: pushes its metrics to its own Pushgateway job" ;; *) bad "redispatch cron: pushes its metrics" "$(cat "$PUSHED")" ;; esac
rm -f "$PUSHED"

# --- stage_verify: claim, pinned checkout, verdict, delete -------------------
# Origin has the pinned commit and one newer human commit; the verify pipeline
# starts from a clone of origin's master.
setup_verify() { # verify-stub-rc: build origin + a hand-off for R1 pinned to H1
  mkrepo; git reset -q --hard "$H1"; reset_fakes
  stub_verify_with_baseline 'VERIFY RESULT: PASS app\n' "$( [ "$1" = 0 ] && echo 'VERIFY RESULT: PASS app\n' || echo '00:10:01 failed: floor: ingress app/app\nVERIFY RESULT: FAIL app\n')" 0 "$1"
  git add -A scripts && git commit -qm "verify stub"
  PINNED=$(git rev-parse HEAD)
  echo "$R1" >.diff_base; : >.platform_apply; : >.app_apply; : >.platform_failed; : >.app_failed; MARKER=$BASE
  CI_COMMIT_AUTHOR=viktor CI_COMMIT_SHA=$PINNED stage_prepare >/dev/null
  CI_PIPELINE_NUMBER=88 handoff_manifest renovate-rails-88 "$PINNED" | handoff_put >/dev/null
  rm -rf "$T/origin.git" "$T/v"
  git clone -q --bare . "$T/origin.git"
  (cd "$T" && git clone -q "$T/origin.git" other2 2>/dev/null; cd other2 && echo n >newer && git add newer &&
    git -c user.name=H -c user.email=h@x commit -qm "human: newer" && git push -q origin HEAD:master; cd .. && rm -rf other2)
  git clone -q "$T/origin.git" "$T/v" 2>/dev/null; cd "$T/v" || exit 1
}
git_auth() { :; }
setup_verify 0
wp_state 600 running; jq '.data.verify_pipeline = "600"' "$CMS/renovate-rails-88" >"$T/x" && mv "$T/x" "$CMS/renovate-rails-88"
out=$(RAILS_HANDOFF=renovate-rails-88 CI_PIPELINE_NUMBER=601 stage_verify 2>&1)
case "$out" in *duplicate*) ok "verify: a second pipeline for a live hand-off stops as a duplicate" ;; *) bad "verify: a second pipeline for a live hand-off stops as a duplicate" "$out" ;; esac
eq "verify: the duplicate leaves the hand-off" "600" "$(cm_field renovate-rails-88 verify_pipeline)"
[ -e .rails_stacks ] && bad "verify: the duplicate restores nothing" || ok "verify: the duplicate restores nothing"

wp_state 600 failure
RAILS_HANDOFF=renovate-rails-88 CI_PIPELINE_NUMBER=602 stage_verify >"$T/v.out" 2>&1
eq "verify pass: checked out the pinned commit" "$PINNED" "$(git rev-parse HEAD)"
eq "verify pass: workspace restored" "app" "$(cat .rails_stacks)"
eq "verify pass: hand-off deleted after the verdict" "" "$(ls "$CMS")"
eq "verify pass: nothing pushed" "human: newer" "$(git --git-dir="$T/origin.git" log -1 --format=%s master)"
eq "verify pass: green" "0" "$(stage_exit >/dev/null; echo $?)"

setup_verify 1
MARKED="" SLACKED="" METRIC=""
tg_apply() { case "$(git --git-dir="$T/origin.git" log --format=%B master)" in *"This reverts commit $R1"*) echo pushed >>"$T/at_apply" ;; *) echo not-pushed >>"$T/at_apply" ;; esac; }
: >"$T/at_apply"
RAILS_HANDOFF=renovate-rails-88 CI_PIPELINE_NUMBER=603 HOSTNAME=wp-verify PODS=wp-verify stage_verify >"$T/v.out" 2>&1
eq "verify fail: the revert is on master before the rollback apply" "pushed" "$(cat "$T/at_apply")"
eq "verify fail: the apply lock is released" "" "$(ls "$CMS" | grep -x infra-apply-lock)"
tg_apply() { echo "stub apply $1"; APPLIED="${APPLIED:-} $1"; }
eq "verify fail: revert pushed on top of the newest master" "human: newer" "$(git --git-dir="$T/origin.git" log --format=%s master | grep -m1 -x 'human: newer')"
eq "verify fail: master reverts the bump" "This reverts commit $R1." "$(git --git-dir="$T/origin.git" log --format=%B master | grep -m1 '^This reverts')"
case "$(git --git-dir="$T/origin.git" log -1 --format=%s master)" in *"[CI SKIP]"*) ok "verify fail: the pushed head skips CI" ;; *) bad "verify fail: the pushed head skips CI" "$(git --git-dir="$T/origin.git" log -1 --format=%s master)" ;; esac
eq "verify fail: the newer human commit is kept" "n" "$(git --git-dir="$T/origin.git" show master:newer)"
eq "verify fail: hand-off deleted" "" "$(ls "$CMS")"
eq "verify fail: red" "1" "$(stage_exit >/dev/null; echo $?)"
eq "verify fail: marker not touched" "" "$MARKED"

# --- window restart: another apply in the bump's namespaces -------------------
# The first watch fails on an alert; another pipeline applied a stack sharing
# the namespace during it. The window restarts from that apply, and the verdict
# counts only alerts still firing at its end.
mkrepo; git reset -q --hard "$H1"; mkdir -p scripts/verify
cat >scripts/verify/run <<'STUB'
#!/bin/bash
echo "$*" >>"$RUN_LOG"
case " $* " in
  *" --alerts-at-end "*) echo "VERIFY RESULT: PASS app"; exit 0 ;;
  *) echo "00:01:00 failed: floor: new firing alerts"; echo "VERIFY RESULT: FAIL app"; exit 1 ;;
esac
STUB
RUN_LOG="$T/runs"; export RUN_LOG
since=$(($(date +%s) - 100))
: >"$RUN_LOG"; handoff_overlap() { :; }
verify_stack app "$since"
eq "window: no other apply -> one watch, its verdict" "1 1" "$(wc -l <"$RUN_LOG" | tr -d ' ') $(cat .verify_app.rc)"
: >"$RUN_LOG"; handoff_overlap() { echo $((since + 50)); }
verify_stack app "$since"
eq "window: an apply during the watch -> watched again" "2" "$(wc -l <"$RUN_LOG" | tr -d ' ')"
second=$(sed -n 2p "$RUN_LOG")
case "$second" in *"--since $since "*"--alerts-at-end"*) ok "window: the second watch keeps the bump's own start and judges at the end" ;; *) bad "window: the second watch keeps the bump's own start and judges at the end" "$second" ;; esac
w=$(sed -n 's/.*--window \([0-9]*\).*/\1/p' <<<"$second")
[ "$w" -ge 540 ] && [ "$w" -le 550 ] && ok "window: restarts 600 s from the other apply ($w s left)" || bad "window: restarts 600 s from the other apply" "$second"
eq "window: verdict from the restarted watch" "0" "$(cat .verify_app.rc)"
: >"$RUN_LOG"; handoff_overlap() { echo $(($(date +%s) + 30)); }
verify_stack app "$since"
eq "window: an apply after the watch ended changes nothing" "1 1" "$(wc -l <"$RUN_LOG" | tr -d ' ') $(cat .verify_app.rc)"
: >"$RUN_LOG"; handoff_overlap() { echo $((since - 50)); }
verify_stack app "$since"
eq "window: an apply before the bump's own changes nothing" "1" "$(wc -l <"$RUN_LOG" | tr -d ' ')"
unset -f handoff_overlap
unset RUN_LOG

# stage_overlap records an apply on hand-offs that share a namespace.
mkrepo; reset_fakes
mkdir -p stacks/other && touch stacks/other/terragrunt.hcl
printf 'VERIFY_NAMESPACES="app shared"\n' >stacks/app/verify.sh
printf 'VERIFY_NAMESPACES="shared"\n' >stacks/other/verify.sh
mkdir -p stacks/third && touch stacks/third/terragrunt.hcl && printf 'VERIFY_NAMESPACES="third"\n' >stacks/third/verify.sh
echo app >.rails_stacks
handoff_manifest renovate-rails-90 "$H1" | handoff_put >/dev/null
stage_overlap third >/dev/null
eq "overlap: a stack in other namespaces is not recorded" "" "$(cm_field renovate-rails-90 overlap.app)"
rm -f .rails_open_handoffs
t0=$(date +%s); stage_overlap other >/dev/null
o=$(cm_field renovate-rails-90 overlap.app)
[ -n "$o" ] && [ "$o" -ge "$t0" ] && ok "overlap: a stack sharing a namespace is recorded" || bad "overlap: a stack sharing a namespace is recorded" "$o"
jq '.data["overlap.app"] = "1"' "$CMS/renovate-rails-90" >"$T/x" && mv "$T/x" "$CMS/renovate-rails-90"
RAILS_HANDOFF=renovate-rails-90 stage_overlap app >/dev/null
eq "overlap: a verify pipeline's own applies do not count" "1" "$(cm_field renovate-rails-90 overlap.app)"
rm -f .rails_open_handoffs

# --- the CI apply lock: push pipelines and verify reverts never apply at once --
reset_fakes
HOSTNAME=wp-a PODS="wp-a wp-b" apply_lock >/dev/null
eq "lock: taken when free" "woodpecker/wp-a" "$(cm_field infra-apply-lock holder)"
eq "lock: a live holder makes another wait, then fail" "1" "$(HOSTNAME=wp-b PODS="wp-a wp-b" RAILS_APPLY_LOCK_WAIT=0 apply_lock >/dev/null 2>&1; echo $?)"
eq "lock: still the first holder's" "woodpecker/wp-a" "$(cm_field infra-apply-lock holder)"
HOSTNAME=wp-b PODS="wp-b" RAILS_APPLY_LOCK_WAIT=0 apply_lock >/dev/null
eq "lock: taken over when the holder's pod is gone (a killed pipeline)" "woodpecker/wp-b" "$(cm_field infra-apply-lock holder)"
HOSTNAME=wp-a PODS="wp-a wp-b" apply_unlock >/dev/null
eq "lock: release by a non-holder leaves it" "woodpecker/wp-b" "$(cm_field infra-apply-lock holder)"
HOSTNAME=wp-b PODS="wp-b" apply_unlock >/dev/null
eq "lock: released by its holder" "" "$(ls "$CMS")"

# In a Woodpecker pod the hostname is the step name, "apply" in every push
# pipeline. Two pipelines must still be two holders: each is its pod, found
# by its IP.
reset_fakes
mkdir -p "$T/sa" && echo woodpecker >"$T/sa/namespace"
export RAILS_SA_DIR="$T/sa" POD_IPS="10.1.0.1=wp-one 10.1.0.2=wp-two"
HOSTNAME=apply RAILS_POD_IP=10.1.0.1 PODS="wp-one wp-two" apply_lock >/dev/null
eq "lock: in a pod the holder is the pod, not the step hostname" "woodpecker/wp-one" "$(cm_field infra-apply-lock holder)"
eq "lock: a second pipeline with the same step hostname waits, then fails" "1" "$(HOSTNAME=apply RAILS_POD_IP=10.1.0.2 PODS="wp-one wp-two" RAILS_APPLY_LOCK_WAIT=0 apply_lock >/dev/null 2>&1; echo $?)"
HOSTNAME=apply RAILS_POD_IP=10.1.0.2 PODS="wp-one wp-two" apply_unlock >/dev/null
eq "lock: the second pipeline does not release the first one's lock" "woodpecker/wp-one" "$(cm_field infra-apply-lock holder)"
HOSTNAME=apply RAILS_POD_IP=10.1.0.2 PODS="wp-two" RAILS_APPLY_LOCK_WAIT=0 apply_lock >/dev/null
eq "lock: taken over once the first pod is gone" "woodpecker/wp-two" "$(cm_field infra-apply-lock holder)"
eq "lock: a pod that cannot name itself fails at once" "1" "$(HOSTNAME=apply RAILS_POD_IP=10.9.9.9 PODS="wp-two" RAILS_APPLY_LOCK_WAIT=60 apply_lock >/dev/null 2>&1; echo $?)"
unset RAILS_SA_DIR POD_IPS

# --- the push queue (stage_sync): a push never cancels a running apply ------
# newer_live_push: the newest push pipeline on master after this one that has
# not finished.
list='[{"number":20,"event":"push","branch":"master","status":"running"},
 {"number":19,"event":"manual","branch":"master","status":"running"},
 {"number":18,"event":"push","branch":"master","status":"pending"},
 {"number":17,"event":"push","branch":"other","status":"running"},
 {"number":16,"event":"push","branch":"master","status":"success"},
 {"number":14,"event":"push","branch":"master","status":"running"}]'
eq "queue: newest live push pipeline after this one" "20" "$(newer_live_push 15 <<<"$list")"
eq "queue: finished, manual and other-branch pipelines do not count" "" "$(newer_live_push 15 <<<"$(jq '[.[] | select(.number != 20 and .number != 18)]' <<<"$list")")"
eq "queue: an older live pipeline does not count" "" "$(newer_live_push 20 <<<"$list")"

# stage_sync takes the lock, then moves to the newest master: a verify
# pipeline's revert (CI skip) and a newer push are both there, and the
# commit applied is recorded in .run_sha for the last good apply.
WP_PUSH_LIST="$T/push-list"
fake_wp_api_queue() {
  case "$1 $2" in
    "GET /repos/82/pipelines?"*) [ -e "$WP_PUSH_LIST" ] || return 22; cat "$WP_PUSH_LIST" ;;
    *) fake_wp_api "$@" ;;
  esac
}
wp_api() { fake_wp_api_queue "$@"; }
sync_repo() {
  mkrepo; reset_fakes
  rm -rf "$T/origin.git" "$T/p"; git clone -q --bare . "$T/origin.git"
  git clone -q "$T/origin.git" "$T/p" 2>/dev/null
  git revert --no-edit "$R2" >/dev/null
  echo 'tag: v2.0.0' >stacks/app/values.yaml && git add -A && git commit -qm "human: newer push"
  git push -q "$T/origin.git" HEAD:master
  cd "$T/p" || exit 1
  PUSHED=$(git rev-parse HEAD)
}
sync_repo
echo '[{"number":30,"event":"push","branch":"master","status":"running"},{"number":31,"event":"push","branch":"master","status":"success"}]' >"$WP_PUSH_LIST"
CI_PIPELINE_NUMBER=30 HOSTNAME=wp-p PODS=wp-p stage_sync >/dev/null
eq "sync: at the newest master" "$(git --git-dir="$T/origin.git" rev-parse master)" "$(git rev-parse HEAD)"
eq "sync: records the commit it applies" "$(git rev-parse HEAD)" "$(cat .run_sha 2>/dev/null)"
eq "sync: holds the lock" "woodpecker/wp-p" "$(cm_field infra-apply-lock holder)"
eq "sync: not superseded by a finished pipeline" "" "$(cat .superseded 2>/dev/null)"

# A newer push pipeline still to run supersedes this one: no lock, no move.
sync_repo
echo '[{"number":30,"event":"push","branch":"master","status":"running"},{"number":32,"event":"push","branch":"master","status":"pending"}]' >"$WP_PUSH_LIST"
rc=$(CI_PIPELINE_NUMBER=30 HOSTNAME=wp-p PODS=wp-p stage_sync >/dev/null 2>&1; echo $?)
eq "sync: superseded by a newer pending push pipeline (exit 0)" "0 32" "$rc $(cat .superseded 2>/dev/null)"
eq "sync: a superseded pipeline takes no lock" "" "$(ls "$CMS")"
eq "sync: a superseded pipeline stays on its commit, no apply head" "$PUSHED " "$(git rev-parse HEAD) $(cat .run_sha 2>/dev/null)"

# While waiting for a live holder, a newer push pipeline supersedes it.
sync_repo
HOSTNAME=wp-a PODS="wp-a" apply_lock >/dev/null
echo '[{"number":33,"event":"push","branch":"master","status":"running"}]' >"$WP_PUSH_LIST"
rc=$(CI_PIPELINE_NUMBER=33 HOSTNAME=wp-p PODS="wp-a wp-p" RAILS_APPLY_LOCK_POLL=0 RAILS_APPLY_LOCK_WAIT=0 stage_sync >/dev/null 2>&1; echo $?)
eq "sync: no newer pipeline and a live holder: waits, then fails" "1" "$rc"
cat >"$T/flip" <<EOF
echo '[{"number":33,"event":"push","branch":"master","status":"running"},{"number":34,"event":"push","branch":"master","status":"pending"}]' >"$WP_PUSH_LIST"
EOF
sleep() { bash "$T/flip"; }
rc=$(CI_PIPELINE_NUMBER=33 HOSTNAME=wp-p PODS="wp-a wp-p" RAILS_APPLY_LOCK_POLL=0 RAILS_APPLY_LOCK_WAIT=60 stage_sync >/dev/null 2>&1; echo $?)
unset -f sleep
eq "sync: a push pipeline queued while waiting supersedes it" "0 34" "$rc $(cat .superseded 2>/dev/null)"
eq "sync: the holder keeps the lock" "woodpecker/wp-a" "$(cm_field infra-apply-lock holder)"

# Woodpecker not answering: no check, this pipeline applies (loses nothing).
sync_repo
rm -f "$WP_PUSH_LIST"
CI_PIPELINE_NUMBER=30 HOSTNAME=wp-p PODS=wp-p stage_sync >/dev/null 2>&1
eq "sync: Woodpecker down -> takes the lock and applies" "woodpecker/wp-p $(git --git-dir="$T/origin.git" rev-parse master)" "$(cm_field infra-apply-lock holder) $(cat .run_sha 2>/dev/null)"

# Master rewritten so this commit is gone: never apply the old tree.
sync_repo
echo '[]' >"$WP_PUSH_LIST"
git -C "$T/r" reset -q --hard "$BASE" && echo x >"$T/r/stacks/app/values.yaml" && git -C "$T/r" commit -qam rewrite && git -C "$T/r" push -qf "$T/origin.git" HEAD:master
rc=$(CI_PIPELINE_NUMBER=30 HOSTNAME=wp-p PODS=wp-p stage_sync >/dev/null 2>&1; echo $?)
eq "sync: master no longer holds this commit -> fails, no apply head" "1 $PUSHED" "$rc $(git rev-parse HEAD)$(cat .run_sha 2>/dev/null)"
unset -f kc wp_api git_auth

# --- file_issue: dedupe and token handling ----------------------------------
# Re-source to get the real file_issue (the stage tests above stub it), with
# forgejo_api stubbed: GET answers from STUB_*, POST is recorded.
cd "$REPO" || exit 1
# shellcheck source=/dev/null
source "$RAILS"
POSTFILE=$(mktemp)
posted() { cat "$POSTFILE"; }
forgejo_api() { # method path [body]; runs in a subshell, so POST goes to a file
  case "$1 $2" in
    "GET /issues"*) echo "${STUB_OPEN:-[]}" ;;
    "GET /labels"*) echo '[{"id":7,"name":"change"},{"id":12,"name":"broken"}]' ;;
    "POST /issues") printf '%s' "$3" >"$POSTFILE"; echo '{"number":321}' ;;
  esac
}
FORGEJO_TOKEN=t STUB_OPEN='[{"number":5,"title":"Renovate rails reverted: x"}]' file_issue "Renovate rails reverted: x" "body" >/dev/null
eq "file_issue: an open issue with the same title is not filed again" "" "$(posted)"
: >"$POSTFILE"
FORGEJO_TOKEN=t STUB_OPEN='[{"number":5,"title":"something else"}]' file_issue "Renovate rails reverted: y" "the body" >/dev/null
eq "file_issue: new issue gets the broken label" "12" "$(posted | jq -r '.labels[0]')"
eq "file_issue: new issue keeps title and body" "Renovate rails reverted: y|the body" "$(posted | jq -r '.title + "|" + .body')"
: >"$POSTFILE"
out=$(FORGEJO_TOKEN="" VAULT_ADDR="" file_issue "t" "b")
eq "file_issue: without a token nothing is posted" "" "$(posted)"
case "$out" in *"would file"*) ok "file_issue: without a token it logs instead" ;; *) bad "file_issue: without a token it logs instead" "$out" ;; esac
eq "file_issue: never fails the rails" "0" "$(FORGEJO_TOKEN="" VAULT_ADDR="" file_issue t b >/dev/null; echo $?)"
rm -f "$POSTFILE"

# --- gate --------------------------------------------------------------------
cd "$REPO" || exit 1
chain=$(gate_chain_alerts)
# Independent parse: every quoted fragment of the assignment, joined.
want=$(sed -n '/^UPGRADE_GATE_ALERTS=/,/[^\\]$/p' stacks/k8s-version-upgrade/scripts/upgrade-step.sh | grep -o "'[^']*'" | tr -d "'\n")
eq "gate: chain allowlist parsed from upgrade-step.sh" "$want" "$chain"
case "|$chain|" in *"|NodeDown|"*"|TraefikDown|"*) ok "gate: allowlist has NodeDown and TraefikDown" ;; *) bad "gate: allowlist has NodeDown and TraefikDown" "$chain" ;; esac
case "$chain" in *[!A-Za-z0-9\|]*) bad "gate: chain allowlist has unexpected characters" "$chain" ;; *) ok "gate: chain allowlist is names and pipes only" ;; esac
kured=$(gate_kured_regex)
case "$kured" in '^('*')$') ok "gate: kured alertFilterRegexp parsed" ;; *) bad "gate: kured alertFilterRegexp parsed" "$kured" ;; esac
alerts='{"data":{"alerts":[
 {"state":"firing","labels":{"alertname":"NodeDown","severity":"critical"}},
 {"state":"firing","labels":{"alertname":"BankSyncConsentExpired","severity":"critical"}},
 {"state":"pending","labels":{"alertname":"TraefikDown","severity":"critical"}},
 {"state":"firing","labels":{"alertname":"PostgreSQLDown","severity":"warning"}},
 {"state":"firing","labels":{"alertname":"NodeDiskPressure","severity":"warning"}}]}}'
eq "gate: allowlisted firing criticals and kured names block; others do not" "NodeDiskPressure NodeDown" "$(gate_match "$chain" "$kured" <<<"$alerts" | tr '\n' ' ' | sed 's/ $//')"
eq "gate: empty allowlist fails closed (every firing critical blocks)" "BankSyncConsentExpired NodeDown" "$(gate_match "" "" <<<"$alerts" | tr '\n' ' ' | sed 's/ $//')"
eq "gate: nothing firing" "" "$(gate_match "$chain" "$kured" <<<'{"data":{"alerts":[]}}')"

echo
echo "$passes passed, $fails failed"
[ "$fails" -eq 0 ]
