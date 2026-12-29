#!/usr/bin/env bash
# Checks the Proxmox CSI leftover-volume alerts offline: the "Storage
# Drivers" rule group in stacks/monitoring (alert_rules/) passes `promtool
# check rules` and tests/csi-leftover-volume-alerts/alerts.test.yml:
#   CsiLeftoverVolume fires for a volume reported without a PV for 7 days,
#     and stays quiet for one that went away sooner or when there is none;
#   CsiGhostReconcileStale fires when the leftover pass stops reporting for
#     13 hours, and stays quiet while both passes report.
#
# Needs docker with the Prometheus image, or PROMTOOL=<path> to a promtool
# binary of the same version (the release tarball has one).
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PROM_IMAGE="${CSI_PROM_IMAGE:-quay.io/prometheus/prometheus:v3.17.0}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0

. "$HERE/tests/lib/alert-rules.sh"
RULES="$(alert_rules_file "Storage Drivers")" || exit 1
cp "$RULES" "$TMP/storage-drivers.rules.yml"
cp "$HERE/tests/csi-leftover-volume-alerts/alerts.test.yml" "$TMP/"
# promtool runs as nobody in the container; mktemp -d is 0700.
chmod 755 "$TMP" && chmod 644 "$TMP"/*.yml

promtool() {
  if [ -n "${PROMTOOL:-}" ]; then
    (cd "$TMP" && "$PROMTOOL" "$@")
  else
    docker run --rm --entrypoint promtool -v "$TMP:/w:ro" -w /w "$PROM_IMAGE" "$@"
  fi
}

if ! promtool check rules storage-drivers.rules.yml >"$TMP/check.log" 2>&1; then
  echo "FAIL: promtool check rules"; cat "$TMP/check.log"; FAILS=$((FAILS + 1))
fi
if ! promtool test rules alerts.test.yml >"$TMP/test.log" 2>&1; then
  echo "FAIL: promtool test rules"; cat "$TMP/test.log"; FAILS=$((FAILS + 1))
fi

if [ "$FAILS" -eq 0 ]; then echo "PASS: csi-leftover-volume-alerts"; else echo "FAIL: $FAILS check(s)"; fi
exit "$FAILS"
