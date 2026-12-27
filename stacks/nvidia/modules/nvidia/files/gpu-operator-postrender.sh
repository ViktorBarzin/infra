#!/usr/bin/env bash
# Helm post-renderer for the gpu-operator chart (stacks/nvidia/modules/nvidia).
#
# Turns off the operator's leader election and gives its Deployment the
# Recreate strategy. The chart hard-codes `--leader-elect`, and the binary has
# a renew-deadline flag but no retry period, so the operator rewrote its Lease
# (nvidia/53822513.nvidia.com) every 2.4 s: 0.42 of the 7.1 etcd writes/s
# measured with an etcd watch on 2026-12-27, each a WAL fsync on k8s-master's
# system disk on the R730's HDDs. The Deployment has one replica, so the
# election guards only the moment of a rollout, when the chart's
# RollingUpdate starts the new pod before the old one stops. Recreate stops
# the old pod first, so two operators never reconcile the GPU node's
# DaemonSets at once, and the election protects nothing. Same reasoning as
# stacks/cnpg/modules/cnpg/files/barman-cloud-postrender.sh.
#
# It fails instead of passing the manifests through when it does not find
# exactly one `- --leader-elect` line and one `replicas:` line in the
# gpu-operator Deployment, or when that Deployment already sets a strategy,
# so a chart upgrade cannot drop or double the change silently. Helm passes
# the rendered manifests on stdin and applies what this prints.
set -euo pipefail

removed=0
inserted=0
is_deploy=0
target=0
while IFS= read -r line || [[ -n $line ]]; do
  if [[ $line == ---* ]]; then
    is_deploy=0
    target=0
  elif [[ $line == "kind: Deployment" ]]; then
    is_deploy=1
  elif [[ $is_deploy -eq 1 && $line == "  name: gpu-operator" ]]; then
    target=1
  elif [[ $target -eq 1 && $line =~ ^\ \ strategy: ]]; then
    echo "gpu-operator-postrender: the gpu-operator Deployment already sets a strategy" >&2
    exit 1
  fi
  if [[ $target -eq 1 && $line =~ ^[[:space:]]*-\ --leader-elect$ ]]; then
    removed=$((removed + 1))
    continue
  fi
  printf '%s\n' "$line"
  if [[ $target -eq 1 && $line =~ ^\ \ replicas:\ 1$ ]]; then
    printf '  strategy:\n    type: Recreate\n'
    inserted=$((inserted + 1))
  fi
done

if [[ $removed -ne 1 || $inserted -ne 1 ]]; then
  echo "gpu-operator-postrender: expected one '- --leader-elect' and one 'replicas: 1' in the gpu-operator Deployment, found $removed and $inserted" >&2
  exit 1
fi
