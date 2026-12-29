# What reads from the k8s node system disks, and what would cut it

Goal: cut read operations per second on the Sofia R730 by finding what reads from the six node system disks and which node-wide change cuts it. Read-only investigation, 2026-12-27 14:15-14:45 UTC. Scripts and raw output: `/tmp/node-iops/reads-work/`.

## Answer

Over 7 days the six node root disks averaged **181 host reads/s** (master 0.1, node1 6.2, node2 30.3, node3 105.5, node4 16.5, node5 22.5). **76% (138 r/s) fell in 5-minute windows reading more than 30 MB/s**, which is the 60 MiB/s QEMU read cap on the worker disks. Every cap-bound burst I could attribute was **one container pinned at its own memory limit, re-reading its binary and files from the root disk** (memcg thrash). Node-level memory was never short. Five such bursts cost about **62.6 M reads in 7 days = 103 r/s on average, 57% of all node root reads**. Outside bursts the floor is about 48 r/s across all six nodes, spread over pods, pod churn, containerd and agent sessions.

## The node3 burst at "05:00-07:00" (exact: 04:21-06:21 UTC)

- Host LV vm-203-disk-0 read 2,143 r/s average for 2 h, flat at 62.9 MB/s (= 60 MiB/s, the `mbps_rd=60` cap in `scripts/apply-mbps-caps.sh`). Guest sda showed the same bytes. ~600 GB read from a 256 GB disk, so the same data was read again and again.
- `disk-read-sampler` (playbook-managed, logs to Loki `{job="node-journal"} |= "top reader"`) named the reader every minute: `comm=blackbox_export`, pod `monitoring/blackbox-exporter`, ~3.78 GB per minute.
- blackbox-exporter had a 48 Mi limit; working set 32-44 MB; its CPU rose from 0.0 to 0.2-0.3 cores during the burst; node MemAvailable stayed at 21 GB and Cached at 19 GB.
- It was OOM-killed at 06:20 UTC (memcg failcnt 2.86 M). Commit `37dc88c70` (06:30 UTC) raised it to 48Mi request / 128Mi limit. Reads dropped to 0-3 r/s at 06:22 and stayed there.
- Ruled out: image pulls (containerd logs show only cached pulls, "bytes read=0"), package activity (dpkg/apt logs empty for the window), agent sessions (no Claude tool call touched a node 04:00-06:30), pods starting or ending at the edges (none matched), node memory pressure (MemAvailable flat).

So the "cause unknown" whole-disk reads of memory #17090 have at least one confirmed mechanism: memcg thrash of a small-limit container, at the QEMU read cap, with almost no CPU.

## All cap-bound bursts in 7 days (sampler minutes > 40 MB/s, 820 minutes)

| workload | node | when (UTC) | minutes | host r/s | limit, working set | status |
|---|---|---|---|---|---|---|
| trading-bot-workers, `ffmpeg`/`yt-dlp` (meet-kevin-watcher container, inferred) | node3 | 12-23 17:00-12-24 01:00, 12-22 22:00-24:00 | 493 | 912, 877 | 256Mi, 235-251 MB (92-98%), CPU 0.1 | **open** |
| monitoring/blackbox-exporter | node3 | 12-27 04:21-06:21 | 119 | 2,143 | 48Mi, OOM at 06:20 | fixed 37dc88c70 |
| garage/garage-backup-chain, `rclone` | node5, node4 | 12-26 09:38, 12-24 00:00, 12-23 00:00 | 91 | 1,972 | 512Mi, 530-534 MB (99%) | fixed f29ce4d89 (2Gi) |
| nvidia/gpumem-reconcile, `kubectl` | node2 | 12-25 10:00, 15:00 | 54 | 993 | 64Mi, 3-day peak 98% of limit | **open** |
| other (flaresolverr chromium, claude-agent tofu, bash pods, boot) | various | | 63 | | | |

757 of 820 burst minutes (92%) are the four memcg-thrash workloads. Fingerprint every time: working set at 92-99% of the limit, CPU 0.1-0.3 cores, reads at the byte cap.

## The non-burst floor (~48 r/s across six nodes)

