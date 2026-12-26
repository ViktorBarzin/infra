# Read-heavy workloads on the R730: which should go to SSD (2026-12-26)

Read-only research. Nothing on the host, the cluster or the repo changed.
Updates `docs/research/2026-11-12-ssd-upgrade-cost-benefit.md` with 28 days of
per-volume data, and adds write rates, which the November table lacked.

## Answer

The biggest readers all write too much for the 850 EVO. Postgres, the devvm,
ClickHouse, the k8s node roots and `/srv/nfs` each write 20 to 200 GB/day. Any
one of them would use all of the EVO's spare wear budget of about 16 GB/day.
The volumes that read more than they write and are small together carry only
about 4 read IOPS. The EVO can take them now at no cost, but the gain is lower
latency for a few apps. It does not take load off `sdc`.

| Rank by read IOPS | Volume | Read IOPS | Writes GB/day | Size | Where |
|---|---|---|---|---|---|
| 1 | Postgres `pg-cluster-v18`, the primary pod | 64 for both pods | 62 for both pods | 2x 80G | **Fix with cache first** (dawarich), then new NVMe |
| 2 | devvm root, VM 102 | 49 | 200 over 28d, 95 over 7d | 328G | New NVMe, or more RAM. Not the EVO |
| 3 | k8s node roots, node2 and node3 | 13 to 23 | 53 to 71 each | 256G each | Stay; new NVMe later |
| 4 | `/srv/nfs` (`nfs-data`) | 15 | 40 | 4 TB | Stay |
| 5 | ClickHouse `claude-sessions` | 6 | 47 | 68G | New NVMe |
| 6 | docker-registry VM 220 (pull-through caches) | 1.3 | 8 | 150G | **EVO now**, best fit: the data can be re-pulled |
| 7 | Loki | 1.4 | 7 to 16 | 100G | EVO only instead of the registry; otherwise NVMe |
| 8 | Forgejo data | 1.1 | 0.9 | 50G | **EVO now**, but only once the restore is proven |
| 9 | Nextcloud data PVC | 0.7 | 0.0 | 29G | EVO now, small gain |
| 10 | Mailserver data | 0.5 | 0.8 | 10G | **EVO now**, but only once the restore is proven |
| 11 | Paperless data | 0.4 | 2.4 | 40G | EVO now, small gain |

The read IOPS and GB/day figures are **measured**: 28-day averages of host
`dm` counters, unless a cell says otherwise. Post-move latency and anything
marked "estimate" are **estimates**.

## Method

- Source: host node-exporter `node_disk_*{device="dm-N"}`, joined to LV names
  through `node_disk_device_mapper_info` at every 5-minute step. That join
  holds across the renumbering at each boot. I summed it into daily buckets for
  2026-11-28 to 2026-12-26 00:00 UTC, which is before the reboot at 07:22.
  Query shape:
  `sum_over_time((sum by (vg_name, lv_name) (rate(node_disk_read_bytes_total{instance="pve-node-r730",device=~"dm-.*"}[5m]) * on(device) group_left(vg_name, lv_name) node_disk_device_mapper_info))[1d:5m]) * 300`.
- PVC LVs mapped with `kubectl get pv`, VM IDs with `qm list`, sizes with `lvs`.
- Read latency is `read_time / reads` at the thin LV, so it includes queueing.
  "Read wait" is `rate(read_time)`, the average number of reads in flight. It
  measures how much waiting the volume causes in total.
- Cache figures come from `cnpg_pg_stat_database_*`, `mysql_global_status_*`,
  devvm node-exporter, and one read-only `pg_statio_user_tables` query on the
  current primary. Its stats cover the 5 hours since the pod restarted.

## 1. Read load, write rate and size per volume

Read IOPS show the 28d average, then the 7d average. GB/day are 28d averages,
with the daily median after the slash. Read:write uses 28d bytes. "Used" is
the thin LV allocation. The EVO's VG is thick, so a move there takes the full
provisioned size.

