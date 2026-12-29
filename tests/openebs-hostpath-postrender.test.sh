#!/usr/bin/env bash
# Checks stacks/openebs-hostpath/files/postrender.sh against the pinned
# localpv-provisioner chart in node-deployment mode: the DaemonSet's
# host-root volume becomes the base path only (mount, hostPath, type, three
# lines), the provisioner gets --logtostderr=true (one added line), and
# nothing else changes. A chart that does not render the whole-node mount or
# the --node-deployment arg, or a bad base path, fails the post-renderer
# instead of passing through. Needs helm and network access to the chart
# repository.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PR="$HERE/stacks/openebs-hostpath/files/postrender.sh"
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
grep -q '^ *- "--node-deployment=true"$' "$TMP/in.yaml" || fail "chart $VERSION no longer passes --node-deployment=true"
grep -q 'logtostderr' "$TMP/in.yaml" && fail "chart $VERSION sets logtostderr itself: drop it from the post-renderer"
if bash "$PR" "$BASE" < "$TMP/in.yaml" > "$TMP/out.yaml"; then
  grep -q "^ *mountPath: /host$BASE\$" "$TMP/out.yaml" || fail "mount path is not /host$BASE"
  grep -q "^ *path: $BASE\$" "$TMP/out.yaml" || fail "hostPath is not $BASE"
  grep -q '^ *type: DirectoryOrCreate$' "$TMP/out.yaml" || fail "hostPath type is not DirectoryOrCreate"
  grep -q '^ *path: /$' "$TMP/out.yaml" && fail "the node's / is still mounted"
  grep -A1 '^ *- "--node-deployment=true"$' "$TMP/out.yaml" | grep -q '^ *- "--logtostderr=true"$' \
    || fail "--logtostderr=true does not follow --node-deployment=true"
  removed=$(diff "$TMP/in.yaml" "$TMP/out.yaml" | grep -c '^<')
  added=$(diff "$TMP/in.yaml" "$TMP/out.yaml" | grep -c '^>')
  if [ "$removed" -ne 3 ] || [ "$added" -ne 4 ]; then fail "expected -3 +4 lines changed, got -$removed +$added"; fi
else
  fail "post-renderer failed on the pinned chart"
fi

# Deployment mode renders no host-root volume: the post-renderer must refuse.
render > "$TMP/deploy.yaml" || { echo "FAIL: helm template (deployment mode)"; exit 1; }
bash "$PR" "$BASE" < "$TMP/deploy.yaml" > /dev/null 2>&1 && fail "post-renderer passed a chart without the host-root mount"
# A chart without the --node-deployment arg: the post-renderer must refuse.
grep -v -- '--node-deployment=true' "$TMP/in.yaml" > "$TMP/noarg.yaml"
bash "$PR" "$BASE" < "$TMP/noarg.yaml" > /dev/null 2>&1 && fail "post-renderer passed a chart without --node-deployment=true"
for bad in "" / "relative" "$BASE/"; do
  bash "$PR" "$bad" < "$TMP/in.yaml" > /dev/null 2>&1 && fail "post-renderer accepted base path '$bad'"
done

if [ "$FAILS" -ne 0 ]; then exit 1; fi
echo "PASS: openebs-hostpath post-renderer"
