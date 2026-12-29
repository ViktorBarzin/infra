#!/usr/bin/env bash
# Checks stacks/nvidia/modules/nvidia/files/gpu-operator-postrender.sh against
# the pinned gpu-operator chart with the stack's values: the gpu-operator
# Deployment loses `--leader-elect`, gains the Recreate strategy, and nothing
# else changes; a chart without the flag fails the post-renderer. Needs helm
# and network access to the chart repository.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
DIR="$HERE/stacks/nvidia/modules/nvidia"
PR="$DIR/files/gpu-operator-postrender.sh"
VERSION=$(sed -n 's/^ *version *= *"\(v[0-9.]*\)".*/\1/p' "$DIR/main.tf" | head -1)
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

helm template gpu-operator gpu-operator --repo https://helm.ngc.nvidia.com/nvidia \
  --version "$VERSION" -n nvidia --kube-version 1.35.0 -f "$DIR/values.yaml" > "$TMP/in.yaml" || { echo "FAIL: helm template"; exit 1; }

grep -q -- '- --leader-elect$' "$TMP/in.yaml" || fail "chart $VERSION no longer renders --leader-elect"
if bash "$PR" < "$TMP/in.yaml" > "$TMP/out.yaml"; then
  grep -q -- '--leader-elect' "$TMP/out.yaml" && fail "--leader-elect still present"
  removed=$(diff "$TMP/in.yaml" "$TMP/out.yaml" | grep -c '^<')
  added=$(diff "$TMP/in.yaml" "$TMP/out.yaml" | grep -c '^>')
  if [ "$removed" -ne 1 ] || [ "$added" -ne 2 ]; then fail "expected -1 +2 lines, got -$removed +$added"; fi
  python3 - "$TMP/out.yaml" <<'PY' || fail "rendered gpu-operator Deployment is not Recreate"
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
dep = [d for d in docs if d.get("kind") == "Deployment" and d["metadata"]["name"] == "gpu-operator"]
sys.exit(0 if len(dep) == 1 and dep[0]["spec"].get("strategy") == {"type": "Recreate"} else 1)
PY
else
  fail "post-renderer failed on the pinned chart"
fi

grep -v -- '- --leader-elect$' "$TMP/in.yaml" > "$TMP/none.yaml"
bash "$PR" < "$TMP/none.yaml" > /dev/null 2>&1 && fail "post-renderer passed a chart without --leader-elect"

if [ "$FAILS" -ne 0 ]; then exit 1; fi
echo "PASS: gpu-operator post-renderer"
