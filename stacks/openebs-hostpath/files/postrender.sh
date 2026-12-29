#!/usr/bin/env bash
# Helm post-renderer for the localpv-provisioner chart (stacks/openebs-hostpath).
#
# Usage: postrender.sh <base path>, e.g. /opt/ci-scratch.
#
# Two changes the chart (4.6.0) has no setting for:
#
# 1. Host mount. In node-deployment mode the chart mounts the node's whole /
#    read-write at /host in the provisioner pod. The pod only ever touches
#    <base path>: it runs mkdir and rm -rf on /host/<base path>/pvc-<uid>
#    (local_volume_manager.go and quota_scripts.go, v4.6.0; the quota scripts,
#    off here, use the same two paths). So this mounts only <base path> from
#    the node, at the same /host/<base path>, and the pod can no longer read or
#    write the rest of the node. DirectoryOrCreate lets the kubelet make the
#    folder on a new CI node. It changes the host-root volume's mount path from
#    /host to /host<base path>, its hostPath from / to <base path>, and its
#    type from Directory to DirectoryOrCreate.
#
# 2. --logtostderr=true, added after --node-deployment=true. Without it klog
#    also writes its log to a file under /tmp in the container layer, on the
#    CI node's HDD data disk, and fsyncs it every 5 s: 0.2 flushes/s per node
#    (docs/research/2026-12-29-r730-host-io/nodes.md). The log already goes to
#    stderr (--alsologtostderr defaults to true), so `kubectl logs` is
#    unchanged.
#
# It fails unless it finds each of the four lines exactly once, so a chart
# upgrade that renders them differently cannot bring the whole-node mount
# back, or drop the flag, silently. Helm passes the rendered manifests on
# stdin and applies what this prints.
set -euo pipefail

base=${1:-}
if [[ ! $base =~ ^/[A-Za-z0-9._/-]+$ || $base == / || $base == */ ]]; then
  echo "postrender: usage: $0 <absolute base path without trailing slash>, got '$base'" >&2
  exit 1
fi

mounts=0 paths=0 types=0 args=0
prev1='' prev2='' prev3=''
while IFS= read -r line || [[ -n $line ]]; do
  extra=''
  if [[ $prev1 =~ ^[[:space:]]*-\ name:\ host-root$ && $line =~ ^([[:space:]]*)mountPath:\ /host$ ]]; then
    line="${BASH_REMATCH[1]}mountPath: /host$base"
    mounts=$((mounts + 1))
  elif [[ $prev2 =~ ^[[:space:]]*-\ name:\ host-root$ && $prev1 =~ ^[[:space:]]*hostPath:$ && $line =~ ^([[:space:]]*)path:\ /$ ]]; then
    line="${BASH_REMATCH[1]}path: $base"
    paths=$((paths + 1))
  elif [[ $prev3 =~ ^[[:space:]]*-\ name:\ host-root$ && $prev2 =~ ^[[:space:]]*hostPath:$ && $line =~ ^([[:space:]]*)type:\ Directory$ ]]; then
    line="${BASH_REMATCH[1]}type: DirectoryOrCreate"
    types=$((types + 1))
  elif [[ $line =~ ^([[:space:]]*)-\ \"--node-deployment=true\"$ ]]; then
    extra="${BASH_REMATCH[1]}- \"--logtostderr=true\""
    args=$((args + 1))
  fi
  printf '%s\n' "$line"
  if [[ -n $extra ]]; then printf '%s\n' "$extra"; fi
  prev3=$prev2 prev2=$prev1 prev1=$line
done

if [[ $mounts -ne 1 || $paths -ne 1 || $types -ne 1 || $args -ne 1 ]]; then
  echo "postrender: expected one host-root mountPath /host, hostPath path /, type Directory and --node-deployment=true arg in the rendered chart, found $mounts, $paths, $types and $args" >&2
  exit 1
fi