| Volume | Pool | Read IOPS 28d / 7d | Read GB/day avg / median | Write GB/day | R:W | Read ms 28d | Read wait 7d | Size, used |
|---|---|---|---|---|---|---|---|---|
| devvm `vm-102-disk-0` | pve | 49.3 / 35.7 | 70 / 66 | 200 (7d 95) | 0.35 | 19.7 | **0.72** | 328G, 322G |
| `pg-cluster-v18-1` | sas | 34.0 / 27.1 | 89 / 86 | 30 | 3.0 | 17.8 | 0.40 | 80G, 60G |
| `pg-cluster-v18-2` | sas | 30.2 / 34.2 | 54 / 28 | 32 | 1.7 | 6.6 | 0.19 | 80G, 61G |
| k8s-node3 root, VM 203 | pve | 23.3 / 58.0 | 94 / 16 | 53 | 1.8 | 20.2 | 0.32 | 256G, 190G |
| `nfs-data`, `/srv/nfs` | pve | 14.9 / 16.2 | 47 / 16 | 40 | 1.2 | 10.2 | 0.10 | 4096G, 3.7T |
| k8s-node2 root, VM 202 | pve | 13.0 / 21.0 | 38 / 27 | 71 | 0.54 | 29.7 | 0.38 | 256G, 193G |
| `renovate-cache` | sas | 10.4 / 14.4 | 5 / 5 | 1.2 | 4.2 | 10.5 | 0.16 | 5G, 1.7G |
| Windows10, VM 300 | pve | 8.6 / 12.8 | 20 / 17 | 16 | 1.2 | 9.9 | 0.10 | 160G, 99G |
| `garage-meta` | sas | 8.3 / 3.7 | 4 / 1 | 26 (median 2.3) | 0.15 | 11.2 | 0.03 | 20G, 13G |
| VM 310, transient, now deleted | pve | 8.0 / 10.3 | 31 / 36 | 20 | | 18.2 | 0.21 | gone |
| ClickHouse `claude-sessions` | sas | 6.2 / 11.8 | 29 / 10 | 47 (7d 21) | 0.62 | **77.3** | **0.56** | 68G, 67G |
| k8s-node4 root | pve | 6.1 / 11.8 | 12 / 7 | 77 | 0.16 | 11.4 | 0.08 | 256G, 244G |
| MySQL `data-mysql-v26-0` | sas | 6.0 / 4.7 | 9 / 8 | 25 | 0.36 | 2.3 | 0.01 | 30G, 17G |
| k8s-node5 / node1 roots | pve | 3.5 / 3.4 | 6 / 5 | 60 / 31 | 0.1 to 0.2 | 15 | 0.06 | 256G each |
| host swap | pve | 3.7 / 1.9 | 1 / 0 | 1.2 | | 20.1 | 0.03 | 8G |
| thin-pool metadata `pve/data_tmeta` | pve | 2.3 / 2.1 | 1 | 4.7 | | 33.8 | 0.06 | |
| Loki `storage-loki-0` | pve | 1.4 / 1.8 | 4 / 3 | 16 (7d 7.3) | 0.25 | **78.7** | 0.10 | 100G, 95G |
| docker-registry, VM 220 | pve | 1.3 / 1.7 | 5 / 4 | 8.0 (7d 9.3) | 0.63 | 34.8 | 0.06 | 150G, 60G |
| Forgejo data | pve | 1.1 / 1.7 | 3 / 3 | 0.9 | 3.3 | 27.3 | 0.03 | 50G, 50G |
| Nextcloud data PVC | pve | 0.7 / 0.7 | 2 / 1 | 0.0 | high | 63.9 | 0.01 | 29G, 16G |
| `renovate-apps-cache` | sas | 0.7 / 0.9 | 1 | 2.1 | 0.5 | 8.1 | 0.01 | 10G, 10G |
| Mailserver data | pve | 0.5 / 0.4 | 2 / 2 | 0.8 | 2.5 | 64.7 | 0.02 | 10G, 9.6G |
| Paperless data | pve | 0.4 / 0.7 | 2 / 0 | 2.4 (median 0.2) | 0.8 | 31.9 | 0.01 | 40G, 39G |
| Immich Postgres | sas | 0.5 / 0.1 | 1 / 0 | 3.6 | 0.3 | 28.0 | 0.01 | 20G, 11G |
| Prometheus | pve | 0.4 / 0.0 | 2 / 0 | 2.2 | | 61.8 | 0.00 | 433G, 202G |
| etcd, k8s-master `vm-200-disk-1` | pve | 0.1 / 0.1 | 0 | 19.4 | ~0 | 40.4 | 0.00 | 64G |

