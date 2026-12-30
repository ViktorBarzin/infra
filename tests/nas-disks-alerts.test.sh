#!/usr/bin/env bash
# Checks the NAS disk alerts offline: the "NAS Disks" rule group in
# stacks/monitoring (alert_rules/nas-disks.yaml) passes `promtool check rules`
# and tests/nas-disks-alerts/alerts.test.yml:
#   NASDisksNeverSleep fires when DSM's hibernation count has not moved across
#     4 fresh nightly reports, stays quiet when the disks sleep each day, and
#     stays quiet when the nightly read fails and the values stand still.
#
# Needs docker with the Prometheus image, or PROMTOOL=<path> to a promtool
# binary of the same version (the release tarball has one).
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PROM_IMAGE="${NAS_DISKS_PROM_IMAGE:-quay.io/prometheus/prometheus:v3.17.0}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0

. "$HERE/tests/lib/alert-rules.sh"
RULES="$(alert_rules_file "NAS Disks")" || exit 1
cp "$RULES" "$TMP/nas-disks.rules.yml"
cp "$HERE/tests/nas-disks-alerts/alerts.test.yml" "$TMP/"
# promtool runs as nobody in the container; mktemp -d is 0700.
chmod 755 "$TMP" && chmod 644 "$TMP"/*.yml

promtool() {
  if [ -n "${PROMTOOL:-}" ]; then
    (cd "$TMP" && "$PROMTOOL" "$@")
  else
    docker run --rm --entrypoint promtool -v "$TMP:/w:ro" -w /w "$PROM_IMAGE" "$@"
  fi
}

if ! promtool check rules nas-disks.rules.yml >"$TMP/check.log" 2>&1; then
  echo "FAIL: promtool check rules"; cat "$TMP/check.log"; FAILS=$((FAILS + 1))
fi
if ! promtool test rules alerts.test.yml >"$TMP/test.log" 2>&1; then
  echo "FAIL: promtool test rules"; cat "$TMP/test.log"; FAILS=$((FAILS + 1))
fi

if [ "$FAILS" -eq 0 ]; then echo "PASS: nas-disks-alerts"; else echo "FAIL: $FAILS check(s)"; fi
exit "$FAILS"
