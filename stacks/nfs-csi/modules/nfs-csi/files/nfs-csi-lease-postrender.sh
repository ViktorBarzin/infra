#!/usr/bin/env bash
# Helm post-renderer for the csi-driver-nfs chart (stacks/nfs-csi/modules/nfs-csi).
#
# Slows the leader-election lease renewals of the controller's three sidecars
# (csi-provisioner, csi-resizer, csi-snapshotter). The chart hard-codes their
# election args and offers no setting for the timings, so they ran with the
# sidecar defaults (lease 15s, renew deadline 10s, retry period 5s) and each
# rewrote its Lease about every 5.5 s: 0.53 etcd writes/s together, 7% of all
# etcd writes, measured with an etcd watch on 2026-12-27. Every etcd write is a
# WAL fsync on k8s-master's system disk, which sits on the R730's HDDs.
#
# New values follow what the control plane ran from 2026-09 until its leader
# election was turned off: lease 60s, renew deadline 45s, retry 15s.
# client-go needs lease > renew deadline > retry * 1.2: 60 > 45 > 18. Each
# sidecar then renews every 15 s. Cost: if the leader pod dies, the other
# replica waits up to 60 s, not 15 s, before it provisions, resizes or
# snapshots NFS volumes; mounts are not affected (node plugin).
#
# It adds the three flags after each `--leader-election-namespace=` line and
# fails unless it finds exactly three, so a chart upgrade that changes the
# args cannot drop the change silently. Helm passes the rendered manifests on
# stdin and applies what this prints.
set -euo pipefail

found=0
while IFS= read -r line || [[ -n $line ]]; do
  printf '%s\n' "$line"
  if [[ $line =~ ^([[:space:]]*)-\ \"--leader-election-namespace= ]]; then
    indent=${BASH_REMATCH[1]}
    found=$((found + 1))
    printf '%s- "--leader-election-lease-duration=60s"\n' "$indent"
    printf '%s- "--leader-election-renew-deadline=45s"\n' "$indent"
    printf '%s- "--leader-election-retry-period=15s"\n' "$indent"
  fi
done

if [[ $found -ne 3 ]]; then
  echo "nfs-csi-lease-postrender: expected three --leader-election-namespace lines in the rendered chart, found $found" >&2
  exit 1
fi