Pool totals over 28 days: `pve` thin pool 136 read IOPS, 334 GB/day read, 639
GB/day write. `sas` thin pool 96 read IOPS, 200 GB/day read, 179 GB/day write.

Notes on the bursty rows:

- **Postgres** reads follow the primary role. The primary reads 85 to 185
  GB/day and the replica about 2 GB/day, and the roles swapped several times in
  the window. Treat the two pods as one workload: **64 read IOPS, about 143
  GB/day read, 62 GB/day written**.
- **k8s-node3** has a median day of 16 GB. The 28d average comes from a burst
  on 2026-12-22 to 12-24: 288, 1,443 and 202 GB, at about 59 MB/s. The
  in-guest `sda` counter confirms it. I could not tie it to a pod: there is no
  cAdvisor fs-read metric. `immich-api`, `trivy-server-0` and
  `langfuse-worker` were scheduled on node3 at the time.
- **`/srv/nfs`** has a median of 16 GB/day, with burst days of 256 and 340 GB.
  The September plan traced these to Immich's nightly integrity check.
- **ClickHouse** bursts reach 79 to 208 GB/day. The clickhouse-backup pods
  `snap-run1b` and `snap-run1c` were running during this check, and a full
  backup reads the whole 67 GB.

## 2. Is the read load cacheable?

| Workload | Evidence | Verdict |
|---|---|---|
| Postgres | Buffer hit ratio **99.0%** over 7d: 84 block reads/s against 8,376 hits/s on the primary. 84 x 8 KB = 58 GB/day, about the same as the LV's 54 to 65 GB/day, so the guest page cache adds almost nothing. Misses by database over 7d: **dawarich 48 blocks/s**, wrongmove 22, technitium 5. In the 5-hour sample on today's primary, `dawarich.points` took 1.45M of the heap block reads, about 80 blocks/s. `shared_buffers` is 3 GB and the pod limit is 7 GiB, so the hot table does not fit. The table is 6.6 GB, up from 2.66 GB in September. | **Cacheable or fixable in the app.** The September plan, section 6, gives the app-side fix: archive `raw_data`, finish geocoding, `pg_repack`. Or give each instance about 6 GiB more memory, which is an estimate. Either removes most Postgres reads at no cost and no wear. |
| devvm | Reads cause 65% of its disk wait: 0.64 s/s of 0.98 s/s, at 22.5 ms per read. Page cache averages 15.6 GB and drops to 3.8 GB at the low; MemAvailable averages 20 GB and drops to 4.2 GB. In the 2026-12-17 dm-cache test, a 32 GiB cache gave an 83% read hit rate. | **Mostly cacheable with about 32 GB more RAM**, but the host has none to give. Running VMs are allocated 264 of 267 GiB, including the new 16 GiB VM 301. The other option is NVMe, because the devvm writes 95 to 200 GB/day. The writethrough cache on the EVO cost 51 GB/day of wear and was removed on 2026-12-21. |
| `/srv/nfs` | nfsd served 130 GB/day to clients over 7d; the LV read 55 GB/day, so the host page cache absorbs about 58% of bytes. Host page cache averages 23 GB. Most reads come from nightly media checks. | **Stay on HDD.** It is mostly large sequential reads, and 4 TB does not fit. |
| ClickHouse | 6 GiB limit for 67 GB of data. Reads come from merges and backups, and the volume writes 47 GB/day. | Cold and bursty. NVMe, or schedule backups away from working hours. |
| MySQL | 1.9 InnoDB disk reads/s against 472 read requests/s, so 99.6% hits. Data is 3.6 GB nextcloud. | **Already cached.** Nothing to gain. |
| Node roots | Not memory-starved: node3 MemAvailable stays at 16 to 20 GB through its burst. Reads come in one-off bursts. | Cold one-off reads. Writes rule them out of the EVO. |
| etcd, Prometheus | Close to zero reads. | Not read workloads. |

