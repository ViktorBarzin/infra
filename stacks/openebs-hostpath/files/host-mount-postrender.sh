#!/usr/bin/env bash
# Helm post-renderer for the localpv-provisioner chart (stacks/openebs-hostpath).
#
# Usage: host-mount-postrender.sh <base path>, e.g. /opt/ci-scratch.
#
# In node-deployment mode the chart mounts the node's whole / read-write at
# /host in the provisioner pod, and offers no setting to change it. The pod
# only ever touches <base path>: it runs mkdir and rm -rf on
# /host/<base path>/pvc-<uid> (local_volume_manager.go and quota_scripts.go,
# v4.6.0; the quota scripts, off here, use the same two paths). So this mounts
# only <base path> from the node, at the same /host/<base path>, and the pod
# can no longer read or write the rest of the node. DirectoryOrCreate lets the
# kubelet make the folder on a new CI node.
#
# It changes the host-root volume's mount path from /host to /host<base path>,
# its hostPath from / to <base path>, and its type from Directory to
# DirectoryOrCreate. It fails unless it finds each of the three lines exactly
# once, so a chart upgrade that renders the mount differently cannot bring the
# whole-node mount back silently. Helm passes the rendered manifests on stdin
# and applies what this prints.
set -euo pipefail

base=${1:-}
if [[ ! $base =~ ^/[A-Za-z0-9._/-]+$ || $base == / || $base == */ ]]; then
  echo "host-mount-postrender: usage: $0 <absolute base path without trailing slash>, got '$base'" >&2
  exit 1
fi

mounts=0 paths=0 types=0
prev1='' prev2='' prev3=''
while IFS= read -r line || [[ -n $line ]]; do
  if [[ $prev1 =~ ^[[:space:]]*-\ name:\ host-root$ && $line =~ ^([[:space:]]*)mountPath:\ /host$ ]]; then
    line="${BASH_REMATCH[1]}mountPath: /host$base"
    mounts=$((mounts + 1))
  elif [[ $prev2 =~ ^[[:space:]]*-\ name:\ host-root$ && $prev1 =~ ^[[:space:]]*hostPath:$ && $line =~ ^([[:space:]]*)path:\ /$ ]]; then
    line="${BASH_REMATCH[1]}path: $base"
    paths=$((paths + 1))
  elif [[ $prev3 =~ ^[[:space:]]*-\ name:\ host-root$ && $prev2 =~ ^[[:space:]]*hostPath:$ && $line =~ ^([[:space:]]*)type:\ Directory$ ]]; then
    line="${BASH_REMATCH[1]}type: DirectoryOrCreate"
    types=$((types + 1))
  fi
  printf '%s\n' "$line"
  prev3=$prev2 prev2=$prev1 prev1=$line
done

if [[ $mounts -ne 1 || $paths -ne 1 || $types -ne 1 ]]; then
  echo "host-mount-postrender: expected one host-root mountPath /host, hostPath path / and type Directory in the rendered chart, found $mounts, $paths and $types" >&2
  exit 1
fi
