#!/usr/bin/env bash
# Checks that a failed nightly run of the registry cache maintenance alerts,
# offline:
#   1. playbooks/files/registry-cache/registry-maintenance.sh runs against stub
#      docker and stub Python steps, once with registry-ghcr's garbage-collect
#      failing and once clean. The failed run exits 1 and writes step
#      garbage-collect-ghcr 0 to its metrics file; the clean run writes every
#      step 1. promtool check metrics accepts both files.
#   2. Both files become promtool input series: the failed run fires
#      RegistryMaintenanceStepFailed for garbage-collect-ghcr only, the clean
#      run fires nothing.
#   3. tests/registry-maintenance-alerts/alerts.test.yml: the dockerhub
#      garbage-collect exclusion, and when RegistryMaintenanceNotRunning and
#      RegistryMaintenanceMetricMissing fire.
#
# Needs docker with the prom/prometheus image, or PROMTOOL=<path> to a
# promtool binary of the same version.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PROM_IMAGE="${REGISTRY_PROM_IMAGE:-prom/prometheus:v3.16.0}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

. "$HERE/tests/lib/alert-rules.sh"
RULES="$(alert_rules_file "Registry cache maintenance")" || exit 1
cp "$RULES" "$TMP/registry-cache.rules.yml"
cp "$HERE/tests/registry-maintenance-alerts/alerts.test.yml" "$TMP/"

# --- 1. the script, fed a failed run and a clean run ---------------------
mkdir -p "$TMP/bin" "$TMP/registry"
cat >"$TMP/bin/docker" <<'EOF'
#!/bin/sh
# Fails `docker exec <container> registry garbage-collect ...` for $FAIL_GC.
[ "$1" = exec ] && [ "$2" = "${FAIL_GC:-none}" ] && exit 1
exit 0
EOF
printf 'import sys\nsys.exit(0)\n' >"$TMP/registry/expire-unscheduled.py"
printf 'import sys\nsys.exit(0)\n' >"$TMP/registry/fix-broken-blobs.sh"
chmod +x "$TMP/bin/docker"

run() { # <name> <container whose GC fails, or none>
    FAIL_GC=$2 LOG="$TMP/$1.log" LOCK="$TMP/$1.lock" REGISTRY_DIR="$TMP/registry" \
        DOCKER="$TMP/bin/docker" METRICS="$TMP/$1.prom" \
        bash "$HERE/playbooks/files/registry-cache/registry-maintenance.sh"
}
run failed registry-ghcr
[ $? = 1 ] || fail "the failed run did not exit 1"
grep -qx 'registry_maintenance_step_success{step="garbage-collect-ghcr"} 0' "$TMP/failed.prom" \
    || fail "the failed run did not record garbage-collect-ghcr 0"
[ "$(grep -c ' 0$' "$TMP/failed.prom")" = 1 ] || fail "the failed run recorded more than one failed step"
run clean none
[ $? = 0 ] || fail "the clean run did not exit 0"
[ "$(grep -c '^registry_maintenance_step_success{.*} 1$' "$TMP/clean.prom")" = 9 ] \
    || fail "the clean run did not record 9 successful steps"

# --- 2. the two runs' metrics, as Prometheus would scrape them ------------
# job is the scrape job's label; the finish time becomes 0, promtool's start.
series() { # <prom file>
    grep -v '^#' "$1" | sed -E \
        -e 's/^(registry_maintenance_last_run_timestamp_seconds) .*/\1{job="registry-cache-host"} 0/' \
        -e 's/\{step=/{job="registry-cache-host",step=/' |
        while read -r name value; do
            printf "      - series: '%s'\n        values: '%sx60'\n" "$name" "$value"
        done
}
cat >"$TMP/runs.test.yml" <<EOF
rule_files:
  - registry-cache.rules.yml
evaluation_interval: 1m
tests:
  - interval: 1m
    input_series:
$(series "$TMP/failed.prom")
    alert_rule_test:
      - eval_time: 30m
        alertname: RegistryMaintenanceStepFailed
        exp_alerts:
          - exp_labels: {job: registry-cache-host, step: garbage-collect-ghcr, severity: warning}
            exp_annotations:
              summary: Registry cache maintenance step garbage-collect-ghcr failed in the last nightly run
              description: |-
                $(grep -F 'description: "The 02:00 run' "$TMP/registry-cache.rules.yml" | sed -E 's/^ *description: "(.*)"$/\1/; s/\\"/"/g')
      - eval_time: 30m
        alertname: RegistryMaintenanceNotRunning
        exp_alerts: []
      - eval_time: 30m
        alertname: RegistryMaintenanceMetricMissing
        exp_alerts: []
  - interval: 1m
    input_series:
$(series "$TMP/clean.prom")
    alert_rule_test:
      - eval_time: 30m
        alertname: RegistryMaintenanceStepFailed
        exp_alerts: []
      - eval_time: 30m
        alertname: RegistryMaintenanceNotRunning
        exp_alerts: []
      - eval_time: 30m
        alertname: RegistryMaintenanceMetricMissing
        exp_alerts: []
EOF

# promtool runs as nobody in the container; mktemp -d is 0700.
chmod 755 "$TMP" && chmod 644 "$TMP"/*.yml "$TMP"/*.prom
promtool() {
    if [ -n "${PROMTOOL:-}" ]; then
        (cd "$TMP" && "$PROMTOOL" "$@")
    else
        docker run -i --rm --entrypoint promtool -v "$TMP:/w:ro" -w /w "$PROM_IMAGE" "$@"
    fi
}
for f in failed clean; do
    promtool check metrics <"$TMP/$f.prom" >"$TMP/check-$f.log" 2>&1 || { fail "promtool check metrics $f.prom"; cat "$TMP/check-$f.log"; }
done
promtool check rules registry-cache.rules.yml >"$TMP/check.log" 2>&1 || { fail "promtool check rules"; cat "$TMP/check.log"; }
# --- 2 and 3 ---------------------------------------------------------------
promtool test rules runs.test.yml >"$TMP/runs.log" 2>&1 || { fail "the scripted runs"; cat "$TMP/runs.log"; }
promtool test rules alerts.test.yml >"$TMP/test.log" 2>&1 || { fail "alerts.test.yml"; cat "$TMP/test.log"; }

if [ "$FAILS" -eq 0 ]; then echo "PASS: registry-maintenance-alerts"; else echo "FAIL: $FAILS check(s)"; fi
exit "$FAILS"