## 3. Where each candidate fits

### The 850 EVO now, at no cost

Budget check. SMART reads 44.47 TB written, so 105.5 TB of the 150 TBW rating
remain. The 10-year line is therefore 28.9 GB/day. The drive's measured writes
on 2026-12-22 to 12-26 were 7.5 to 11.6 GB/day, about 9 on average, which
leaves about 20 GB/day. I plan against the 16 GB/day figure from the brief to
keep margin. Free space is 381G, or 637G after deleting the stray
`vm-9000-disk-0`.

| Volume | Writes GB/day added | Provisioned GB | Read latency today | Gain | Condition |
|---|---|---|---|---|---|
| docker-registry, VM 220 | 8.0 to 9.3 | 150 | 34.8 ms | faster image pulls on pod start and rollout | none: the data is a re-pullable cache and every node falls back to the real registry |
| Forgejo data | 0.9 | 50 | 27.3 ms | git and web reads | the drive has no mirror, so first prove a full restore, as done for HA Sofia (#17508). Needs an encrypted SSD StorageClass; only the unencrypted `proxmox-lvm-ssd` exists |
| Mailserver data | 0.8 | 10 | 64.7 ms | IMAP reads | same as Forgejo |
| Nextcloud data PVC | 0.0 | 29 | 63.9 ms | small | encrypted class needed |
| Paperless data | 2.4 avg, 0.2 median | 40 | 31.9 ms | small, bursty | encrypted class needed |
| **Total** | **about 12 to 13** | **279** | | | fits 16 GB/day and 381G |

Loki fits in place of the registry, not in addition to it: 100G, 7 to 16 GB/day,
78.7 ms reads. Its log data can be lost without much harm.

This takes about 4 read IOPS off the HDDs: about 3% of `sdc`'s 136. It does
not change devvm stalls or `sdc` queueing. It cuts read latency for these apps
from 27 to 65 ms to the EVO's measured 0.2 to 1.1 ms, which is an estimate for
these volumes because none has run there.

Not proposed for the EVO:

- **Renovate caches.** They are the best read:write fit, but Viktor moved them
  off the EVO on 2026-12-12 to save wear, see memory #20412, and nobody waits on a
  batch job.
- **Host swap.** 3.7 read IOPS, but a swap move hides memory pressure; it does
  not fix it.
- **Thin-pool metadata.** Rejected in September: `pvmove` cannot cross VGs.

### New NVMe tier

Postgres, after the dawarich fix, if reads stay high. The devvm. ClickHouse.
The node roots. Loki, if it does not take the EVO slot. Together they write
510 to 620 GB/day: the devvm is 95 GB/day over 7d and 200 over 28d. That is
185 to 225 TB a year, about 3 to 4% a year of the ~6 PB rating the November
doc gives for a 4 TB P4510.

### Stay on HDD

`/srv/nfs` media, Windows VMs 300 and 301, backups, Garage and the renovate
caches. MySQL is already cached. etcd and Prometheus barely read.

## Observed during the check, not touched

At about 22:30 UTC, k8s-node4 was `NotReady,SchedulingDisabled` and CNPG
showed `pg-cluster-v18` "Switchover in progress", with v18-1 now primary.
ClickHouse backup pods were running in `claude-sessions`.
