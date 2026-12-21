#!/usr/bin/env bash
# Checks the Basket alerts offline: the Basket alert group in
# stacks/monitoring (prometheus_chart_values.tpl) passes `promtool check
# rules` and tests/basket-alerts/alerts.test.yml. An active Source whose
# newest Run ended blocked, failed or empty pages at once and clears with
# its next ok Run; an active Source whose newest ok Run is older than its
# freshness limit pages 30 minutes later; an inactive Source pages for
# neither.
#
# Needs docker with the prom/prometheus image, or PROMTOOL=<path> to a
# promtool binary of the same version (the release tarball has one).
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PROM_IMAGE="${BASKET_PROM_IMAGE:-prom/prometheus:v3.16.0}"
TPL="$HERE/stacks/monitoring/modules/monitoring/prometheus_chart_values.tpl"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0

# The rule group, cut out of the chart values. Rule groups sit at six spaces;
# the group ends at the next one.
awk '
  /^      - name: Basket$/ { on = 1; print "groups:"; print substr($0, 7); next }
  on && /^      - name: / { exit }
  on { print substr($0, 7) }
' "$TPL" >"$TMP/basket.rules.yml"
if ! grep -q '^- name: Basket$' "$TMP/basket.rules.yml"; then
  echo "FAIL: no \"- name: Basket\" rule group in $TPL"; exit 1
fi
cp "$HERE/tests/basket-alerts/alerts.test.yml" "$TMP/"
# promtool runs as nobody in the container; mktemp -d is 0700.
chmod 755 "$TMP" && chmod 644 "$TMP"/*.yml

promtool() {
  if [ -n "${PROMTOOL:-}" ]; then
    (cd "$TMP" && "$PROMTOOL" "$@")
  else
    docker run --rm --entrypoint promtool -v "$TMP:/w:ro" -w /w "$PROM_IMAGE" "$@"
  fi
}

if ! promtool check rules basket.rules.yml >"$TMP/check.log" 2>&1; then
  echo "FAIL: promtool check rules"; cat "$TMP/check.log"; FAILS=$((FAILS + 1))
fi
if ! promtool test rules alerts.test.yml >"$TMP/test.log" 2>&1; then
  echo "FAIL: promtool test rules"; cat "$TMP/test.log"; FAILS=$((FAILS + 1))
fi

if [ "$FAILS" -eq 0 ]; then echo "PASS: basket-alerts"; else echo "FAIL: $FAILS check(s)"; fi
exit "$FAILS"
