#!/usr/bin/env bash
# Checks stacks/cnpg/modules/cnpg/files/barman-cloud-postrender.sh against the
# pinned plugin-barman-cloud chart: the rendered Deployment loses its one
# `--leader-elect` arg and nothing else, and a chart without that line fails
# the post-renderer instead of passing through. Needs helm and network access
# to the chart repository.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PR="$HERE/stacks/cnpg/modules/cnpg/files/barman-cloud-postrender.sh"
TF="$HERE/stacks/cnpg/modules/cnpg/barman_cloud.tf"
VERSION=$(sed -n 's/^ *version *= *"\([0-9.]*\)".*/\1/p' "$TF" | tail -1)
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

helm template plugin-barman-cloud plugin-barman-cloud \
  --repo https://cloudnative-pg.github.io/charts --version "$VERSION" \
  -n cnpg-system --kube-version 1.35.0 \
  --set certificate.createClientCertificate=false \
  --set certificate.createServerCertificate=false \
  --set certificate.createIssuer=false > "$TMP/in.yaml" || { echo "FAIL: helm template"; exit 1; }

grep -q -- '- --leader-elect$' "$TMP/in.yaml" || fail "chart $VERSION no longer renders --leader-elect"
if bash "$PR" < "$TMP/in.yaml" > "$TMP/out.yaml"; then
  grep -q -- '--leader-elect' "$TMP/out.yaml" && fail "--leader-elect still present"
  removed=$(diff "$TMP/in.yaml" "$TMP/out.yaml" | grep -c '^<')
  added=$(diff "$TMP/in.yaml" "$TMP/out.yaml" | grep -c '^>')
  if [ "$removed" -ne 1 ] || [ "$added" -ne 0 ]; then fail "expected one line removed, got -$removed +$added"; fi
else
  fail "post-renderer failed on the pinned chart"
fi

grep -v -- '--leader-elect' "$TMP/in.yaml" > "$TMP/none.yaml"
bash "$PR" < "$TMP/none.yaml" > /dev/null 2>&1 && fail "post-renderer passed a chart without --leader-elect"

if [ "$FAILS" -ne 0 ]; then exit 1; fi
echo "PASS: cnpg barman-cloud post-renderer"
