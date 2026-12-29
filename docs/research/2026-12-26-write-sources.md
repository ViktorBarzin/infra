# R730 disk writes: where they come from, why they jumped after the 12-26 reboot, what to cut (2026-12-26)

Read-only research. No host, VM, cluster or repo state changed. Sources: Prometheus via `homelab metrics query` (host `node_disk_*` joined to LV names through `node_disk_device_mapper_info`, devvm `cgroup_io_written_bytes_total`, CNPG and kube-state-metrics), `ssh root@192.168.1.127` (`/sys/block/dm-*/stat`, cgroup `io.stat`, `lvs`, `pidstat`, `/proc/<pid>/io`), `ssh k8s-node*` (cgroup `io.stat`, `lsblk`), all taken 22:00-23:10 UTC on 2026-12-26.

## Answer

| Question | Answer |
|---|---|
| Where do steady-state writes come from? | sdc 498 GB/day, sdd 116 GB/day (7 days 12-16 to 12-23). **k8s node root disks 239 (48% of sdc)**, devvm 128 (26%), NFS 44, Windows10 23, sdc PVCs 25. On sdd: the two Postgres instances 55, ClickHouse `claude-sessions` 20, MySQL 16. Inside the CI nodes, most root-disk writes come from short-lived pods: Woodpecker steps and agent jobs. |
| Why did writes jump after the boot? | 1,241 GB in the 15.1 h after the boot, against 387 GB at the steady rate, so 854 GB extra. **About 85% of the extra came from work started that day, not from the reboot**: the VM 301 build plus copy-on-write after its snapshot (about 220 GB), Postgres retention purges and a MySQL-to-Postgres migration (138), a ClickHouse rebuild (49), the k8s-node1 GPU driver move (76), and a CI and agent day at twice the usual pod count. The reboot itself cost about 65 GB in the first 1.6 h, and a few more items listed in section 2. |
| Viktor's "cache, then read at boot" | **The boot itself behaved that way.** In the first 1.6 h sdc read 128 GB and wrote 61 GB. Images were not re-pulled in bulk: each node's containerd wrote 1-14 GB in 15 h, and that figure includes container logs. The big writes started hours later and followed what people and agents were doing. |
| Biggest cuts | CI and agent job caches on the CI nodes (20-35 GB/day est.), devvm mount and scratch settings (10-30 est.), host journal noise (4-8 est.), Windows10 VM housekeeping (5-10 est.), snapshot exclusions (3-6 est.). Together **about 40-80 GB/day, 7-13% of the 614 GB/day steady total**. Most writes are real work, so no single cut changes the SSD sizing. |

**Measured** means read from counters over the stated window. **Est.** means derived, with the method given.

## Method and its limits

- Steady window: 2026-12-16 00:00 to 2026-12-23 00:00 UTC. The host booted on 2026-10-23 and again on 2026-12-23 13:55, so this window sits inside one host boot. The `dm-N` numbers change when LVs are created, so a volume counts only if it has the same `dm-N` at both ends of the window. Four LVs moved, and they are added back from per-day queries.
- This window is lower than the 7-day figure in the brief (sdc 610) because that figure includes the two reboot days. 30-day average: sdc 705. The quiet day 12-25 shows how far activity moves the total: the devvm alone wrote 39 GB that day and 164 GB the day before.
- Post-boot window: 07:22 to 22:30 UTC on 12-26 (15.1 h), from the host's own `/sys/block` counters. Prometheus has no host samples from about 18:20 to 20:05, the hour the kube-apiserver restarted. Hourly charts miss that gap, and the counter differences across it are correct.
- Per-pod data on k8s nodes exists only as cgroup `io.stat` since each cgroup started. `container_fs_*` is dropped in `prometheus_chart_values.tpl`, so there is no per-pod write history. In-node shares below are from 12-26 and are scaled to steady state where marked.

## 1. Steady-state write budget

### sdc, the 12 TB HDD pair (VG `pve`): 498 GB/day measured

