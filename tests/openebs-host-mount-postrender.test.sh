#!/usr/bin/env bash
# Checks stacks/openebs-hostpath/files/host-mount-postrender.sh against the
# pinned localpv-provisioner chart in node-deployment mode: the DaemonSet's
# host-root volume becomes the base path only (mount, hostPath, type, three
# lines and nothing else), and a chart that does not render the whole-node
# mount, or a bad base path, fails the post-renderer instead of passing
# through. Needs helm and network access to the chart repository.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PR="$HERE/stacks/openebs-hostpath/files/host-mount-postrender.sh"
TF="$HERE/stacks/openebs-hostpath/main.tf"
VERSION=$(sed -n 's/^ *version *= *"\([0-9.]*\)".*/\1/p' "$TF" | tail -1)
BASE=$(sed -n 's/^ *base_path *= *"\([^"]*\)".*/\1/p' "$TF" | head -1)
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

[ -n "$VERSION" ] && [ -n "$BASE" ] || { echo "FAIL: version or base_path not found in $TF"; exit 1; }

render() {
  helm template openebs-hostpath localpv-provisioner \
    --repo https://openebs.github.io/dynamic-localpv-provisioner --version "$VERSION" \
    -n openebs-hostpath --kube-version 1.35.0 \
    --set analytics.enabled=false "$@"
}
render --set localpv.nodeDeployment.enabled=true > "$TMP/in.yaml" || { echo "FAIL: helm template"; exit 1; }

grep -q '^ *mountPath: /host$' "$TMP/in.yaml" || fail "chart $VERSION no longer mounts host-root at /host"
grep -q '^ *path: /$' "$TMP/in.yaml" || fail "chart $VERSION no longer mounts the node's /"
if bash "$PR" "$BASE" < "$TMP/in.yaml" > "$TMP/out.yaml"; then
  grep -q "^ *mountPath: /host$BASE\$" "$TMP/out.yaml" || fail "mount path is not /host$BASE"
  grep -q "^ *path: $BASE\$" "$TMP/out.yaml" || fail "hostPath is not $BASE"
  grep -q '^ *type: DirectoryOrCreate$' "$TMP/out.yaml" || fail "hostPath type is not DirectoryOrCreate"
  grep -q '^ *path: /$' "$TMP/out.yaml" && fail "the node's / is still mounted"
  removed=$(diff "$TMP/in.yaml" "$TMP/out.yaml" | grep -c '^<')
  added=$(diff "$TMP/in.yaml" "$TMP/out.yaml" | grep -c '^>')
  if [ "$removed" -ne 3 ] || [ "$added" -ne 3 ]; then fail "expected three lines changed, got -$removed +$added"; fi
else
  fail "post-renderer failed on the pinned chart"
fi

# Deployment mode renders no host-root volume: the post-renderer must refuse.
render > "$TMP/deploy.yaml" || { echo "FAIL: helm template (deployment mode)"; exit 1; }
bash "$PR" "$BASE" < "$TMP/deploy.yaml" > /dev/null 2>&1 && fail "post-renderer passed a chart without the host-root mount"
for bad in "" / "relative" "$BASE/"; do
  bash "$PR" "$bad" < "$TMP/in.yaml" > /dev/null 2>&1 && fail "post-renderer accepted base path '$bad'"
done

if [ "$FAILS" -ne 0 ]; then exit 1; fi
echo "PASS: openebs-hostpath host-mount post-renderer"
