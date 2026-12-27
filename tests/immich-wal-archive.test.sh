#!/usr/bin/env bash
# Checks the "Immich Postgres WAL archive" alert group in stacks/monitoring
# (WAL archive, base backups and archive probe of the Immich Postgres;
# docs/plans/2026-12-27-mysql-immich-delta-backups.md): the group has the
# expected alerts, passes `promtool check rules`, and
# tests/immich-wal-archive/alerts.test.yml.
# Needs python3 with PyYAML, and docker.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PROM_IMAGE="${PG_WAL_PROM_IMAGE:-prom/prometheus:v3.5.0}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0

mkdir -p "$TMP/t"
# The rule group is one file of the monitoring stack's alert_rules/.
. "$HERE/tests/lib/alert-rules.sh"
RULES="$(alert_rules_file "Immich Postgres WAL archive")" || exit 1
python3 - "$RULES" "$TMP" <<'PY' || { echo "FAIL: cannot read the rule group"; exit 1; }
import sys, yaml
group = yaml.safe_load(open(sys.argv[1]))["groups"][0]
names = [r["alert"] for r in group["rules"]]
want = ["ImmichWalArchivingFailing", "ImmichPgWalLarge",
        "ImmichWalArchiveProbeStale", "ImmichBaseBackupStale",
        "ImmichRestoreTestFailed", "ImmichRestoreTestStale", "ImmichRestoreTestNeverRun",
        "ImmichWalOffsiteGap"]
if names != want:
    sys.exit(f"rules are {names}, expected {want}")
out = sys.argv[2]
yaml.safe_dump({"groups": [group]}, open(f"{out}/rules.yml", "w"), sort_keys=False)
for r in group["rules"]:
    r.pop("annotations", None)
yaml.safe_dump({"groups": [group]}, open(f"{out}/t/rules.yml", "w"), sort_keys=False)
PY
cp "$HERE/tests/immich-wal-archive/alerts.test.yml" "$TMP/t/"
chmod 755 "$TMP" "$TMP/t" && chmod 644 "$TMP"/*.yml "$TMP/t"/*
run_promtool() { docker run --rm --entrypoint promtool -v "$1:/w:ro" -w /w "$PROM_IMAGE" "${@:2}"; }
if ! run_promtool "$TMP" check rules rules.yml >"$TMP/check.log" 2>&1; then
  echo "FAIL: promtool check rules"; cat "$TMP/check.log"; FAILS=$((FAILS + 1))
fi
if ! run_promtool "$TMP/t" test rules alerts.test.yml >"$TMP/test.log" 2>&1; then
  echo "FAIL: promtool test rules"; cat "$TMP/test.log"; FAILS=$((FAILS + 1))
fi
if [ "$FAILS" -ne 0 ]; then exit 1; fi
echo "PASS: Immich Postgres WAL archive alerts"
