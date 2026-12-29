#!/bin/bash
# Tests for scripts/offinfra-onboard. Fakes for vault, gh and curl on PATH
# record every call; the clone's Forgejo remote is a local bare repo whose
# path contains the Forgejo host name, so fetch and push stay on disk.
# Run: bash scripts/offinfra-onboard.test.sh   (needs bash, git, jq, python3; no network)
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$ROOT/scripts/offinfra-onboard"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fails=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }

mkdir -p "$WORK/bin"
cat >"$WORK/bin/vault" <<'EOF'
#!/bin/bash
echo "vault-value"
EOF
# gh: the GitHub repo does not exist yet; everything else succeeds.
cat >"$WORK/bin/gh" <<'EOF'
#!/bin/bash
echo "gh $*" >>"$CALLS"
case "$*" in
  "api repos/ViktorBarzin/demo --jq {archived,private}") exit 1 ;;
  "api repos/ViktorBarzin/demo --jq .id") echo 4242 ;;
  "api repos/ViktorBarzin/demo --jq .default_branch") echo master ;;
esac
exit 0
EOF
# curl: Forgejo answers no mirrors, Woodpecker knows no repos and registers id 77.
cat >"$WORK/bin/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >>"$CALLS"
case "$*" in
  *forge_remote_id=*) echo '{"id":77}' ;;
  *"repos?perPage=100"*) echo '[]' ;;
  *push_mirrors*) echo '[]' ;;
  */api/v1/repos/viktor/demo) echo "{\"private\":${DEMO_PRIVATE:-false}}" ;;
  *) echo '{}' ;;
esac
exit 0
EOF
chmod +x "$WORK/bin/"*

# new_clone <dir>: a clone of a fresh Forgejo stand-in, with the template's own
# workflow files committed.
new_clone() {
  local remote="$WORK/$1/forgejo.viktorbarzin.me/viktor/demo.git"
  mkdir -p "$(dirname "$remote")"
  git init -q --bare -b master "$remote"
  git init -q -b master "$WORK/$1/clone"
  (
    cd "$WORK/$1/clone" || exit 1
    git config user.email t@example.com && git config user.name t
    mkdir -p .github/workflows .woodpecker
    echo "# the template's build" >.github/workflows/build.yml
    echo "# the template's deploy" >.woodpecker/deploy.yml
    git add -A && git commit -qm init
    git remote add forgejo "$remote"
    git push -q forgejo master
  )
  echo "$WORK/$1/clone"
}

run_onboard() { # <clone> <args...> -> sets OUT, RC
  local clone=$1; shift
  : >"$CALLS"
  OUT=$(cd "$WORK" && HOME="$WORK/home" PATH="$WORK/bin:$PATH" \
    bash "$SCRIPT" demo --clone "$clone" --namespace demo "$@" 2>&1)
  RC=$?
}

mkdir -p "$WORK/home"
echo "https://viktor:fj-token@forgejo.viktorbarzin.me" >"$WORK/home/.git-credentials"
export CALLS="$WORK/calls"

# --keep-workflows: the template's files stay, the variable is set.
clone=$(new_clone keep)
run_onboard "$clone" --deploy "demo=migrate,demo" --keep-workflows
[ "$RC" = 0 ] && pass "--keep-workflows runs" || { fail "--keep-workflows exits $RC"; echo "$OUT"; }
[ "$(cat "$clone/.github/workflows/build.yml")" = "# the template's build" ] \
  && pass "--keep-workflows keeps build.yml" || fail "--keep-workflows replaced build.yml"
[ "$(cat "$clone/.woodpecker/deploy.yml")" = "# the template's deploy" ] \
  && pass "--keep-workflows keeps deploy.yml" || fail "--keep-workflows replaced deploy.yml"
grep -qx "gh variable set WOODPECKER_REPO_ID -R ViktorBarzin/demo --body 77" "$CALLS" \
  && pass "sets the WOODPECKER_REPO_ID repo variable" || { fail "WOODPECKER_REPO_ID not set"; cat "$CALLS"; }

# Without the flag the generic workflows are rendered, as before.
clone=$(new_clone render)
run_onboard "$clone" --deploy "demo=demo"
[ "$RC" = 0 ] && pass "default run" || { fail "default run exits $RC"; echo "$OUT"; }
grep -q "ghcr.io/viktorbarzin/demo" "$clone/.github/workflows/build.yml" \
  && pass "default run renders build.yml" || fail "default run did not render build.yml"
grep -q "kubectl -n demo set image deployment/demo" "$clone/.woodpecker/deploy.yml" \
  && pass "default run renders deploy.yml" || fail "default run did not render deploy.yml"
grep -qx "gh variable set WOODPECKER_REPO_ID -R ViktorBarzin/demo --body 77" "$CALLS" \
  && pass "default run sets WOODPECKER_REPO_ID" || fail "default run did not set WOODPECKER_REPO_ID"
