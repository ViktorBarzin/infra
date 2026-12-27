#!/usr/bin/env bash
# Checks the HA fleet manager alerts offline: the "HA fleet manager" group in
# stacks/monitoring (alert_rules/ha-fleet-manager.yaml) passes `promtool check
# rules` and tests/ha-fleet-alerts/alerts.test.yml. The backup store warns
# 30 minutes after it passes 80% of its quota and names how full it is
# (backup.alert-near-quota); a Site whose newest backup is over 8 days old
# warns 30 minutes later and is named (backup.alert-stale); a worker that has
# not read the store for an hour, or a status no web pod has exported for an
# hour, warns 15 minutes later (a Prometheus restart that empties the head
# must not fire it). A PUT to the store's /sites/ answered other than 2xx
# warns at once, the first refusal of a new Traefik series too
# (backup.alert-upload-refused); a Site with no config export for 48 hours
# warns 30 minutes later and is named (config.alert-stale); a fleet repo
# whose GitHub copy has had no good push for 24 hours, or that has had none
# for 24 hours, warns 30 minutes later and is named (mirror.alert-broken).
#
# Needs docker with the prom/prometheus image, or PROMTOOL=<path> to a
# promtool binary of the same version (the release tarball has one).
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PROM_IMAGE="${HA_FLEET_PROM_IMAGE:-prom/prometheus:v3.16.0}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0

# The rule group is one file of the monitoring stack's alert_rules/.
. "$HERE/tests/lib/alert-rules.sh"
RULES="$(alert_rules_file "HA fleet manager")" || exit 1
cp "$RULES" "$TMP/ha-fleet.rules.yml"
for a in HAFleetBackupStoreNearFull HAFleetSiteBackupStale HAFleetBackupStatusStale \
  HAFleetBackupUploadRefused HAFleetConfigExportStale HAFleetRepoMirrorBroken; do
  grep -q "alert: $a\$" "$TMP/ha-fleet.rules.yml" || { echo "FAIL: no alert $a"; FAILS=$((FAILS + 1)); }
done
cp "$HERE/tests/ha-fleet-alerts/alerts.test.yml" "$TMP/"
# promtool runs as nobody in the container; mktemp -d is 0700.
chmod 755 "$TMP" && chmod 644 "$TMP"/*.yml

promtool() {
  if [ -n "${PROMTOOL:-}" ]; then
    (cd "$TMP" && "$PROMTOOL" "$@")
  else
    docker run --rm --entrypoint promtool -v "$TMP:/w:ro" -w /w "$PROM_IMAGE" "$@"
  fi
}

if ! promtool check rules ha-fleet.rules.yml >"$TMP/check.log" 2>&1; then
  echo "FAIL: promtool check rules"; cat "$TMP/check.log"; FAILS=$((FAILS + 1))
fi
if ! promtool test rules alerts.test.yml >"$TMP/test.log" 2>&1; then
  echo "FAIL: promtool test rules"; cat "$TMP/test.log"; FAILS=$((FAILS + 1))
fi

if [ "$FAILS" -eq 0 ]; then echo "PASS: ha-fleet-alerts"; else echo "FAIL: $FAILS check(s)"; fi
exit "$FAILS"
