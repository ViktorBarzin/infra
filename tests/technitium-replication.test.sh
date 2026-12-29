#!/usr/bin/env bash
# Checks Technitium replication offline:
#
#   1. The technitium-config Job's script (stacks/technitium/modules/technitium/
#      files/technitium-config), with pytest against a real Technitium primary
#      and replica in docker (the image tag in ha.tf): the catalog zone reaches
#      the replica (a Forwarder as SecondaryForwarder), NOTIFY works, keys,
#      policies and records are set, and a second run writes nothing.
#   2. The "Internal DNS freshness" alert group in stacks/monitoring
#      (alert_rules/internal-dns-freshness.yaml) with a real promtool: the group
#      passes `promtool check rules`, and the unit tests in
#      tests/technitium-replication/alerts.test.yml say what fires and when
#      (replica SOA serial behind the primary, SOA probe failing,
#      internal-view-sync stale or refusing an unsafe plan).
# Needs python3 (pytest, PyYAML) and docker with the technitium/dns-server and
# prom/prometheus images.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PROM_IMAGE="${PROM_IMAGE:-prom/prometheus:v3.5.0}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0

# 1. pytest. It skips itself when docker or the image is missing, so pull it.
IMAGE="$(grep -o 'technitium/dns-server:[0-9.]*' "$HERE/stacks/technitium/modules/technitium/ha.tf" | head -1)"
docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull -q "$IMAGE" >/dev/null
if ! (cd "$HERE/stacks/technitium/modules/technitium/files/technitium-config" \
      && python3 -m pytest technitium_config_test.py -q -p no:cacheprovider); then
  echo "FAIL: technitium_config_test.py"; FAILS=$((FAILS + 1))
fi

# 2. promtool.

# The rule group is one file of the monitoring stack's alert_rules/.
. "$HERE/tests/lib/alert-rules.sh"
RULES="$(alert_rules_file "Internal DNS freshness")" || exit 1
cp "$RULES" "$TMP/dns.rules.yml"

mkdir -p "$TMP/t"
cp "$HERE/tests/technitium-replication/alerts.test.yml" "$TMP/t/"
# The unit tests compare labels; `check rules` parses every annotation
# template, so the copy the tests run on drops the annotations.
python3 - "$TMP/dns.rules.yml" "$TMP/t/dns.rules.yml" <<'PY' || { echo "FAIL: cannot parse the rule group"; exit 1; }
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
for g in doc["groups"]:
    for r in g["rules"]:
        r.pop("annotations", None)
yaml.safe_dump(doc, open(sys.argv[2], "w"), sort_keys=False)
PY
# promtool runs as nobody in the container.
chmod 755 "$TMP" "$TMP/t" && chmod 644 "$TMP/dns.rules.yml" "$TMP/t/"*
if ! docker run --rm --entrypoint promtool -v "$TMP:/w:ro" -w /w "$PROM_IMAGE" check rules dns.rules.yml >"$TMP/check.log" 2>&1; then
  echo "FAIL: promtool check rules"; cat "$TMP/check.log"; FAILS=$((FAILS + 1))
fi
if ! docker run --rm --entrypoint promtool -v "$TMP/t:/w:ro" -w /w "$PROM_IMAGE" test rules alerts.test.yml >"$TMP/test.log" 2>&1; then
  echo "FAIL: promtool test rules"; cat "$TMP/test.log"; FAILS=$((FAILS + 1))
fi

if [ "$FAILS" -eq 0 ]; then echo "PASS: technitium config and internal DNS freshness alerts"; else echo "FAIL: $FAILS check(s)"; exit 1; fi
