#!/usr/bin/env bash
# Checks the device registry's tailnet alerts offline (ADR-0059 phase 2,
# wifi specs/001-device-registry role.tailnet): the "Device registry
# tailnet" rule group and the "Tailscale subnet router" group in
# stacks/monitoring (alert_rules/) pass `promtool check rules`
# and tests/device-registry-tailnet-alerts/alerts.test.yml:
#   HeadscalePolicyPushStale fires when the registry has not matched the
#     live policy for over an hour, including a registry that never did
#     (its gauge is 0), and stays quiet while the gauge is fresh;
#   HeadscalePolicyPushFailing fires after 10 minutes of failed passes and
#     stays quiet for a single failed pass;
#   HeadscalePolicyDrift fires for an hour after the drift counter steps;
#   HeadscaleApiKeyExpiring fires 14 days before the key expires;
#   TailscaleProbeReachesApiServer fires when the role-less probe node
#     reached the k8s API server;
#   RoleRequestMailFailing ("Device registry requests" group) fires for an
#     hour after a role request email failed, or an admin email was skipped,
#     and stays quiet for a requester without an email;
#   DeviceRegistryNetworkReadStale fires two hours and 10 minutes after
#     the last good phpIPAM network read, including a registry that never
#     read.
#   DeviceRegistryPhpipamTriggerFailing fires after 30 minutes of failed
#     phpIPAM import trigger passes and stays quiet for a shorter failure.
#
# Needs docker with the prom/prometheus image, or PROMTOOL=<path> to a
# promtool binary of the same version (the release tarball has one).
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PROM_IMAGE="${TAILNET_PROM_IMAGE:-prom/prometheus:v3.16.0}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0

# The rule groups, one file each in the monitoring stack's alert_rules/,
# joined into one rules file (each file starts with its own `groups:` line).
. "$HERE/tests/lib/alert-rules.sh"
echo "groups:" >"$TMP/tailnet.rules.yml"
for g in "Device registry tailnet" "Tailscale subnet router" "Device registry requests"; do
  RULES="$(alert_rules_file "$g")" || exit 1
  tail -n +2 "$RULES" >>"$TMP/tailnet.rules.yml"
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
