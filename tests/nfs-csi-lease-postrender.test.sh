#!/usr/bin/env bash
# Checks stacks/nfs-csi/modules/nfs-csi/files/nfs-csi-lease-postrender.sh
# against the pinned csi-driver-nfs chart: each of the three controller
# sidecars gains the three lease-timing flags and nothing else changes, and a
# chart without the expected lines fails the post-renderer instead of passing
# through. Needs helm and network access to the chart repository.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
PR="$HERE/stacks/nfs-csi/modules/nfs-csi/files/nfs-csi-lease-postrender.sh"
TF="$HERE/stacks/nfs-csi/modules/nfs-csi/main.tf"
VERSION=$(sed -n 's/^ *version *= *"\([0-9.]*\)".*/\1/p' "$TF" | head -1)
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

helm template csi-driver-nfs csi-driver-nfs \
  --repo https://raw.githubusercontent.com/kubernetes-csi/csi-driver-nfs/master/charts \
  --version "$VERSION" -n nfs-csi --kube-version 1.35.0 > "$TMP/in.yaml" || { echo "FAIL: helm template"; exit 1; }

if bash "$PR" < "$TMP/in.yaml" > "$TMP/out.yaml"; then
  for f in lease-duration=60s renew-deadline=45s retry-period=15s; do
    n=$(grep -c -- "--leader-election-$f" "$TMP/out.yaml")
    [ "$n" -eq 3 ] || fail "expected 3 x --leader-election-$f, found $n"
  done
  removed=$(diff "$TMP/in.yaml" "$TMP/out.yaml" | grep -c '^<')
  added=$(diff "$TMP/in.yaml" "$TMP/out.yaml" | grep -c '^>')
  if [ "$removed" -ne 0 ] || [ "$added" -ne 9 ]; then fail "expected 9 lines added and none removed, got -$removed +$added"; fi
else
  fail "post-renderer failed on the pinned chart"
fi

grep -v -- '--leader-election-namespace=' "$TMP/in.yaml" > "$TMP/none.yaml"
bash "$PR" < "$TMP/none.yaml" > /dev/null 2>&1 && fail "post-renderer passed a chart without the namespace lines"

if [ "$FAILS" -ne 0 ]; then exit 1; fi
echo "PASS: nfs-csi lease post-renderer"
