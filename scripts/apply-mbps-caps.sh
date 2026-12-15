#!/usr/bin/env bash
# Apply per-VM I/O caps via `qm set` on the PVE host.
#
# - Reads each target VM's current boot-disk options.
# - Appends/normalises `mbps_rd=<N>,mbps_wr=<N>`.
# - Re-applies via `qm set` (live, no reboot needed).
# - Idempotent: re-running with no drift is a no-op at the storage
#   level (proxmox config rewrite is cheap).
# - Continues on per-VM failures so one missing/stopped VM doesn't
#   skip the rest — designed to be safe under the systemd timer.
#
# Backed by `apply-mbps-caps.{service,timer}` (hourly + 5min-after-boot).
# Why these values: see beads code-9v2j + memory id=2726 (alloy IO storm)
# + memory id=1575 (VMs intentionally out of TF).

set -uo pipefail  # NOT -e — keep going if a single VM step fails.

# vmid:disk_slot:mbps_rd:mbps_wr  (Linux VMs only — skipping 100 opnsense BSD, 300 Windows)
#
# WORKER ROOT DISKS LOWERED 2026-11-05 from 150/120 to 60/60. Measured over 7
# days (guest-side, worst worker per 5-min sample): reads p99 11 MB/s, max 115;
# writes p99 20 MB/s, max 74. So 60 leaves ordinary work untouched and clips
# the outliers. The read cap is the one that matters: on 2026-10-13, -19, -21
# and -30 a reader outside Kubernetes (cause still unknown, see memory #17090)
# read node2/node3's whole root disk at 90-157 MB/s, i.e. AT the old 150 MiB/s
# cap, for 40-60 min, and etcd fsync p99 reached 168 ms - 2.8 s. At 60 the
# same read takes ~2.5x longer but leaves sdc headroom.
# What this does NOT fix: the 3-minute image-pull / container-start bursts that
# set sdc's hourly read p99 on 2026-11-05 ran at only 5-17 MB/s host-side. They
# are IOPS-bound, not bandwidth-bound, and no byte cap here touches them.
#
# EXTRA_OPTS[vmid] adds per-VM options beyond the byte caps. It exists for
# IOPS caps, which the byte caps cannot express: sdc is oversubscribed on
# random IOPS, not on bandwidth. Measured 2026-09-08 — sdc serves ~560 r+w
# IOPS against the ~150-200 random IOPS a 7200rpm RAID1 pair can sustain,
# while bandwidth sits near 9-20 MB/s, so a 60 MB/s byte cap never binds
# (devvm uses 1.24% of its cap) and does nothing for the queue that etcd's
# fsync waits in.
TARGETS=(
  "102:scsi0:60:60"      # devvm
  "103:sata0:40:40"      # home-assistant
  "200:scsi0:100:60"     # k8s-master (alloy storm origin — firmest clip)
  "201:scsi1:60:60"      # k8s-node1 (GPU + many CSI disks; boots from scsi1)
  "202:scsi0:60:60"      # k8s-node2
  "203:scsi0:60:60"      # k8s-node3
  "204:scsi0:60:60"      # k8s-node4
  "205:scsi0:60:60"      # k8s-node5 (built after this list; uncapped until 2026-08-16)
  "220:scsi0:40:40"      # docker-registry
)