Hourly host reads in hours averaging under 10 MB/s, 7 days: master 0.1, node1 5.8, node2 17.4, node3 7.6, node4 7.9, node5 9.4.

Since-boot split by cgroup, from cgroup v2 `io.stat` rios (bio counts, so use shares):

| node (uptime) | kubepods | of which dead pods | containerd.service | kubelet | user.slice (ssh, agents) |
|---|---|---|---|---|---|
| node1 (18.7 h) | 68% | 46% of pod reads | 27% | 2% | 5% |
| node2 (27 h) | 61% | 66% | 18% | 1% | **27%** |
| node4 (16 h) | 60% | 70% | 35% | 2% | 3% |
| master (31 h) | 26% | | 39% | 6% | 26% (0.26 r/s total) |

node3 and node5 were rebooted by another session's boot tests (node5 at 14:12, node3 at 13:43), so their since-boot numbers are boot warm-up and are left out.

5-minute bpftrace snapshot (block_rq_issue on the root disk, 14:19:50-14:24:50, all six at once):

| node | reads/s | main readers |
|---|---|---|
| master | 9.3 | another session's kernel/initramfs update (grub-probe, iucode_tool, zstd) 4.5; containerd 3.0; kubelet 0.9 |
| node1 | 2.2 | stremio ffmpeg/ffprobe 1.1; ansible python from another session 0.6 |
| node2 | 4.0 | calico-ipam (CNI, in containerd.service) 0.8; loki 0.75; gotenberg 0.5; metallb speaker 0.4 |
| node3 | 2.2 | osm-routing/otp 1.9 |
| node4 | 29.4 | containerd daemon 25.9: 4 KiB sync reads re-faulting `/usr/bin/containerd`, `meta.db`, snapshotter `metadata.db` (26 major faults/s; containerd.service has no memory limit); `containerd config dump` run by another session 2.5 |
| node5 | 51.8 | post-reboot warm-up: renovate-lookup 26.3 (node_modules), clickhouse 6.3, trivy 3.5, authentik sweep 5.3 |

Kernel counters over the same window agreed (disk reads/s: master 7.7, node1 2.3, node2 4.0, node3 2.0, node4 24.9, node5 73.0).

## Memory pressure

- Node level is not short. 7-day hourly MemAvailable minimum, p5/p50: node1 18.0/22.6 GB, node2 13.0/16.9, node3 18.2/19.5, node4 17.1/19.9, node5 18.8/20.1.
- Hourly non-burst reads correlate weakly with pod starts (r = 0.10-0.31) and with low MemAvailable (r = -0.38 to 0.25).
- node2 had 80 file refaults/s node-wide, mostly vault-2 (47/s), anubis-shared (24/s), pg-cluster-v18-1 (7.5/s) and grafana (6.8/s). vault and Postgres refault on their PVCs, not the root disk.
- Blind spot: for the k8s nodes Prometheus keeps no `node_vmstat_pgmajfault`, PSI or workingset metrics (only 33 node_* series per node). cAdvisor exports `container_pressure_memory_stalled_seconds_total`, `container_memory_failcnt` and `container_fs_reads_total`, but `prometheus_chart_values.tpl:909` drops `container_pressure_.*` and `container_fs_.*`. That is why a 2-hour thrash ended only when the OOM killer fired.

## Candidate fixes, ranked by read ops/s saved (7-day average, all six nodes)

1. **Alert on memcg thrash, and fix the two open thrashers.** About 90 of the 103 r/s; the rest is the time an alert takes to fire.
   - Stop dropping `container_pressure_memory_stalled_seconds_total` (and `container_fs_reads_total`) in `stacks/monitoring/modules/monitoring/prometheus_chart_values.tpl:909`. Add an alert: `rate(container_pressure_memory_stalled_seconds_total[5m]) > 0.2` for 10m. The bursts lasted 45 min to 8 h; a 10-15 minute detection would have cut about 85-90% of their ops. Risk: low; about 1,450 more series per metric.
   - trading-bot meet-kevin-watcher: limit 256Mi to 1Gi, request unchanged (`stacks/trading-bot/main.tf`, resources block before `name = "meet-kevin-watcher"`, about line 616-621). Its two bursts cost 32.6 M reads = 54 r/s averaged over the week. Risk: low.
   - gpumem-reconcile: 64Mi to 128Mi (`stacks/nvidia/modules/nvidia/gpu_memory_budget.tf:187-189`). 3.9 M reads = 6 r/s; still peaks at 98% of its limit. Risk: none.
   - Landed already: blackbox-exporter (15.4 M reads in one day = 178 r/s that day) and garage-backup (7.7 M + 3 M).
