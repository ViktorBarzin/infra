#!/usr/bin/env bash
# Helm post-renderer for the plugin-barman-cloud chart
# (stacks/cnpg/modules/cnpg/barman_cloud.tf).
#
# Removes the plugin's `--leader-elect` arg, which the chart hard-codes. The
# binary has no flags for the lease timings, so it uses controller-runtime's
# defaults (lease 15s, renew deadline 10s), and an etcd write stall longer
# than that makes it exit with "leader election lost" (4 restarts within 30
# minutes on 2026-12-26). While it is down the CNPG operator stops
# reconciling pg-cluster-v18, failover included. The Deployment has one
# replica and the Recreate strategy, so two plugin pods never run at once and
# the election protects nothing.
#
# It fails instead of passing the manifests through unchanged when the line is
# missing or appears more than once (a chart upgrade that changes the args),
# so the change cannot be lost silently. Helm passes the rendered manifests on
# stdin and applies what this prints.
set -euo pipefail

found=0
while IFS= read -r line || [[ -n $line ]]; do
  if [[ $line =~ ^[[:space:]]*-\ --leader-elect$ ]]; then
    found=$((found + 1))
    continue
  fi
  printf '%s\n' "$line"
done

if [[ $found -ne 1 ]]; then
  echo "barman-cloud-postrender: expected one '- --leader-elect' line in the rendered chart, found $found" >&2
  exit 1
fi
