#!/usr/bin/env bash
# Every repo that ci-route builds (stacks/ci-route/repos.txt) gets its
# dependencies upgraded by the renovate-apps job (a `repository:` entry in
# stacks/renovate/files/config-apps.js), or says in
# stacks/renovate/files/not-renovated.txt why not. Viktor, 2027-01-01: our
# apps are upgraded by Renovate; until then eight running apps had been left
# off the list since they were built (docs/runbooks/renovate.md, "Adding an
# app repo").
# Run from the repo root; the paths can be overridden for the tests.
set -euo pipefail
REPOS_TXT=${REPOS_TXT:-stacks/ci-route/repos.txt}
CONFIG_APPS=${CONFIG_APPS:-stacks/renovate/files/config-apps.js}
NOT_RENOVATED=${NOT_RENOVATED:-stacks/renovate/files/not-renovated.txt}

lines() { sed -e 's/#.*//' "$1" | awk 'NF'; }
built=$(lines "$REPOS_TXT" | awk '{print $1}' | sort -u)
renovated=$(grep -oE "repository: *'[^']+'" "$CONFIG_APPS" | sed -E "s/repository: *'([^']+)'/\1/" | sort -u || true)
excluded=$(lines "$NOT_RENOVATED" | awk '{print $1}' | sort -u)
errors=0
err() { echo "check-renovate-coverage: $*" >&2; errors=$((errors + 1)); }

[ -n "$renovated" ] || err "no repository: entries found in $CONFIG_APPS"
while read -r repo reason; do
  [ -n "$reason" ] || err "$NOT_RENOVATED: $repo has no reason"
done < <(lines "$NOT_RENOVATED")
for repo in $(comm -23 <(echo "$built") <(printf '%s\n' "$renovated" "$excluded" | awk 'NF' | sort -u)); do
  err "$repo builds (in $REPOS_TXT) but Renovate does not upgrade it: add it to repositories in $CONFIG_APPS (docs/runbooks/renovate.md, \"Adding an app repo\"), or to $NOT_RENOVATED with the reason"
done
for repo in $(comm -23 <(echo "$excluded") <(echo "$built")); do
  err "$NOT_RENOVATED lists $repo, which no longer builds: delete its line"
done
for repo in $(comm -12 <(echo "$excluded") <(echo "$renovated")); do
  err "$repo is both in $CONFIG_APPS and in $NOT_RENOVATED: keep one"
done
[ "$errors" -eq 0 ] || exit 1
echo "check-renovate-coverage: $(echo "$built" | wc -l) building repos, all renovated or excluded with a reason"
