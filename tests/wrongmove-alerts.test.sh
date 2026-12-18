#!/usr/bin/env bash
# Checks the Wrongmove alerts offline: the Wrongmove alert group in
# stacks/monitoring (prometheus_chart_values.tpl) passes `promtool check
# rules` and tests/wrongmove-alerts/alerts.test.yml. A schedule pages 24h
# after its newest sighting, a blocked run and a failed scrape or alert job
# page at once, a due job pages after an hour, and a site with no freshness
# series after an hour. AI spend warns at 80% of the month's budget and is
# critical at 100%, a refused AI request pages at once, and a budget of 0
# (AI off) pages for neither. A web pod that has not read its cache feed for
# 5 minutes pages at 5 minutes.
#
# Needs docker with the prom/prometheus image, or PROMTOOL=<path> to a
# promtool binary of the same version (the release tarball has one).
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PROM_IMAGE="${WRONGMOVE_PROM_IMAGE:-prom/prometheus:v3.16.0}"
TPL="$HERE/stacks/monitoring/modules/monitoring/prometheus_chart_values.tpl"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0

# The rule group, cut out of the chart values. Rule groups sit at six spaces;
# the group ends at the next one.
awk '
  /^      - name: Wrongmove$/ { on = 1; print "groups:"; print substr($0, 7); next }
  on && /^      - name: / { exit }
  on { print substr($0, 7) }
' "$TPL" >"$TMP/wrongmove.rules.yml"
if ! grep -q '^- name: Wrongmove$' "$TMP/wrongmove.rules.yml"; then
  echo "FAIL: no \"- name: Wrongmove\" rule group in $TPL"; exit 1
fi
cp "$HERE/tests/wrongmove-alerts/alerts.test.yml" "$TMP/"
# promtool runs as nobody in the container; mktemp -d is 0700.
chmod 755 "$TMP" && chmod 644 "$TMP"/*.yml

promtool() {
  if [ -n "${PROMTOOL:-}" ]; then
    (cd "$TMP" && "$PROMTOOL" "$@")
  else
    docker run --rm --entrypoint promtool -v "$TMP:/w:ro" -w /w "$PROM_IMAGE" "$@"
  fi
}

if ! promtool check rules wrongmove.rules.yml >"$TMP/check.log" 2>&1; then
  echo "FAIL: promtool check rules"; cat "$TMP/check.log"; FAILS=$((FAILS + 1))
fi
if ! promtool test rules alerts.test.yml >"$TMP/test.log" 2>&1; then
  echo "FAIL: promtool test rules"; cat "$TMP/test.log"; FAILS=$((FAILS + 1))
fi

if [ "$FAILS" -eq 0 ]; then echo "PASS: wrongmove-alerts"; else echo "FAIL: $FAILS check(s)"; fi
exit "$FAILS"