| Writer | Volume | GB/day | What writes inside it |
|---|---|---|---|
| k8s-node4 root | vm-204-disk-0 | 71.6 | CI node. See the in-node split below |
| k8s-node3 root | vm-203-disk-0 | 47.9 | containerd, cronjob pods, flaresolverr |
| k8s-node2 root | vm-202-disk-0 | 40.4 | CI node |
| k8s-node5 root | vm-205-disk-0 | 34.6 | containerd, wrongmove-embed, traefik |
| k8s-node1 root | vm-201-disk-0 | 24.0 | GPU node |
| k8s-master root | vm-200-disk-1 | 20.7 | etcd about half (9.4 GB in 15 h on 12-26) |
| devvm | vm-102-disk-0 + disk-1 | 111.5 + 16.1 | T3 servers and agents 56.5 (Ivan's agents 52.4, which includes his 12-17 e2e episode), wizard's user sessions 23.4, docker 12.7, kernel and other about 10 |
| NFS server | nfs-data | 43.6 | `nfsd` 56 GB/day received. Nightly dumps (Postgres 6.3, MySQL 1.3, etcd 1.2 GB per run), tv recorder, frigate, cloud buckets, backups of chrome-service and claude-sessions |
| PVCs on sdc, about 60 | vm-9999-pvc-* | 24.5 | Loki 7.8, rybbit ClickHouse 3.7, Prometheus 2.8, chrome-service 2.4, paperless 1.4, forgejo 1.3, the rest under 1.3 each |
| Windows10 | vm-300-disk-0 | 23.1 | iVMS-4200, BabyWare, Windows housekeeping |
| docker-registry | vm-220-disk-0 | 9.9 | pull-through cache |
| OPNsense | vm-100-disk-0 | 7.9 | |
| Thin-pool overhead | data_tdata minus the sum of thin LVs | 11 | per-day range 6-18. Snapshot copy-on-write and the zeroing of new 64 KiB chunks. The counters do not separate the two |
| Thin-pool metadata | data_tmeta | 4.5 | |
| Host root | root | 2.3 | the journal was in RAM until 12-26 |
| Host swap | swap | 1.1 | zram takes the rest |
| **Unattributed** | | **3.3** | counter rounding |
| **Total** | | **498** | |

### sdd, the 600 GB SAS pair (VG `sas`): 116 GB/day measured

| Writer | PVC | GB/day | Notes |
|---|---|---|---|
| Postgres `pg-cluster-v18-2` | 5b423d4a | 28.3 | about 6 GB/day of WAL (`cnpg_collector_wal_bytes`). Checkpointer writes 4.0-4.9 GB/day, bgwriter 1.8-3.1 GB/day. The other ~13 GB/day per instance is not broken down |
| Postgres `pg-cluster-v18-1` | 9e5c4647 | 26.8 | the replica writes about the same as the primary, because it replays the same WAL |
| ClickHouse `claude-sessions` | 873f0287 | 20.4 | merges |
| MySQL `mysql-v26-0` | 5b56e71d | 16.1 | being migrated to Postgres |
| immich Postgres | 6f0f8a28 | 4.5 | |
| Redis | dcc00719 | 4.1 | |
| renovate caches | 2c8b9811, 3b4a4634 | 4.0 | |
| garage meta and data | 8135438d, 15737aa8 | 4.3 | |
| Thin-pool overhead | | 6.0 | peaks in the hour after the 03:32 snapshot run, so this one is mostly copy-on-write |
| Thin-pool metadata | | 1.3 | |
| **Unattributed** | | **0.2** | |
| **Total** | | **116** | |

sda, the backup pair, took 29.6 GB/day. sdb, the SSD, took 7-17 GB/day, except 82-147 GB/day on 12-17 and 12-18 while the devvm cache was attached. Neither disk is in the totals above.

### Inside the k8s node root disks (measured 12-26, cgroup `io.stat` since boot)

| Node (hours up) | Root GB | Finished pods | containerd | docker builds | Running pods | Kernel and other |
|---|---|---|---|---|---|---|
| node4, CI (15.1) | 89.0 | 51.0 | 14.0 | 8.9 | 2.5 | 12.6 |
| node2, CI (11.1) | 104.1 | 55 | 10.4 | 12.9 | 12.8, of which the CNPG replica 8.7 | 12.8 |
| node3 (15.1) | 32.5 | 7.3 | 10.6 | 0 | 6.4 | 7.5 |
| node5 (15.1) | 31.8 | 7.1 | 7.6 | 0 | 9.1 | 7.9 |
| master (15.1) | 18.1 | 0 | 1.0 | 0 | 9.8, of which etcd 9.4 | 6.3 |

- "Finished pods" means cgroups of pods that are no longer running. Their bytes stay in the parent `kubepods.slice`. On node2 and node4 these are mainly Woodpecker steps and claude-agent jobs: 289 of the 300 such pods with a node assigned ran on those two nodes (`kube_pod_info`, 15 h). Their workspace PVCs are `local-path`, so they sit on the node root disk. On the other nodes the finished pods are cronjobs.
- **CI and agent jobs in steady state, est. 40-70 GB/day.** Lower bound: CI nodes average 56 GB/day against 36 on the others, so about 40 extra in total. Upper bound: 12-26 shows about 0.32 GB per job pod (92 GB over 289 pods, after removing a cronjob baseline). At the steady 220 job pods/day that is 70 GB/day. 12-26 had 460 job pods/day.
- "docker builds" are the fallback GitHub builds that run in the cluster when the GitHub minutes run out. They ran on 12-26. The 12-12 research found them stopped from 12-10.
- containerd's figure includes image unpacking and the container logs that its shims write.

## 2. The spike after the 12-26 boot

### By phase

Steady sdc rate: 20.8 GB/h. Steady sdd rate: 4.8 GB/h.

| Phase (UTC) | sdc written | sdd written | sdc write rate vs steady |
|---|---|---|---|
| 07:22-09:00 boot and restart groups | 61 GB, while sdc read 128 GB | 3 GB | 1.8x |
| 09:00-18:00 | 560 GB | 170 GB | 3.0x |
| 18:00-20:10, Prometheus gap | 223 GB | 39 GB | 4.9x |
| 20:10-22:30 | 101 GB | 85 GB | 2.1x |

### By cause, 07:22-22:30 (15.1 h)

Extra = written minus the steady rate for the same 15.1 h.

| Cause | Extra GB | Kind | Evidence |
|---|---|---|---|
| VM 301 install | 126 | one-off | vm-301-disk-0 counter, 0 before 12:00 |
| Thin-pool overhead on `pve`: 101 GB against 7 normal | 94 | one-off | 66 GB of it in 18:00-20:10. VM 301 wrote 71 GB then, after its `snap_vm-301-disk-0_pre-kms` snapshot at 15:15, so each partial write copied a whole 64 KiB chunk. The 12:53 PVC snapshot run and new-chunk zeroing during the install add the rest |
| Postgres, both instances | 138 | one-off | the Technitium query-log cut to 14 days deleted 16.1M rows at 21:00. The Woodpecker 30-day purge deleted 5.5M at 22:00. The Nextcloud move from MySQL changed 4.9M rows at 15:00-17:00. Both PVCs wrote 16-21 GB/h at 21:00-22:00 |
| k8s-node1 | 76 | one-off | GPU driver moved to the host, node rebooted near 19:55. 34 GB in the 18:00 hour |
| k8s-node2 and node4 | 138 | busy day | 289 CI and agent job pods (2.1x normal), 22 GB of in-cluster docker builds. Node2 also rebooted near 11:30, and the CNPG replica on it wrote 8.7 GB to the root disk |
| devvm | 93 | busy day | wizard's sessions 51 GB, docker 21, docker's containerd 21 against 2.6 normal |
| nfs-data | 70 | mixed | the nightly chain ran after 09:00 instead of 00:00. It would have run anyway, and steady state already includes it. On top: claude-sessions snapshot test runs every 10 min (up to 11.6 GB of new files), cloud buckets 10.8 |
| ClickHouse `claude-sessions` | 49 | one-off | 39 GB in the 16:00 hour, during the "store transcript images once" rebuild |
| garage S3 | 31 | not attributed | 18:00-22:00 |
| Host root | 15 | new steady load | journald set to persistent on 12-26. It writes 8 MB/min, measured over 60 s on `/proc/<pid>/io`: about 11.5 GB/day at about 95 lines a minute. A root session added 1 GB |
| Other volumes, remainder | 24 | mixed | node5 +10, master +5, MySQL +4.5, docker-registry +4, sas overhead +4, Loki +3 |
| **Total extra** | **854** | | sdc +630, sdd +224 |

### What the reboot caused

- **The boot window**: about 30 GB more than steady in the first 1.6 h. The devvm wrote 10 GB before 08:10, and node roots about 25 GB.
- **CNPG replica catch-up**: 8.7 GB on node2's root disk. It is likely the WAL-restore spool in the pod's `/controller` emptyDir after node2's restart. This is inferred, not traced.
- **The host journal**: now persistent, a new 11.5 GB/day writer on pve-root.
- **The devvm's docker and containerd**: about 18 GB more than usual.

### The 12-23 reboot, for comparison

In the 24 h after the 12-23 boot (from 16:30, when Prometheus had host samples again), sdc wrote 725 GB against 498. The extra came from the devvm (+125: docker 90 GB spread evenly over the day, wizard's sessions 85), node4 +54, node2 +32, node1 +28 and claude-sessions +18. Postgres and nfs-data were at or below normal. That boot had no VM 301 and no purges, and the extra still came from daytime activity, not from the boot itself.

## 3. Cuts, ranked by estimated saving

Nothing here is applied. Savings are steady-state GB/day.

| # | Cut | Saves GB/day | How the estimate was made | Risk | Where |
|---|---|---|---|---|---|
| 1 | Keep the OpenTofu provider cache and a git reference clone on each CI node across pipelines, instead of a fresh `local-path` workspace for every pipeline. Apply the same to claude-agent job pods | 20-35 est. | half of the 40-70 GB/day of CI and agent job writes. Measure one pipeline's pod `io.stat` before building it | low: a stale cache, but the lock file pins providers | `.woodpecker/default.yml`, `stacks/woodpecker` (agent pod volumes), the claude-agent-service job template |
| 2 | devvm root `noatime,commit=60` and a longer `vm.dirty_expire_centisecs`. Agent and e2e `TMPDIR` on tmpfs for every user, which cut Ivan's e2e writes from 11-13 to 0.2-1.2 GB per 30 min on 12-17. `fsync=off` for throwaway dev databases in docker | 10-30 est. | 8-20 from the 12-12 research for the mount options, plus part of the 12.7 GB/day docker and the agent scratch | a crash loses up to 60-120 s of unsynced writes | `playbooks/devvm.yml`; the t3-serve unit environment |
| 3 | Windows10 VM 300: SysMain, search indexing and scheduled Defender scans off | 5-10 est. | 12-12 research estimate against a 23.1 GB/day disk | low | VM 300 settings, `docs/runbooks` for VM 300 |
| 4 | Host journal: silence the noisiest units: `pve-devvm-tf-acl.service` starts every minute (180 lines/h), `nut-driver@huaweiups` 800 lines/h, `blazer_ser` 272 lines/h. Or `MaxLevelStore=notice`, since promtail already ships everything to Loki | 4-8 est. | 11.5 GB/day measured, scaled by the share of lines removed | low: info-level lines stay in Loki only | `playbooks/pve-host.yml`, `files/pve/90-journald-persistent.conf` |
| 5 | Add high-churn PVCs that can be rebuilt to the snapshot exclusions: renovate caches, the immich-memories cache. Consider claude-sessions, which has its own backups. `dbaas` and `monitoring` are already excluded | 3-6 est. | sas copy-on-write about 6 GB/day, peaking after the 03:32 run | low for caches, medium for claude-sessions: you lose the 3-day rollback | `scripts/lvm-pvc-snapshot.sh` (`EXCLUDE_NAMESPACES`), deployed by `playbooks/pve-host.yml` |
| 6 | Postgres `checkpoint_timeout` from 60 to 120 min | 2-5 est. | checkpointer writes 4.0-4.9 GB/day per instance, plus fewer full-page images in WAL (0.8M a day) | crash recovery replays about twice the WAL | `stacks/dbaas/modules/dbaas/main.tf` |
| 7 | Move Technitium's query log out of Postgres, since ClickHouse already holds DNS history | not measured | about 264k inserts/day, but pg exports no per-database write bytes | low | Technitium app config, `stacks/technitium` |
| 8 | Turn off thin-pool zeroing (`lvchange -Zn`) | up to 11 on `pve`, est. | the part of the pool overhead that is not copy-on-write | **not recommended**: a guest can read another volume's old data from a new block. The VM root disks are not encrypted, and Cloud tenants share the pool | `playbooks/pve-host.yml` |
| 9 | Snapshot discipline for VMs: do not keep a snapshot on a VM that is still being built, or drop it as soon as the step is done | one-off, 66+ GB on 12-26 | measured pool overhead in 18:00-20:10 | none | runbook practice |

Not worth cutting: Prometheus 2.8 and Loki 7.8 GB/day are already tuned. The nightly dumps on NFS, about 9 GB per run, are the backups.

## 4. What could not be attributed, and why

| Gap | Size | Why |
|---|---|---|
| Postgres writes beyond WAL, checkpointer and bgwriter | about 13 GB/day per instance | Postgres 18 moved backend writes to `pg_stat_io`, which the CNPG exporter does not scrape. Candidates: backend evictions, temp files, WAL segment init and ext4 journal |
| Kernel and other share on node roots | 6-13 GB per node in 15 h | the root cgroup minus its children: ext4 journal (jbd2) and writeback not charged to a cgroup |
| Which finished pods wrote what | about 105 GB in 15 h on node2 and node4 | dead cgroups fold into the parent, and `container_fs_*` is dropped at scrape |
| nfs-data by directory | about 60% of the 97 GB written since boot | file counts by ctime found 37.6 GB of new files. The rest is in-place rewrites, such as SQLite databases on NFS. ctime also over-counts hardlinked backups (`--link-dest`) |
| garage S3 at 18:00-22:00 | 31 GB | no per-bucket write metric |
| devvm containers | docker 90 GB after 12-23, 21 GB on 12-26 | the exporter lumps removed containers into "(departed)". `docker ps` did not answer within 120 s at a load average of 27 |
| Thin-pool overhead split | 11 + 6 GB/day | `dm-thin` does not count copy-on-write and zeroing separately |

## 5. Node root disks in detail

The six node root disks wrote **239 GB/day** in the steady window (section 1). This section splits that by bucket. Sources, measured 12-26 23:00 to 12-27 00:00 UTC:

- cgroup `io.stat` since boot on every node.
- 6-8 minute cgroup and disk deltas.
- `/proc/<pid>/io` of jbd2, kubelet and containerd over 2 minutes.
- `kubelet_image_pull_duration_seconds` history.
- `Pulled` events for the last hour.
- Loki `bytes_over_time` per container.
- A 20-second loop over the io.stat of every Woodpecker and claude-agent pod for 18 minutes.

Per-process `write_bytes` is not usable here. The CNPG replica's containerd-shim showed 401 GB in 6 h, against 86 GB on that volume, because `write_bytes` counts every page dirtied and adds the bytes of reaped children. Only cgroup `io.stat`, jbd2 and the disk counters are used below.

### Buckets

| Bucket | 12-26 measured, GB/day at that day's rate | Steady estimate, GB/day | What is in it |
|---|---|---|---|
| Finished short-lived pods | node2 119, node4 81, node3 12, node5 11, master 0 | **60-110, the largest bucket** | about 3,190 cronjob pods a day (`kube_pod_info`, created by a Job, 7-day average) at about 35 MB each, plus the CI pods on node2 and node4 |
| containerd | 12-22 per worker node, master 1.6 | 50-80 | image unpacking and snapshots, container logs, its own metadata. Logs are the small part: Loki receives about 105 MB/h for the top 12 containers, traefik alone 50 MB/h. One tripit pod logged 11 MB in 8 min in one sample and 0.2 MB in 6 min in the next |
| Kernel and other | 10-28 per node | 50-70 | the root cgroup minus its children: the ext4 journal plus writeback that is charged to no cgroup. jbd2 wrote 3.4-4.1 MB per 2 min on node3 and node5, so about 2.5-3 GB/day per node. On two idle nodes at night, 75-85% of all root-disk writes were in this bucket |
| Running pods | node2 28 (CNPG replica 8.7), master 15.6 (etcd), node5 14.5, node3 10, node4 4 | 30-45 | etcd about 15 GB/day. wrongmove-embed about 9: the immich ML model cache in an 8 GiB emptyDir. flaresolverr about 6. traefik 1.5-4 per pod. claude-agent-service about 1.3 GB per hour of agent work |
| In-cluster docker builds | node2 28, node4 14 | 0 on most days | fallback GitHub builds, only when the GitHub minutes run out |

The ranges overlap because the per-pod costs come from one day. Their midpoints add up to about the measured 239.

### Finished pods

**Cronjobs.** In the steady window node4 ran 1,154 Job pods/day, node3 786, node5 626, node2 327 and node1 297. On 12-26 each finished pod on node3 and node5 cost 34-38 MB: 7.3 GB over 193 pods, and 7.1 GB over 210. The most frequent:

| Namespace | Pods/day | Jobs |
|---|---|---|
| crowdsec | 559 | `crowdsec-ipv6-ban-widen` and `crowdsec-lapi-reconcile`, both every 5 min |
| immich | 263 | `immich-search-probe` every 9 min, `immich-thumbnail-freshness` every 20 min |
| technitium | 224 | |
| monitoring | 199 | |
| netsec | 187 | |
| tripit | 152 | |
| claude-agent | 142 | `fixer-tick` every 10 min |
| redis | 140 | |
| wealthfolio | 136 | |

What each pod writes is not broken down, because a finished pod's cgroup is gone. Likely parts: a new container layer, the kubectl discovery cache in jobs that run `kubectl:latest`, Python bytecode, and the logs.

**CI step pods**, from the 18-minute loop:

| Step | Writes to the node root disk |
|---|---|
| `plugin-git` clone of infra | 69 MB, every infra pipeline |
| fallback GitHub runner job (`gha-runner:latest`) | 1.0-1.3 GB each. The job workspace was a per-job `proxmox-lvm-sas` PVC at 23:20 UTC, so these bytes are the runner's own files on the container layer |
| shared `buildkitd`, started 23:04 UTC (commit 00f3a3507) | 9 MB to the node root, and **9.3 GB in 12.5 min to its `buildkitd-cache` PVC on `proxmox-lvm-sas`**. Build writes now land on sdd, not the node root disks |
| `infra-ci` apply | only the first 3-16 MB was caught |

The apply step was not measured end to end. Its main avoidable part follows from the config. `ci/Dockerfile` line 60 sets `TF_PLUGIN_CACHE_DIR=/tmp/terraform-plugin-cache` inside the container, so every pipeline downloads and unpacks the provider set again. The newest versions on the devvm come to about 0.5 GB unpacked: cloudflare 204 MB, kubernetes 63, helm 63, kubectl 56, vault 43, authentik 41, proxmox 21. The zips add about 0.15 GB, so **about 0.6 GB per infra pipeline is a re-download** (est.).

The claude-agent "jobs" are the `fixer-tick` cronjob. The agent work runs inside the long-lived claude-agent-service pods.

### containerd and images

- `imagePullPolicy: Always` on 48 containers, mostly own `:latest` images: `job-runtime` 15, `kubectl` 9, `tripit` 8, `curl` 4. Most of those pulls take under 1 s and download nothing. In the last hour 36 pulls of `infra-ci:latest` on node4 took 0.4-1.0 s each.
- Real downloads, meaning pulls over 5 s: in the steady window each node made about 18-49 a day of 10-100 MB images, 8-21 of 100-500 MB and 1-5 of 500 MB-1 GB. That is about 5-11 GB/day compressed per node, est. It is an upper bound, because a slow pull can also be one that waited.
- Three drivers:
  - Own images rebuilt under the same tag.
  - The descheduler, which evicts up to 10 pods an hour (`maxNoOfPodsToEvictTotal: 10`). It hit that cap at 22:55. 5 of those 10 were `LowNodeUtilization` moves, which make the target node pull and the app warm up again.
  - `imageMaximumGCAge: 168h`, which deletes any image unused for 7 days even though the disks are 67-75% full against an 85% GC threshold. A weekly job's image is therefore pulled fresh every week.
- Node reboots also move pods. node2 rebooted near 11:30 UTC, node1 near 19:55 and node4 near 22:40.
- Settings checked on all six nodes: no swap, journald in RAM (`Storage=volatile`, 200M), root mounted `relatime,commit=60`, `vm.dirty_expire_centisecs=3000`, `containerLogMaxSize` unset (default 10Mi x 5).

### SSH logins to the PVE host from node2 and node4

- **Measured.** 2,418 root logins from 10.0.20.102 and 10.0.20.104 between 07:00 and 23:35 UTC on 12-26. 2,415 of them used the `woodpecker-pve-nfs-exports-sync` key, SHA256:6PcqZfwp...
- **They come in bursts of 75-120 a minute, about 29 runs that day (2,415 / 84).** Each burst is one run of `.woodpecker/pve-scripts-sync.yml`. `scripts/ci/pve-scripts-sync.sh` opens a new SSH or scp connection for every action, about 84 per run:
  - 27 `cat` for the diff
  - 4 for the 2 helpers
  - 27 for the 9 scripts and their units
  - 21 for the 7 disabled timers
  - 1 daemon-reload, 2 enables, 2 timer listings
- Snoopy shows each login also runs the motd scripts (`run-parts /etc/update-motd.d`: `10-uname`, `92-unattended-upgrades`).
- **Why so many runs (inferred, not traced in Woodpecker).** Only 6 commits on 12-26 changed a path in the pipeline's `when.path` list. Pushes that land a branch with "Merge forgejo/master into ..." commits carry those script paths again. For example, the push at 22:31 lists `scripts/lvm-pvc-snapshot.sh` against its first parent. So the path filter fires on most pushes on a busy day.
- **Cost.** At the parent's figure of about 10 journal lines per login and 100-300 KB of page writes per line on the now-persistent host journal: **about 2.4-7 GB/day on pve-root on a day like 12-26**, est.
- **Fix.** Run the sync in one SSH session: send a tar of all files and run one remote script that compares checksums, installs only changed files, and runs `daemon-reload` once. Exit early when every checksum matches. That leaves 1 login per run instead of about 84. Optionally drop `pam_motd` for non-interactive root logins in the host playbook.

### Fixes for the node root disks, ranked

| # | Fix | Saves GB/day | How the estimate was made | Risk | Where |
|---|---|---|---|---|---|
| 1 | Fewer cronjob pods: fold the every-5-to-15-minute monitors into long-running loops, or slow them down. Start with crowdsec's two 5-minute jobs (576 pods/day), immich's two probes, `fixer-tick`, `redis-acl-sync` and `net-worth-to-ha`. Measure one pod of each first | 30-55 est. | half of the 60-110 GB/day bucket at about 35 MB per pod | low to medium: a loop needs its own liveness check | `stacks/crowdsec`, `stacks/immich`, `stacks/technitium`, `stacks/monitoring`, `stacks/netsec`, `stacks/tripit`, `stacks/claude-agent-service`, `stacks/redis`, `stacks/wealthfolio` |
| 2 | Keep the provider cache and a git reference clone across CI pipelines: a hostPath cache on the two CI nodes, or providers baked into `infra-ci` as a filesystem mirror so they arrive once per image version | 15-25 est. | about 0.6 GB providers plus 69 MB clone per pipeline, at roughly 25-35 infra pipelines a day | low: the lock file pins providers | `ci/Dockerfile` (line 60), `.woodpecker/default.yml`, `stacks/woodpecker` (agent pod volumes) |
| 3 | Less image churn: `imageMaximumGCAge` from 168h to 720h. Deploy own images by tag or digest instead of `:latest` with `Always`. Lower the descheduler's `LowNodeUtilization` evictions | 10-25 est. | upper bound 5-11 GB/day compressed downloads per node, plus about 2x for unpacking, and the warm-up writes of moved pods | low; GC still runs at 85% disk | `playbooks/k8s-node-tuning.yml` / `stacks/rbac/modules/rbac/kubelet-config-tuning.tf`, `stacks/descheduler/values.yaml`, each app's image reference |
| 4 | Batch `pve-scripts-sync` into one SSH session and skip unchanged runs | 2.4-7 on pve-root, est. | 2,415 logins on 12-26 | none | `scripts/ci/pve-scripts-sync.sh`, `.woodpecker/pve-scripts-sync.yml` |
| 5 | Fallback GitHub runner: put the runner's home and tool cache on the per-job PVC or a shared cache | 0 normally; 20-40 on fallback days, est. | 1.0-1.3 GB per runner job | low | `.woodpecker/gha-runner.yml`, the `gha-runner` image |
| 6 | `noatime` or `lazytime` on node roots. `commit=60` is already set | 1-3 est. | part of the ~3 GB/day jbd2 per node | none | `playbooks/k8s-node-tuning.yml` |
| 7 | tripit: stop logging every trace span at INFO to stdout | 0.3-2 est. | 11.2 MB in 8 min and 0.2 MB in 6 min in two samples | none | tripit app config, `stacks/tripit` |

Not worth cutting: etcd about 15 GB/day is the cluster's database. Container logs as a whole are 3-6 GB/day.

### Gaps in this section

- No per-pod write history exists, because `container_fs_*` is dropped at scrape and finished cgroups fold into their parent. The per-cronjob cost is an average, not a per-job figure.
- An infra apply pod was not caught end to end. Its provider cost is computed from provider sizes, not measured.
- The first 10-minute sampler run on all nodes overlapped with a second run that used the same temp file names, so its per-cgroup figures were discarded. Only the clean 6-minute run on node2, node3 and node5 is used.
- All samples are from the night, when CI and agents were quieter than by day.

## Notes for the next person

- The device totals here agree with the LV sums to within 3.3 GB/day on sdc and 0.2 on sdd. Use a single-boot window and the `dm-N` stability check, or the per-LV numbers are wrong.
- The thin pool's `data` and `data_tdata` LV names exist in both VG `pve` and VG `sas`, and `data` also exists in VG `backup`. Group by `vg_name` as well as `lv_name`.
- Woodpecker's server and agents restarted 11-15 times on 12-26. Retried pipelines add to the CI writes above.

## 6. Corrections, measured 2026-12-27

Three estimates in sections 3 and 5 did not hold up when measured directly.

| Claim | Measurement | Result |
|---|---|---|
| Each finished cronjob pod costs about 35 MB, 60-110 GB/day in total | Writes to each node's root disk by pod cgroups, on all five workers for 6 minutes (00:40-00:46 UTC). Pods alive at both ends counted separately from pods that started or ended in between | node5 started 29 pods, which wrote 24 MB together. node3 started 5, which wrote 2 MB. **A short job costs under 1 MB**, so slowing or merging cronjobs saves about 3 GB/day at most. Not done |
| Image churn from the 7-day image GC, 10-25 GB/day | kubelet `Removing image` lines and containerd `stop pulling image ... bytes read` on node5, up 17 h | kubelet removed **0** images. containerd downloaded 2.8 GB, almost all new versions or a pod's first start on that node. Raising `imageMaximumGCAge` would not change this. Not done |
| Each infra pipeline downloads about 0.6 GB of providers | `ci/Dockerfile` | The providers are baked into the image's plugin cache since 2026-12-10 (`4a56e46ac`). The claim does not apply |
| containerd's metadata database rewrites much per pod | `strace` of containerd's `pwrite64` and `fdatasync` on node4 for 330 s | `meta.db` 1.2 MB and the snapshotter's `metadata.db` 0.3 MB in 330 s. Not a large writer |

What the same 6-minute run did show: node4's root disk took 4.9 GB, 4.2 GB of it from pods that ran through the whole window, while the other four nodes took 75-298 MB each. The burst ended before a per-pod sample, so the pod is not named here. node4 is a CI node, and the CI build cache and runner work folders moved off the node disks on 2026-12-26 (`00f3a3507`, `fb045ed52`, `a77501ea5`). The next measurement of the CI nodes should come after those changes have run for a full day.

Container logs, measured as `/var/log/pods` growth over 60 s on every node: Traefik 0.93 GB/day on node4 and 0.14-0.15 on the others, every other pod 0.2 GB/day or less.
