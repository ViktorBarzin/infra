#!/usr/bin/env bash
# Checks the "Postgres WAL archive" alert group in stacks/monitoring
# (pg-cluster-v18's WAL archive, base backups and restore test;
# docs/plans/2026-12-26-postgres-wal-archive.md): the group has the expected
# alerts, passes `promtool check rules`, and tests/pg-wal-archive/alerts.test.yml.
# Needs python3 with PyYAML, and docker.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PROM_IMAGE="${PG_WAL_PROM_IMAGE:-prom/prometheus:v3.5.0}"
TPL="$HERE/stacks/monitoring/modules/monitoring/prometheus_chart_values.tpl"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0

mkdir -p "$TMP/t"
python3 - "$TPL" "$TMP" <<'PY' || { echo "FAIL: cannot cut the rule group out"; exit 1; }
import re, sys, yaml
text = open(sys.argv[1]).read().replace("$${", "${")
m = re.search(r"^      - name: Postgres WAL archive\n        rules:\n(.*?)(?=^      - name: )", text, re.M | re.S)
if not m:
    sys.exit("no 'Postgres WAL archive' rule group")
group = yaml.safe_load("- name: Postgres WAL archive\n  rules:\n" + re.sub(r"^ {6}", "", m.group(1), flags=re.M))[0]
names = [r["alert"] for r in group["rules"]]
want = ["PGWalArchivingFailing", "PGBaseBackupStale", "PGWalArchiveBucketNearQuota",
        "PGRestoreTestFailed", "PGRestoreTestStale", "PGRestoreTestNeverRun"]
if names != want:
    sys.exit(f"rules are {names}, expected {want}")
out = sys.argv[2]
yaml.safe_dump({"groups": [group]}, open(f"{out}/rules.yml", "w"), sort_keys=False)
for r in group["rules"]:
    r.pop("annotations", None)
yaml.safe_dump({"groups": [group]}, open(f"{out}/t/rules.yml", "w"), sort_keys=False)
PY
cp "$HERE/tests/pg-wal-archive/alerts.test.yml" "$TMP/t/"
chmod 755 "$TMP" "$TMP/t" && chmod 644 "$TMP"/*.yml "$TMP/t"/*
run_promtool() { docker run --rm --entrypoint promtool -v "$1:/w:ro" -w /w "$PROM_IMAGE" "${@:2}"; }
if ! run_promtool "$TMP" check rules rules.yml >"$TMP/check.log" 2>&1; then
  echo "FAIL: promtool check rules"; cat "$TMP/check.log"; FAILS=$((FAILS + 1))
fi
if ! run_promtool "$TMP/t" test rules alerts.test.yml >"$TMP/test.log" 2>&1; then
  echo "FAIL: promtool test rules"; cat "$TMP/test.log"; FAILS=$((FAILS + 1))
fi
if [ "$FAILS" -ne 0 ]; then exit 1; fi
echo "PASS: Postgres WAL archive alerts"