# ci-route starts every build from the Forgejo push (docs/architecture/ci-cd.md,
# "ci-route"): no GitHub push trigger, no Woodpecker relay, and the repo joins
# through one line in stacks/ci-route/repos.txt. The rendered build.yml on
# master is ci-route's default, so it needs no .ci-route.yml.
python3 -c "import yaml,sys;w=yaml.safe_load(open(sys.argv[1]));sys.exit('push' in w[True])" "$clone/.github/workflows/build.yml" \
  && pass "default run drops the GitHub push trigger" || fail "default run kept the GitHub push trigger"
[ ! -e "$clone/.woodpecker/build.yml" ] \
  && pass "default run writes no Woodpecker relay" || fail "default run wrote .woodpecker/build.yml"
[ ! -e "$clone/.ci-route.yml" ] \
  && pass "default run needs no .ci-route.yml" || fail "default run wrote .ci-route.yml for the default build"
git -C "$clone" diff --quiet HEAD -- .github/workflows/build.yml \
  && pass "default run commits the migrated build.yml" || fail "default run left build.yml uncommitted"
echo "$OUT" | grep -q "stacks/ci-route/repos.txt" \
  && pass "default run names the repos.txt step" || fail "default run does not name the repos.txt step"
echo "$OUT" | grep -q "woodpecker_api_token" \
  && fail "default run still asks for woodpecker_api_token" || pass "default run asks for no Woodpecker token"
run_onboard "$clone" --deploy "demo=demo"
[ "$RC" = 0 ] && [ ! -e "$clone/.woodpecker/build.yml" ] \
  && pass "a second run changes nothing" || { fail "a second run exits $RC or wrote a relay"; echo "$OUT"; }

# A workflow with path rules gets them in .ci-route.yml, which is committed.
clone=$(new_clone rules)
cat >"$clone/.github/workflows/build.yml" <<'WF'
on:
  push:
    branches: [master]
    paths-ignore: ["docs/**"]
  workflow_dispatch: {}
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo build
WF
git -C "$clone" commit -qam "a build with a path rule" && git -C "$clone" push -q forgejo master
run_onboard "$clone" --deploy "demo=demo" --keep-workflows
python3 - "$ROOT/ci/route" "$clone/.ci-route.yml" <<'PY' && pass "path rules go to .ci-route.yml" || fail "no .ci-route.yml with the path rule"
import sys
sys.path.insert(0, sys.argv[1])
import rules
(rule,) = rules.parse_rules(open(sys.argv[2]).read())
assert rule == rules.Rule("build.yml", branches=("master",), paths_ignore=("docs/**",)), rule
PY
git -C "$clone" ls-files --error-unmatch .ci-route.yml >/dev/null 2>&1 \
  && pass "the rules file is committed" || fail "the rules file is not committed"

# A CronJob on the app image moves with each deploy, after the Deployments
# roll out: infra keeps its image under CI_SETS_IMAGE, so it runs a pinned tag
# and its nodes pull it once.
clone=$(new_clone cronjob)
run_onboard "$clone" --deploy "demo=demo" --cronjob "demo-nightly=worker,migrate"
[ "$RC" = 0 ] && pass "--cronjob runs" || { fail "--cronjob exits $RC"; echo "$OUT"; }
python3 - "$clone/.woodpecker/deploy.yml" <<'PY' && pass "--cronjob sets the CronJob image after the rollout" || fail "--cronjob did not render the CronJob step"
import sys, yaml
cmds = yaml.safe_load(open(sys.argv[1]))["steps"][0]["commands"]
want = "kubectl -n demo set image cronjob/demo-nightly worker=${IMAGE_NAME}:${IMAGE_TAG} migrate=${IMAGE_NAME}:${IMAGE_TAG}"
assert want in cmds, cmds
assert cmds.index(want) > cmds.index("kubectl -n demo rollout status deployment/demo --timeout=300s"), cmds
PY

# A repo with CronJobs only gets a deploy pipeline too, and the build triggers it.
clone=$(new_clone cronjobonly)
run_onboard "$clone" --cronjob "demo-sync=sync"
[ "$RC" = 0 ] && pass "--cronjob without --deploy runs" || { fail "--cronjob without --deploy exits $RC"; echo "$OUT"; }
grep -q "kubectl -n demo set image cronjob/demo-sync sync=" "$clone/.woodpecker/deploy.yml" \
  && pass "a CronJob-only repo gets deploy.yml" || fail "a CronJob-only repo got no deploy.yml"
grep -q "api/repos/77/pipelines" "$clone/.github/workflows/build.yml" \
  && pass "a CronJob-only build triggers the deploy" || fail "a CronJob-only build does not trigger the deploy"
grep -qx "gh variable set WOODPECKER_REPO_ID -R ViktorBarzin/demo --body 77" "$CALLS" \
  && pass "a CronJob-only repo is registered in Woodpecker" || fail "a CronJob-only repo was not registered"

# --no-deploy registers nothing in Woodpecker, so there is no id to set.
clone=$(new_clone nodeploy)
run_onboard "$clone" --no-deploy --keep-workflows
[ "$RC" = 0 ] && pass "--no-deploy runs" || { fail "--no-deploy exits $RC"; echo "$OUT"; }
grep -q "variable set WOODPECKER_REPO_ID" "$CALLS" \
  && fail "--no-deploy set WOODPECKER_REPO_ID" || pass "--no-deploy sets no repo variable"

