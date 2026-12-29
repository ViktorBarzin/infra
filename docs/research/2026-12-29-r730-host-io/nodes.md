# Kubernetes node VM disks: what generates the operations now (2026-12-29)

Scope: the node VM disks on the R730 HDDs (VG `pve`: vm-200-disk-1 master, vm-201-disk-0 node1, vm-202..205-disk-0 the Flatcar data disks) and their SSD OS disks (VG `ssd`). PVC volumes (vm-9999-pvc-*) are out of scope. Read-only throughout.

## Answer

- **Now:** the six node disks average **97 host ops/s on the HDDs**: 9.8 reads and 87.6 writes, over 2026-12-29 00:00-09:00 UTC. That is **21% of sdc+sdd** (465 ops/s) in the same hours.
- **Before:** in the same hours of the baseline week (12-20 to 12-26), the median hour had about 140 writes/s. Median node writes are down 36%. The post-change sample is 8 hours, so treat this as a first reading, not a settled number.
- **The 260 ops/s 24 h figure was mostly the Flatcar rollout.**
  - Rollout hours on 12-28 (10:00-23:00) averaged 336 host ops/s on the node LVs.
  - The pilot VM 206 contributed 59 of the 24 h mean. It has been destroyed: no `qm config`, no LVs, and 0 ops since about 22:40 UTC on 12-28.
- **What generates the writes now, in host ops/s, approximately:**

| # | Source | ops/s | Share of node-disk ops |
|---|---|---|---|
| 1 | etcd on k8s-master | about 19 | 20% |
| 2 | Pod starts and image pulls on the workers: CI on node2/node4/node5, trivy-operator scan Jobs, CronJobs | about 35-40 | 38% |
| 3 | A fixed floor on each Flatcar worker: ext4 metadata writeback, container logs written about every 5 s, and journal commits | about 30, 7-9.5 per node | 31% |
| 4 | Reads | about 10 | 10% |
| 5 | node1 logs and metadata | about 3 | 3% |

- **The Dec 28 22:00-23:00 peak was the rebuilds of node2 and node4.** The node LVs hit 630 ops/s against 1,347 on sdc+sdd.
  - Each fresh 256 GB data disk pulled every image its pods needed: node4 made 73 pulls that hour, node2 made 35.
  - They wrote at 750-920 w/s (40-48 MB/s, close to the 60 MB/s QEMU cap) for node2 from 21:50 to 22:05. Node4 wrote at 290-780 w/s from 22:25 to 23:00.
  - This was one-off.

## Ranked table (host ops/s on the HDD LVs)

Host numbers are 12-29 00:00-09:00 UTC means. Mechanism numbers are guest requests/s from three 5-minute ftrace windows (t1 08:45, t2 08:53, t3 09:01 UTC). Host/guest for these small writes was 1.00-1.15 (window w1). Host reads also add about guest read bytes / 64 KiB, because dm-thin splits I/O at its 64 KiB chunk size.