2. **Lower the worker root read cap (mitigation, not a root-cause fix).** In `scripts/apply-mbps-caps.sh`, add `iops_rd=300,iops_rd_max=600` for VMs 201-205, or lower `mbps_rd`. Thrash bursts ran at 877-2,143 host r/s; a 300 r/s cap cuts 66-86% of that, about 70-90 r/s while thrash still happens. Risk: medium. It slows boot (node5 reached ~146 guest r/s after reboot) and any legitimate sequential read, and it hides the thrash. Every byte cap there already binds only during these bursts.
3. **Shield containerd's page cache.** Add a `MemoryLow=` drop-in for containerd.service in `playbooks/k8s-node-tuning.yml`, next to `20-prefetch-metadata.conf` (about line 866). containerd.service is 18-35% of since-boot reads on node1/2/4 (1.7-5.5 bio-reads/s per node), mostly 4 KiB re-faults of its binary and bbolt files. Estimate 5-10 r/s if it halves them. Unverified: test on node4 first, comparing containerd io.stat rios per hour before and after. Risk: low (best-effort protection of about 1 GiB).
4. **Fewer short-lived pods.** Dead pods are 46-70% of pod reads since boot. Estimate 10-20 r/s; merging the every-1-5-minute CronJobs into long-running workers might save half. This is a per-stack change, not a node setting.
5. **Agent and admin scans on nodes.** user.slice is 27% of node2's since-boot reads (8 bio-r/s), 3-5% elsewhere. Estimate 5-8 r/s; it comes in bursts. Fix: a node-side scan guard like the devvm's, shipped by the playbook, or an agent rule.
6. **read_ahead_kb.** It is 8192 on the kernel-7.0 nodes (master, node2, node3) and 128 on the 6.8 nodes; io_opt is 0 and there is no udev rule, so the 7.0 kernel default sets it. Non-burst average host read size is 25-30 KB on the 7.0 nodes and 18-21 KB on the 6.8 nodes. Effect on ops is unknown, so test it before changing it (udev rule in the playbook).

Negligible, so not worth a change: kubelet stat walks (kubelet.service 0.02-0.33 r/s per node, 1-2% of reads), Alloy and node-exporter file reads (at most 0.7 r/s on any node), and container log reads (none found). Fewer pods per node or larger requests to relieve node-level memory: no evidence it would cut root reads.

## Method and caveats

- Trace: `reads-025.bt` (bpftrace 0.25) and `reads-020.bt` (0.20: `cgroup_path()` as a map key fails there, so it keys on kernfs leaf and parent names). Run on all six with `run-trace.sh 300`; summarise with `analyze.py`. Each node was checked afterwards: no bpftrace left running, no temp files left.
- The `filemap_add_folio` page-cache probe also counts folios that writes create, for example container log appends and the stremio cache. Read the "page-cache misses" section of `analysis.txt` as reads plus new writes; the block-layer counts are reads only.
- `debugfs ncheck` was not used. It scans every inode table, gigabytes on a 256 GB disk, so it would itself add reads. Paths came from dentry names in-kernel instead.
- Other sessions were active on the nodes during the trace: node5 was rebooted at 14:12 (boot tests); master ran an initramfs/grub update; node4 had `containerd config dump`, `debugfs` and `dumpe2fs` from a write-side investigation. The trace is a snapshot, so the 7-day Prometheus split and the sampler history carry the ranking.
- io.stat rios count bios, not requests. Use them as shares, not absolute ops.
- The sampler ranks processes by bytes from all disks. For rclone (whose backup target is NFS), the attribution rests on its working set sitting at 99% of the limit while sda read at the cap.