# Dry run: says what it would do, changes nothing.
clone=$(new_clone dry)
run_onboard "$clone" --deploy "demo=demo" --keep-workflows --dry-run
[ "$RC" = 0 ] && pass "dry run" || { fail "dry run exits $RC"; echo "$OUT"; }
grep -q "DRY: gh variable set WOODPECKER_REPO_ID" <<<"$OUT" \
  && pass "dry run reports the variable" || { fail "dry run does not report the variable"; echo "$OUT"; }
grep -q "variable set" "$CALLS" && fail "dry run called gh variable set" || pass "dry run sets nothing"

# The rendered build is one job (GitHub bills every job a whole minute): the
# image builds in the background while the test steps run, and the push waits
# for both. GitHub's runners build on their own Docker with an inline cache;
# setup-buildx runs only on the homelab runner (docs/architecture/ci-cd.md,
# "GitHub Actions minutes").
printf '      - name: Unit tests\n        run: echo testing\n' >"$WORK/tests.yml"
clone=$(new_clone shape)
run_onboard "$clone" --deploy "demo=demo" --test-steps "$WORK/tests.yml"
python3 - "$clone/.github/workflows/build.yml" <<'PY' && pass "the build is one job: checks alongside the image, push after both" || fail "the build is not in the one-job shape"
import sys, yaml
w = yaml.safe_load(open(sys.argv[1]))
assert list(w["jobs"]) == ["build"], list(w["jobs"])
steps = w["jobs"]["build"]["steps"]
at = lambda pred: next(i for i, s in enumerate(steps) if pred(s))
buildx = [s for s in steps if str(s.get("uses", "")).startswith("docker/setup-buildx-action@")]
assert len(buildx) == 1 and buildx[0]["if"] == "inputs.runner == 'homelab'", buildx
assert buildx[0]["with"]["driver"] == "remote"
start = at(lambda s: s.get("name") == "Start the image build")
tests = at(lambda s: s.get("name") == "Unit tests")
wait = at(lambda s: s.get("name") == "Wait for the image build")
push = at(lambda s: str(s.get("uses", "")).startswith("docker/build-push-action@"))
restore = at(lambda s: s.get("name") == "Restore the checkout")
assert start < tests < restore < wait < push, (start, tests, restore, wait, push)
assert "type=gha" not in open(sys.argv[1]).read()
assert steps[-1]["if"] == "failure()" and "SLACK_WEBHOOK" in steps[-1]["run"]
PY
# GitHub runs each step as `bash -eo pipefail` in a shell of its own; the
# wait step must carry the background build's exit code, failure included.
for code in 0 17; do
  fake="$WORK/fake-$code"; mkdir -p "$fake"
  printf '#!/bin/sh\nsleep 0.2\nexit %s\n' "$code" >"$fake/docker"; chmod +x "$fake/docker"
  python3 - "$clone/.github/workflows/build.yml" "$fake" <<'PY'
import sys, yaml
w = yaml.safe_load(open(sys.argv[1]))
s = {x.get("name"): x for x in w["jobs"]["build"]["steps"]}
open(sys.argv[2] + "/start.sh", "w").write(s["Start the image build"]["run"])
open(sys.argv[2] + "/wait.sh", "w").write(s["Wait for the image build"]["run"])
PY
  (cd "$fake" && PATH="$fake:$PATH" RUNNER_TEMP="$fake" CACHE_FROM="" bash --noprofile --norc -eo pipefail start.sh \
    && PATH="$fake:$PATH" RUNNER_TEMP="$fake" bash --noprofile --norc -eo pipefail wait.sh >/dev/null 2>&1)
  got=$?
  [ "$got" = "$code" ] && pass "a background build that exits $code fails the wait step with $code" \
    || fail "a background build that exits $code made the wait step exit $got"
done

# The mirror takes the Forgejo repo's visibility; there is no flag for it.
clone=$(new_clone public)
run_onboard "$clone" --deploy "demo=demo" --keep-workflows
grep -qx "gh repo create ViktorBarzin/demo --public" "$CALLS" \
  && pass "a public Forgejo repo gets a public mirror" || { fail "public Forgejo repo: no public mirror"; grep "repo create" "$CALLS"; }
clone=$(new_clone private)
DEMO_PRIVATE=true run_onboard "$clone" --deploy "demo=demo" --keep-workflows
grep -qx "gh repo create ViktorBarzin/demo --private" "$CALLS" \
  && pass "a private Forgejo repo gets a private mirror" || { fail "private Forgejo repo: no private mirror"; grep "repo create" "$CALLS"; }

run_onboard "$clone" --deploy "demo=demo" --no-such-flag
[ "$RC" != 0 ] && grep -q "unknown flag: --no-such-flag" <<<"$OUT" \
  && pass "an unknown flag is refused" || fail "an unknown flag was accepted"

echo
[ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