| Node | host r/s | host w/s | Share of sdc+sdd | Mechanism, guest req/s, quiet windows t1 / t3 | Evidence |
|---|---|---|---|---|---|
| k8s-master (Ubuntu, kernel 7.0) | 0.3 | 19.0 | 4.2% | etcd is 97%: bbolt `snap/db` pages 6.9 / 8.8, WAL 3.6 / 4.1, empty preflushes 5.6 / 6.3 (fdatasync), jbd2 journal 2.1 / 2.6 (1.05-1.28 commits/s), metadata 0.45-0.65, logs 0.2. etcd raft proposals 3.9/s, WAL fsync 3.7/s, backend commits 0.98/s (`--backend-batch-interval=1s`). | trace t1/t3; `etcd_disk_*`; `etcd_server_proposals_committed_total` |
| k8s-node4 (Flatcar, CI) | 2.1 | 21.1 | 4.9% | Churn 24 pods/h and 13.6 pulls/h. t1 had a CI OpenTofu run: CI workspace files 4.2, containerd `meta.db` 3.3 (0.85 fdatasync/s), metadata 2.6, containerd-shim 1.3, flushes 1.4, logs 0.7. Reads: `tofu` 10 r/s. From 08:22 another session's cold-boot tests (presence `node:k8s-node4`) rebooted it twice, so later windows are excluded. | trace t1; churn and pull queries below |
| k8s-node2 (Flatcar, CI) | 3.2 | 18.5 | 4.7% | Floor 9.3 / 7.5: metadata 4.1 / 2.3, container logs 3.3 / 3.1 (49 files), mailserver `check-for-changes` 0.5, journal 0.4-0.5, trivy `fanal.db` 0.1-0.2, provisioner flush 0.2. The rest is CI pods, trivy scans and `:latest` pulls (13 churn/h, 8.3 pulls/h). | trace t1/t3; kubelet and containerd journal |
| k8s-node5 (Flatcar, CI) | 2.6 | 15.7 | 4.0% | Floor 9.7 / 15.4: metadata 4.7 / 5.3, logs 2.4 (51 files), containerd `meta.db` 0.2 / 2.3 plus snapshotter db 0.1 / 0.4 plus shim 0.1 / 0.9, chrome-worker `BrowserMetrics-*.pma` 0.7 / 1.1, flushes 0.5 / 1.3, tika fsync 0.1. Reads 1-9 r/s: nextcloud-todos python 3.5, grafana 1.2. | trace t1/t3 |
| k8s-node3 (Flatcar) | 0.7 | 9.9 | 2.3% | Floor 7.6 / 7.2: metadata 4.0 / 3.7, logs 2.3 / 2.7 (40 files), journal 0.4, flush 0.2, `vlmcsd.log` 0.1. Few pod starts (3/h). | trace t1/t3 |
| k8s-node1 (Ubuntu GPU, kernel 6.8) | 0.9 | 3.4 | 0.9% | Logs 1.3-1.5 (25 files), metadata 0.6, 0.02 journal commits/s (`commit=60` holds now that nothing fsyncs). | trace t1/t3 |
| SSD OS disks of node2-5 (VG `ssd`) | ~0.1 | 0.03-0.6 each | 0% of HDD | Runtime records, kubelet state | per-LV query |
| **Total, HDD** | **9.8** | **87.6** | **21%** | | |

### By mechanism, all nodes (host ops/s, 00:00-09:00 mean)

| Mechanism | ops/s | How measured |
|---|---|---|
| etcd WAL, bbolt commits, flushes and journal on master | ~19 | trace; Prometheus etcd metrics |
| Pod starts and image pulls on node2, node4, node5 (CI steps, trivy scans, CronJobs) | ~35-40 | Fleet-wide regression over 40 node-hours (R² 0.52): w/s = 7.6 + 0.22 × churned pods/h + 0.92 × pulls/h. That is about 800 host writes per churned pod and about 3,300 per pull. Cross-check: worker hourly means minus the quiet-window floor. |
| ext4 metadata writeback on the Flatcar data disks (inode tables 0.9-2.4, dir/extent 0.6-1.6, block bitmaps 0.4-0.7, inode bitmaps 0.2-0.4, superblock and GDT 0.2-0.4 req/s per node) | ~13-18 | trace WM requests classified against `dumpe2fs` |
| Container log writeback, every ~5 s per file on 6.8 and 6.12 kernels (25-51 files per node) | ~10-12 | trace; per-inode writeback intervals |
| jbd2 journal on the data disks (one timer commit every 5.1 s) | ~2 | trace `jbd2_run_stats` |
| Reads (CI binaries, a few small-file readers, containerd start) | ~10 | trace and per-LV query |
| Named app writers: chrome `.pma`, mailserver `check-for-changes`, trivy `fanal.db`, tika, openebs provisioner, eurooffice Postgres | ~2.5 | trace |

### Ruled out or negligible now

| Candidate | Finding |
|---|---|
| Swap | None. No swap on Flatcar or on the Ubuntu nodes; `pswpin` and `pswpout` are 0. |
| journald | Volatile on every node. No journal files in any trace. |
| Alloy and Loki shipping | Alloy cgroups at 0.02-0.04 bios/s. The 12-27 `positions.yml` fsync fix holds. |
| Calico | Log files 0.04-0.07 req/s per node. IPAM is 0.17 etcd writes/s. |
| Image garbage collection | Fresh data disks are 21-28% full, so GC is weeks away. |
| Page-cache misses from memory pressure | No read bursts in the last 9 h; the largest hourly node read was 9 r/s. The memcg thrashers of 12-27 are gone. Two containers sit near their limit: forgejo at 90% of 2 GiB (718k file refaults in 14 h) and pg-cluster-v18-2 at 96% of 7 GiB (14M). Both read from their PVCs, not from node disks; this is for the PVC owner. |

