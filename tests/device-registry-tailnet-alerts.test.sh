#!/usr/bin/env bash
# Checks the device registry's tailnet alerts offline (ADR-0059 phase 2,
# wifi specs/001-device-registry role.tailnet): the "Device registry
# tailnet" rule group and the "Tailscale subnet router" group in
# stacks/monitoring (prometheus_chart_values.tpl) pass `promtool check rules`
# and tests/device-registry-tailnet-alerts/alerts.test.yml:
#   HeadscalePolicyPushStale fires when the registry has not matched the
#     live policy for over an hour, including a registry that never did
#     (its gauge is 0), and stays quiet while the gauge is fresh;
#   HeadscalePolicyPushFailing fires after 10 minutes of failed passes and
#     stays quiet for a single failed pass;
#   HeadscalePolicyDrift fires for an hour after the drift counter steps;
#   HeadscaleApiKeyExpiring fires 14 days before the key expires;
#   TailscaleProbeReachesApiServer fires when the role-less probe node
#     reached the k8s API server.
#
# Needs docker with the prom/prometheus image, or PROMTOOL=<path> to a
# promtool binary of the same version (the release tarball has one).
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PROM_IMAGE="${TAILNET_PROM_IMAGE:-prom/prometheus:v3.16.0}"
TPL="$HERE/stacks/monitoring/modules/monitoring/prometheus_chart_values.tpl"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0

# The two rule groups, cut out of the chart values. Rule groups sit at six
# spaces; a group ends at the next one.
awk '
  BEGIN { print "groups:" }
  /^      - name: / { on = ($0 == "      - name: Device registry tailnet" || $0 == "      - name: Tailscale subnet router") }
  on { print substr($0, 7) }
' "$TPL" >"$TMP/tailnet.rules.yml"
for g in "Device registry tailnet" "Tailscale subnet router"; do
  if ! grep -q "^- name: $g\$" "$TMP/tailnet.rules.yml"; then
    echo "FAIL: no \"- name: $g\" rule group in $TPL"; exit 1
  fi
done
cp "$HERE/tests/device-registry-tailnet-alerts/alerts.test.yml" "$TMP/"
# promtool runs as nobody in the container; mktemp -d is 0700.
chmod 755 "$TMP" && chmod 644 "$TMP"/*.yml

promtool() {
  if [ -n "${PROMTOOL:-}" ]; then
    (cd "$TMP" && "$PROMTOOL" "$@")
  else
    docker run --rm --entrypoint promtool -v "$TMP:/w:ro" -w /w "$PROM_IMAGE" "$@"
  fi
}

if ! promtool check rules tailnet.rules.yml >"$TMP/check.log" 2>&1; then
  echo "FAIL: promtool check rules"; cat "$TMP/check.log"; FAILS=$((FAILS + 1))
fi
if ! promtool test rules alerts.test.yml >"$TMP/test.log" 2>&1; then
  echo "FAIL: promtool test rules"; cat "$TMP/test.log"; FAILS=$((FAILS + 1))
fi

if [ "$FAILS" -eq 0 ]; then echo "PASS: device-registry-tailnet-alerts"; else echo "FAIL: $FAILS check(s)"; fi
exit "$FAILS"
