#!/usr/bin/env bash
# Checks the Wrongmove stale-scrape alerts offline: the Wrongmove alert group
# in stacks/monitoring (prometheus_chart_values.tpl) passes `promtool check
# rules` and tests/wrongmove-freshness/alerts.test.yml. Rent pages after 30h
# without a scrape, buy after 8d 6h, and a missing freshness series after 1h.
#
# Needs docker with the prom/prometheus image.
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
cp "$HERE/tests/wrongmove-freshness/alerts.test.yml" "$TMP/"
# promtool runs as nobody in the container; mktemp -d is 0700.
chmod 755 "$TMP" && chmod 644 "$TMP"/*.yml
if ! docker run --rm --entrypoint promtool -v "$TMP:/w:ro" -w /w "$PROM_IMAGE" check rules wrongmove.rules.yml >"$TMP/check.log" 2>&1; then
  echo "FAIL: promtool check rules"; cat "$TMP/check.log"; FAILS=$((FAILS + 1))
fi
if ! docker run --rm --entrypoint promtool -v "$TMP:/w:ro" -w /w "$PROM_IMAGE" test rules alerts.test.yml >"$TMP/test.log" 2>&1; then
  echo "FAIL: promtool test rules"; cat "$TMP/test.log"; FAILS=$((FAILS + 1))
fi

if [ "$FAILS" -eq 0 ]; then echo "PASS: wrongmove-freshness"; else echo "FAIL: $FAILS check(s)"; fi
exit "$FAILS"