## What changed since the Dec 27 research (/tmp/node-iops/writes.md)

| Dec 27 finding | Now |
|---|---|
| etcd 32-34 ops/s, one jbd2 commit per WAL fsync | 19-23 guest, host p50 21.5 against 34.4. WAL fsync 3.7-4.0/s against 6.4-7.2/day. 1.05-1.28 commits/s against 5.6 fsyncs/s. Leases fell from 3.28 to 2.05 writes/s. |
| Continuously appended files written every 5 s on 6.8 nodes; cause inferred as a `dirtied_when` bug | **Still true, and now on all four Flatcar workers (kernel 6.12) as well as node1.** The mechanism is now measured (below). Master (7.0) writes the same files every 25-60 s. |
| containerd `meta.db` 7-17 ops/s | Moved to the HDD data disk on Flatcar. 0.2-6.7 req/s, scaling with pod starts. |
| Pod start costs 300-500 guest ops | Regression gives about 800 host writes per churned pod (start plus stop) and 3,300 per image pull. |
| chrome-worker `.pma` 2-4 | 0.7-1.4 on node5. Still open. |
| alloy-journal positions 1.1 | Gone. |
| trivy `fanal.db` 0.61 | 0.1-0.2. |
| mailserver `check-for-changes` 0.49 | 0.49, unchanged. Still open. |
| tika fsync, eurooffice Postgres in rootfs | Still present, at 0.1 and 0.01-0.05 fsync/s. |
| Root fs `commit=60`, noatime | Holds on the Ubuntu nodes and the Flatcar SSD root. **The Flatcar HDD data disk has no `commit=`** (next section). |

### New: why files and metadata are written every 5 s on 6.8 and 6.12

- **The writeback reason is background writeback.** A 55-60 s trace of `writeback:writeback_start` per node:

  | Node (kernel) | periodic starts/min | background starts/min |
  |---|---|---|
  | node3 (6.12) | 131 | 61 |
  | node5 (6.12) | 160 | 55 |
  | node1 (6.8) | 177 | 80 |
  | master (7.0) | 87 | **0** |

- **Each per-cgroup writeback context** (`containerd.service`, `kubelet.service` and pod containers) **starts a background pass right after every periodic wakeup.** That is every `dirty_writeback_centisecs` (5 s).
  - A background pass writes every dirty inode regardless of `dirty_expire_centisecs` (30 s). That is why each log file is written about every 5-20 s: median 10-16 writebacks per file per 300 s on the Flatcar nodes and node1, against 5 on master.
  - About 95% of kworker `ext4_writepages` calls have `for_kupdate=0`.
  - I did not identify the kernel change that removes this in 7.0.
