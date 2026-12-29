#!/usr/bin/env bash
# Checks the Renovate alerts offline: the "Renovate" rule group in
# stacks/monitoring (alert_rules/) passes `promtool check rules` and
# tests/renovate-alerts/alerts.test.yml:
#   RenovateNotSucceeding fires 13 hours after the last success while the
#     renovate Deployment runs, stays quiet while its kill switch holds it
#     at 0 replicas and for 13 hours after, and stays quiet while runs
#     succeed.
#
# Needs docker with the Prometheus image, or PROMTOOL=<path> to a promtool
# binary of the same version (the release tarball has one).
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PROM_IMAGE="${RENOVATE_PROM_IMAGE:-quay.io/prometheus/prometheus:v3.17.0}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0

. "$HERE/tests/lib/alert-rules.sh"
RULES="$(alert_rules_file "Renovate")" || exit 1
cp "$RULES" "$TMP/renovate.rules.yml"
cp "$HERE/tests/renovate-alerts/alerts.test.yml" "$TMP/"
# promtool runs as nobody in the container; mktemp -d is 0700.
chmod 755 "$TMP" && chmod 644 "$TMP"/*.yml

promtool() {
  if [ -n "${PROMTOOL:-}" ]; then
    (cd "$TMP" && "$PROMTOOL" "$@")
  else
    docker run --rm --entrypoint promtool -v "$TMP:/w:ro" -w /w "$PROM_IMAGE" "$@"
  fi
}

if ! promtool check rules renovate.rules.yml >"$TMP/check.log" 2>&1; then
  echo "FAIL: promtool check rules"; cat "$TMP/check.log"; FAILS=$((FAILS + 1))
fi
if ! promtool test rules alerts.test.yml >"$TMP/test.log" 2>&1; then
  echo "FAIL: promtool test rules"; cat "$TMP/test.log"; FAILS=$((FAILS + 1))
fi

if [ "$FAILS" -eq 0 ]; then echo "PASS: renovate-alerts"; else echo "FAIL: $FAILS check(s)"; fi
exit "$FAILS"