# Per-VM extra disk options, applied alongside the byte caps above.
#
# 102 devvm: read-IOPS cap. devvm averages 59.8 reads/s on sdc over 7 days and
# peaks at 1,123/s, the largest single read contributor in the windows where
# etcd's WAL fsync stalls (see docs/research/2026-09-06-etcd-fsync-root-cause.md).
# Reads are the ones that hurt: the PERC H730's battery-backed cache absorbs
# writes in 1.929 ms lifetime average, but it does not cache reads, which cost
# 4.483 ms each and queue in front of etcd's next write.
#
# RAISED 2026-09-12 from 120/400/10s to 400/800/30s, after the cap was measured
# as the dominant cost on the guest's interactive path.
#
# What 120 did to devvm. Read latency inside the guest was 190 ms while the host
# served the same LV in 21.65 ms; the ~168 ms difference is this token bucket,
# not the disk. The guest sat at or above the 120 ceiling in 10.8% of 5-minute
# windows over 7 days. Per-user cgroup pressure during a stall read
# io.pressure 73.93 with cpu.pressure 0.00 for the affected user, i.e. sessions
# were waiting on the bucket rather than on CPU or on the spindle.
#
# The 10s burst window was also too short for the case that hurts most. A tmux
# session whose pages have been reclaimed faults its working set back in over
# tens of seconds, not ten, so re-attaching to a session fell back to the
# sustained rate partway through and stalled.
#
# 400 sustained was already judged safe as a 10s burst by the 2026-09-08
# reasoning above; this makes it the sustained rate and moves the burst to
# 800/30s. Accepted risk, stated plainly: this can take sdc towards ~500
# reads/s against the 150-200 random IOPS the comment above attributes to a
# 7200rpm RAID1 pair. Host sdc measured 19.9% utilisation and 5.31 ms read
# await when this landed, so there is headroom, but not without limit. Watch
# etcd fsync latency and slow-op counts; revert this hunk if they regress.
#
# RAISED AGAIN 2026-09-12, 400 -> 1200, and this time with the host measured
# rather than assumed. Evidence taken the same evening:
#
#   guest read await                   90 ms
#   host await for devvm's own LV      13.02 ms
#   host sdc utilisation               2.72%
#
# So roughly 77 ms of the 90 was queueing inside this throttle and the spindle
# underneath was idle 97% of the time. The cap, not the disk, was the limit.
#
# The cap is still load-bearing and is NOT being removed. It was added to stop
# devvm's reads starving etcd's WAL fsync, and it half-worked: etcd slow
# applies fell from 3,157/hr in June to 1,493/hr. But etcd still sits at 1,493
# with fsync p99 peaking above a second against a sub-10ms target, so devvm was
# paying its whole ceiling for half a fix.
#
# 3x rather than 4x deliberately. The host has headroom for far more, but this
# cap is demonstrably doing work for a control-plane component, and finding the
# edge in one reversible step beats overshooting onto etcd. Projected host
# utilisation goes 2.72% -> roughly 8%, still an idle device.
#
# Only iops_rd moves. mbps_rd almost never binds: at 4K random, 400 IOPS is
# 1.6 MB/s against a 60 MB/s ceiling, and even at 128K sequential it is 51
# MB/s. The IOPS cap is the binding constraint for essentially everything here.
#
# THE REVERT CRITERIA THAT USED TO SIT HERE WERE WRONG, and the 400 -> 1200 ->
# 400 round trip on 2026-09-12 changed nothing. Written down so nobody strings
# the same tripwire again.
#
# The line was "etcd_server_slow_apply_total above ~2,500/hr". Measured over 7
# days at 5-minute resolution, that metric's own distribution is p50 180/hr,
# p90 5,490, p95 11,280, p99 43,155, max 101,370. So 2,500 is crossed 17.2% of
# the time by etcd on its own, and the 19,840/hr reading that triggered the
# revert sits between p95 and p99, inside the ordinary range.
#
# The correlation it was meant to detect is not there. That same evening etcd
# reached 12,060/hr at 18:02 with devvm pulling 88 reads/s under the old 400
# cap, sat at 1,275/hr at 20:17 when devvm was at its busiest 369 reads/s under
# the new 1,200, and went to 30,195/hr after the revert with devvm at 154.
#
# AND THE CAP BARELY BINDS AT EITHER VALUE. devvm's read IOPS over the same 7
# days are p50 1, p90 120, p95 137, p99 357, max 604. 400 clips 0.8% of
# 5-minute samples and 1,200 clips none. The guest's own LV reads 100.22%
# utilisation at 227 reads/s, so the spindle stops it long before the token
# bucket does.
#
# What is actually wrong is not on this line. apiserver traffic was 29 req/s
# against 26 three hours earlier and etcd was committing its usual 8.2
# proposals/s while each fsync took 1.5 s. The workload did not change, the
# disk under it did.
#
# BEFORE CHANGING THIS NUMBER, check devvm's read IOPS against the cap. Do not
# use etcd's slow-apply rate, which is too noisy on this spindle to attribute
# anything to.
#
# THE REAL FIX IS NOT HERE. A device at 2.72% utilisation with 10.63 ms await
# is not saturated, it is serialised, which is what fsync-heavy small writes
# look like on a spindle. etcd on rotational storage is the cause, and the
# measurement above is why capping devvm never addressed it. Bead code-oflt
# proposed moving etcd's 64 GB disk to the SSD; that was NOT adopted. The
# 2026-09-12 plan (docs/plans/2026-09-12-io-bottleneck-ssd-vs-spindles.md)
# keeps etcd on mirrored spinning disk, and on 2026-11-04 a two-reviewer pass
# also held moving it to the SAS pair (sdd) until a 7-day re-baseline.
#
# This is an interim unblock. The intended fix is an SSD read cache in front of
# the guest's root LV, which removes the reason for a read cap on this VM at
# all. Measured on a loop-device rig: 73.6% hit rate after 60 s of warming, and
# 394 MB written to cache a 400 MB working set at a 32 KiB block size.
#
# k8s-master (200) is deliberately left without an IOPS cap: it holds etcd, it
# reads 0.28/s, and it is the workload being protected.
declare -A EXTRA_OPTS=(
  [102]="iops_rd=400,iops_rd_max=800,iops_rd_max_length=30"
)