- **This corrects the Dec 27 inference.** The Dec 27 canary (memory #22987) found no effect on node5 because containerd's sync writeback at pod starts dominated there. node3 now has almost no sync writeback (0 `syncfs` in t1 and t3), so it is a clean canary.

### New: the Flatcar data disk commits its journal every 5 s

- `var-mnt-data.mount` in `stacks/k8s-flatcar-workers/main.tf` mounts the HDD data disk with `Options=noatime` only, so ext4 uses its default `commit=5`.
- The SSD root gets `commit=60` from `root-remount.service`, and the Ubuntu nodes had `commit=60` on their HDD root. So the 60 s setting now sits on the SSD, and the HDD got the 5 s default.
- Trace: `jbd2_start_commit ... sync 0` every 5.1 s (`running 5099` ms), 0.19-0.20 commits/s on node2, node3 and node5.
- Each commit re-dirties about 40-50 metadata blocks (avg 43-53 blocks logged), which the 5 s background writeback then writes home: 2.3-5.3 WM req/s per Flatcar node.
- node1 (6.8, `commit=60`, no fsync callers) writes 0.6 WM req/s with 25 log files, against 3.7-4.0 on node3 with 40.

### New: trivy-operator scan Jobs are a top pod-start source

- From 00:00 to 08:20 UTC, node1, node2, node3 and node5 started 328 pods. 84 of them (26%) were `trivy-system/scan-vulnerabilityreport-*` and 59 (18%) were Woodpecker CI pods. node4's journal was lost at its reboot.
- `OPERATOR_SCANNER_REPORT_TTL=72h` over 1,235 VulnerabilityReports means about 17 rescans/h at steady state. Reports created per hour on 12-29: 3-19.

### New: the OpenEBS hostpath provisioner fsyncs its klog file every 5 s

- `provisioner-localpv` logs to `/tmp/provisioner-localpv...log.INFO.*` in its container layer on the HDD data disk. klog's flush daemon fsyncs it every 5 s: 0.20 fsync/s on each CI node, each an empty preflush.

## Candidate cuts

**Applied 2026-12-29** (Viktor approved items 1-5; he accepts losing a few seconds of data at power loss and relies on the daily backups). No canary was run first.

- #1: `vm.dirty_writeback_centisecs=3000` on every node, master included, through the `sysctl-inotify` DaemonSet, the Flatcar Butane sysctl file and `playbooks/k8s-node-tuning.yml`.
- #2: `Options=noatime,commit=60` in the Butane config only. It reaches each Flatcar worker at its next planned rebuild; the running workers keep `commit=5` until then.
- #3: `scannerReportTTL` 168h.
- #4: `--logtostderr=true` through the post-renderer, now `stacks/openebs-hostpath/files/postrender.sh`.
- #5: `--backend-batch-interval=5s`, in the etcd manifest and in kubeadm-config.
- #6 (approved later the same day), from etcd-cuts.md items 2, 3 and 8. Lease renewals counted with a `kubectl get leases -A --watch-only` stream, 31 min before (16:16-16:47 UTC) and 31 min after (17:07-17:38 UTC):
  - CNPG operator: one replica, `--leader-elect=false`, Recreate (infra 35efe1e71) took lease `db9c8771.cnpg.io` from 0.498 to 0 writes/s, Postgres primary unchanged. **Reverted the same day**: Viktor keeps 2 replicas with leader election (decided 2026-12-27) so failover never waits for one operator pod, and accepts the 0.49 writes/s.
  - pvc-autoresizer: still needed (it grew garage-data 3 times and claude-sessions twice on 12-26 and 12-27). It runs our build of 0.23.0 with the flags of topolvm/pvc-autoresizer#418 (`images/pvc-autoresizer`, infra b6b88c2d9), `--leader-election=false`, one replica (infra 1d3bbd068). Lease `49e22f61.topolvm.io` 0.497 -> 0 writes/s. One replica of the release alone would not have helped: its leader renews every 2 s however many standbys there are.
  - All lease renewals 2.05 -> 1.06 writes/s with both cuts in (watch; the before figure leaves out a throwaway test namespace's three CNPG instance leases). apiserver lease PUT 200: 1.94/s (15:30-16:00) -> 1.06/s (17:08-17:38).
  - Calico tier creates: not changed, 0.29 409s/s. Viktor: wait for v3.33.2 or v3.34.0 with the fix, no workaround. The fix (projectcalico/calico#14002) is in master and release-v3.34 but in no release; v3.33.1 and release-v3.33 still create without a get. `healthChecks: Disabled` would stop the calls but keeps calico-kube-controllers unready (its readiness reporters start not ready and only the health loop sets them).
- #7 (approved later the same day): CronJob, Job and CI images pinned by version tag or `:latest@sha256` digest so Kyverno gives them IfNotPresent, Renovate moves the pins (infra 8620e49bf, 8f94eb321, aa44f7abe); chrome-service `/profile` and mailserver `/tmp` on Memory emptyDirs. Pulls of these images fell from 33 an hour to about 2. App CronJobs whose own CI sets the tag still float. Later the same day those moved too: app deploys now set the tag on the app's CronJobs (deploy account may patch CronJobs; Terraform ignores CronJob images) and the gha-runner image is pinned by digest (infra 4192cd36c, f2a711b08). 0 `:latest` pulls in the 90 minutes after, against 93 a day before.

Host ops/s saved are estimates. Each needs a before/after over at least 24 h against the 7-day distribution (memory #13161).

| # | Change | Est. host ops/s saved | How estimated | Effort | Risk | Needs Viktor |
|---|---|---|---|---|---|---|
| 1 | `vm.dirty_writeback_centisecs` 500 -> 3000 on the 6.x nodes (Flatcar node2-5, node1). The background pass then runs every 30 s instead of every 5 s. | 8-15 | Log writeback 1.3-3.3 req/s per node, to about 0.3-0.6 at master's cadence. Part of the metadata writeback follows the same cadence. Upper end assumes metadata halves. | Canary: `sysctl -w` on node3, then 3+3 interleaved windows with this harness (`/tmp/host-io/nodes-work/scripts/run-trace.sh`, `intervals.py`). Rollout without rebuilds: add it to the privileged `sysctl-inotify` DaemonSet (`stacks/monitoring/modules/monitoring/loki.tf`, already runs `sysctl -w` on every node). For new builds, add it to the Butane sysctl file. For node1, `playbooks/k8s-node-tuning.yml`. | Low. Up to 30 s more unsynced data for writers that never fsync. | Yes: the Dec 27 canary was inconclusive, so this rests on the new mechanism. |
| 2 | `commit=60` on the Flatcar data disk: `var-mnt-data.mount` `Options=noatime,commit=60`. This matches the Ubuntu nodes and the Flatcar root. | 6-14 | Journal commits 0.2/s to about 0.02/s plus fsync-forced ones. WM 2.3-5.3 per node toward node1's 0.6. CI nodes gain less while something fsyncs every 5 s (see #4). Overlaps with #1; together about 15-25. | Canary: `mount -o remount,commit=60 /var/mnt/data` on node3. Rollout: Butane change plus a rebuild per worker (Ignition runs once). Each rebuild costs about 15 GB of SSD writes and a 30-60 min pull burst of 300-900 HDD w/s, so ride the next planned rebuild. | Low. Up to 60 s of metadata lost on a crash for non-fsynced changes, as on the Ubuntu nodes. | Yes: rebuild timing |
| 3 | trivy-operator `OPERATOR_SCANNER_REPORT_TTL` 72h -> 168h (or no TTL, rescan on image change) | 2-4 (+~0.4 on master) | About 17 scans/h × about 800 host writes per pod start (regression), plus about 25-50 etcd writes per pod | One value in `stacks/trivy-operator` | Reports up to 7 days stale for unchanged images | Yes: CVE freshness against I/O |
| 4 | OpenEBS provisioner: `--logtostderr=true` (klog) through the chart args or the existing post-renderer (`stacks/openebs-hostpath`) | 0.6-0.9 (3 CI nodes) | 0.2 empty flushes/s per node, plus the forced commits it would cause once #2 lands | Small | Low | No |
| 5 | etcd `--backend-batch-interval` 1s -> 5s (`stacks/rbac/modules/rbac/etcd-tuning.tf`) | 5-8 on master | Each bbolt commit costs about 7-9 page writes plus 2 fdatasyncs at about 1 commit/s. Page writes per commit grow sub-linearly: 17 proposals per commit gave 10.5 page writes, 4 gave 7. So 0.2 commits/s should cost about 2.5 instead of 9-11 req/s. | One value; restarts etcd once (single control plane), applied by CI | Low-medium. The WAL still fsyncs every proposal, so durability is unchanged. Replay after a crash covers up to 5 s. Not previously proposed (etcd-cuts.md does not cover it). | Yes: brief API outage at apply |
| 6 | Still open from etcd-cuts.md items 2, 3, 8, 10: CNPG operator lease 0.49/s (no retry-period flag in 1.30; only `--leader-lease-duration`/`--leader-renew-deadline`); pvc-autoresizer lease 0.49/s (0.23.0 has no leader-election flags at all); Calico `calico-kube-controllers` POSTs tier `default` and gets 409 at 0.30/s (v3.33.0); nfs-csi sidecar leases 0.2/s | about 3-3.5 on master | 1.5 of 4.0 etcd writes/s; about 2.4 guest req per extra proposal (WAL write, flush, 0.38 journal) | As in etcd-cuts.md | As in etcd-cuts.md | Already with Viktor |
| 7 | Still open from writes.md: chrome-service `profile` emptyDir to `medium: Memory` (node5 0.7-1.4); mailserver `/tmp` on a Memory emptyDir (node2 0.5); pin CI and Job images instead of `:latest` with `Always` (node2 since midnight: `bitnami/kubectl:latest` 19 pulls, `job-runtime:latest` 15, `plugin-git:latest` 7, `infra-ci:latest` 7, `gha-runner:latest` 7) | 1.5-2.5, plus pull savings (up to about 3,300 writes per real pull) | trace; containerd journal | Small each | Low | No |
| - | Node reboots and rebuilds | Not steady state | Each costs the peers a pull burst: 08:25-08:35 today 164-383 w/s on node2, node3 and node5 after node4's test reboot, then 200 r/s on node4 at return. Pre-pull per `docs/runbooks/flatcar-workers.md`. | | | |

## What I could not measure

- node4 after 08:22 UTC. Another session holds `node:k8s-node4` for cold-boot tests (reboots at 08:22 and 08:56). After the second reboot its disk names swapped (data disk is now `sda`), so my t3 trace there captured the SSD. node4's figures come from Prometheus 00:00-08:20 and window t1.
- Night jobs (00:00-02:00) per process. The traces ran between 08:39 and 09:06 UTC. The night share is inferred from hourly LV data and pod churn.
- The pod-start and pull costs come from a regression over 8 hours (R² 0.52), not a trace of a CI run.
- Unresolved inodes (closed files: 0.1-1.1 req/s per node) were not mapped to paths, to avoid scanning inode tables from the HDD. node2's top one, inode 2131761 (0.49/s), is mailserver `check-for-changes` (seen by comm).
- The kernel change behind the 7.0 behaviour is not identified.
- The post-change history is 8-9 hours on freshly built workers.

## Appendix: method and evidence

- **Host per-LV:** `node_disk_{reads,writes}_completed_total` and `node_disk_{read,written}_bytes_total` on `instance="pve-node-r730"`, joined to `node_disk_device_mapper_info` on `device`. Hourly 12-20 to 12-29, 5-minute around the peak. Script: `/tmp/host-io/nodes-work/scripts/pull.py`; data in `hourly.json`, `peak5m.json`.
- **Guest snapshots:** `/proc/diskstats` (reads, writes, flushes), every cgroup's `io.stat`, `/proc/fs/jbd2/*/info`, vmstat and PSI, every 60 s. Windows: w1 08:39:43-08:49:53 (clean except node4), w2 (node4 reboot), w3 09:01-09:09. Scripts: `snap.sh`, `run-samp.sh`, `analyze_samp.py`.
- **Guest traces:** a private ftrace instance (`/sys/kernel/tracing/instances/hostio`) on each node's HDD disk for 300 s, removed afterwards and checked.
  - Events: `block_rq_issue`, `block_bio_queue`, `ext4_writepages[_result]`, `ext4_sync_file_enter`, `ext4_sync_fs`, `jbd2_start_commit`, `jbd2_run_stats`.
  - Bios queued inside `ext4_writepages` are tied to the inode. Inodes are resolved through `/proc/*/fd` and `/proc/*/maps`. WM requests are classified against `dumpe2fs` and `debugfs -c -R 'ex <8>'`.
  - Scripts: `trace.sh`, `run-trace.sh`, `analyze_trace.py`, `intervals.py`, `classify_wm.py`, `wbreason.py`; writeback reasons: `wbtrace.sh`. Raw data in `/tmp/host-io/nodes-work/{trace,samp,layout}`.
- **etcd:** `etcd_disk_wal_fsync_duration_seconds_count`, `etcd_disk_backend_commit_duration_seconds_count`, `etcd_server_proposals_committed_total`, `etcd_request_duration_seconds_count` by resource. A 120 s `kubectl get leases --watch-only` gave per-lease renew rates (`lease-watch.txt`). The kube-apiserver audit log identified the tier creator.
- **Pod churn:** `count by (node) (group by (node, uid) (count_over_time(kube_pod_info[1h]))) - count by (node) (kube_pod_info)`. **Pulls:** `increase(kubelet_image_pull_duration_seconds_count[1h])`. Per-workload pod starts and pulled images come from each node's kubelet and containerd journal.
- **Peak hour:** VM 206 LVs absent and `qm config 206` empty. LV creation times: node3 18:31, node5 19:47, node2 21:46, node4 22:22 UTC on 12-28.
