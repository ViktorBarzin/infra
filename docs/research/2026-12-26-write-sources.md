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

## Notes for the next person

- The device totals here agree with the LV sums to within 3.3 GB/day on sdc and 0.2 on sdd. Use a single-boot window and the `dm-N` stability check, or the per-LV numbers are wrong.
- The thin pool's `data` and `data_tdata` LV names exist in both VG `pve` and VG `sas`, and `data` also exists in VG `backup`. Group by `vg_name` as well as `lv_name`.
- Woodpecker's server and agents restarted 11-15 times on 12-26. Retried pipelines add to the CI writes above.