# Sort a disk spec's comma-separated options so two specs with the same
# option set but different key order compare equal.
normalized() {
  tr ',' '\n' <<<"$1" | LC_ALL=C sort | paste -sd, -
}

apply_one() {
  local spec="$1"
  local vmid slot rd wr
  IFS=: read -r vmid slot rd wr <<<"$spec"

  # Skip non-existent VMs cleanly (e.g. node decommissioned, never rebuilt).
  if ! qm status "$vmid" >/dev/null 2>&1; then
    echo "vmid $vmid: not present on this host — skipping"
    return 0
  fi

  local current cleaned newvalue
  current=$(qm config "$vmid" | awk -v s="$slot:" '$1==s {sub(/^[^ ]+ /, ""); print; exit}')
  if [[ -z "$current" ]]; then
    echo "vmid $vmid: no $slot line in config — skipping"
    return 0
  fi

  cleaned=$(echo "$current" | sed -E '
    s/,mbps_rd=[0-9]+//g; s/,mbps_wr=[0-9]+//g;
    s/,iops_rd=[0-9]+//g; s/,iops_wr=[0-9]+//g;
    s/,iops_rd_max=[0-9]+//g; s/,iops_wr_max=[0-9]+//g;
    s/,iops_rd_max_length=[0-9]+//g; s/,iops_wr_max_length=[0-9]+//g')
  newvalue="${cleaned},mbps_rd=${rd},mbps_wr=${wr}"
  # Strip-then-reapply keeps the script idempotent when a cap value changes,
  # and lets removing a vmid from EXTRA_OPTS actually drop its IOPS cap.
  if [[ -n "${EXTRA_OPTS[$vmid]:-}" ]]; then
    newvalue="${newvalue},${EXTRA_OPTS[$vmid]}"
  fi

  # Skip the qm-set call entirely when state already matches — keeps
  # journal noise low under the hourly timer. Compare option SETS, not raw
  # strings: `qm config` prints keys in its own canonical order, so a raw
  # compare never matched and every hourly run re-issued `qm set`, which
  # live-rewrites the running VM's QEMU throttle state via QMP (implicated
  # in the 2026-06-11 devvm I/O stall — see
  # docs/post-mortems/2026-06-11-devvm-qemu-io-stall.md).
  if [[ "$(normalized "$current")" == "$(normalized "$newvalue")" ]]; then
    echo "vmid $vmid: $slot already at mbps_rd=${rd},mbps_wr=${wr}${EXTRA_OPTS[$vmid]:+,${EXTRA_OPTS[$vmid]}} — no-op"
    return 0
  fi

  echo "vmid $vmid: updating $slot"
  echo "  before: $current"
  echo "  after:  $newvalue"
  if qm set "$vmid" "--$slot" "$newvalue"; then
    echo "  ok"
  else
    echo "  FAILED: qm set returned non-zero"
    return 1
  fi
}

rc=0
for spec in "${TARGETS[@]}"; do
  apply_one "$spec" || rc=1
done

exit "$rc"
