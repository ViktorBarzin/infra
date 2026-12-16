# devvm on the 850 EVO SSD: would it fix the slowness, and what would T3 do to the drive (2026-12-16)

Read-only research. No host, VM, cluster or repo state changed. Metrics are Prometheus via `homelab metrics query` at about 14:00 UTC on 2026-12-16. Host facts are from `ssh root@192.168.1.127` (`vgs`, `lvs`, `qm config 102`, `smartctl -a -d megaraid,4 /dev/sdb`).

## Answer

| Question | Answer |
|---|---|
| Would it fix the slowness? | **Yes for the IO-stall class**, which is today's felt slowness: cold 4K random reads at 22 ms each. The SSD answers in 0.23 ms and is 99.7% idle. It does not fix CPU steal on the 93%-busy host or network-bound tool time. |
| Would T3 wear out the SSD? | **Yes, if the whole devvm moves.** devvm writes 106 GB/day (7d) to 194 GB/day (30d). The drive has 105.8 TB of rated writes left, so that is **1.4-2.6 years**. T3 is about 60% of the writes. |
| Recommendation | **Option C**: a 32-60 GiB writethrough dm-cache on the SSD for the devvm root LV, with T3's `userdata` on an uncached HDD volume. Expected 20-40 GB/day to the SSD, **6-11 years** to rated TBW. All data stays on the RAID1 HDD. |

## 1. The SSD today

| Item | Value | Source |
|---|---|---|
| Drive | Samsung SSD 850 EVO 1TB, S/N S2RFNX0J411986X, firmware EMT02B6Q | `smartctl -a -d megaraid,4 /dev/sdb` |
| Redundancy | **None.** Single-drive RAID-0 VD behind the PERC H730 (megaraid,4). TRIM does not reach it. No power-loss protection. | memories #13091, #13236; `pvs` shows `/dev/sdb` alone in VG `ssd` |
| VG `ssd` free | **381 GB of 931 GB** | `vgs` |
| Total_LBAs_Written | 86,254,220,934 x 512 B = **44.16 TB** | smartctl; `smart_logical_written_bytes_total{bay="4"}` = 44,161,954,089,984 |
| Rated endurance | **150 TBW**, 5-year limited warranty, so **29.4% used, 105.8 TB left** | [Samsung SSD 850 EVO Data Sheet Rev 3.1, May 2016](https://docs.rs-online.com/e9a1/0900766b814fc33b.pdf), "500GB/1TB: 150TBW" |
| Wear_Leveling_Count | normalized 97, raw 63 P/E cycles. 63 cycles x 1 TB / 44.16 TB host = lifetime write amplification **1.43** | smartctl |
| Power_On_Hours | 21,853 h = 2.49 years. 6,421 power cycles, 733 unclean | smartctl |
| Errors | 0 reallocated, 0 uncorrectable, 0 CRC, 0 reserved blocks used | smartctl |
| Rated speed (1TB) | 4K random read 10,000 IOPS at QD1, 98,000 at QD32. Random write 40,000 at QD1, 90,000 at QD32 | datasheet above |

What lives on it:

| LV | Size | Writes GB/day (7d) | What |
|---|---|---|---|
| `vm-103-disk-0` (dm-11) | 64G | 14.2, **6.6 over the last 2 days** | HA Sofia VM disk (write cut landed 2026-12-12, #20379) |
| `vm-9999-pvc-76291f8b...` (dm-9) | 30G | 1.4, 0 over the last 2 days | android-emulator-sdk cache PVC |
| `nfs-ssd-data` (dm-0) | 200G | 0.01 | `/srv/nfs-ssd`, Immich ML |
| `vm-9000-disk-0` | 256G | 0 | stray disk of the stopped TrueNAS VM 9000. Deleting it would free 256G |

How busy: query `rate(node_disk_*{instance="pve-node-r730",device="sdb"}[7d])` and `quantile_over_time(0.99, rate(...[5m])[7d:5m])`.

| Metric | 7d avg | p99 of 5-min |
|---|---|---|
| util | 0.25% | 3.4% |
| reads/s | 12.2 | 303 |
| writes/s | 11.8 | 34 |
| read await | 0.23 ms | |
| write await | 0.17 ms (PERC cache) | |
| writes GB/day | 17.1 (7d), 23.3 (30d), **6.4 (last 3d)** | 30d daily p50 22.8, p90 32.9, max 37.9 |

SMART bytes and `node_disk_written_bytes_total{device="sdb"}` agree within 1% (17.11 vs 17.29 GB/day), so host counters are a valid proxy for TBW.

## 2. Does devvm fit

| Item | Value | Source |
|---|---|---|
| `scsi0` | `local-lvm:vm-102-disk-0, size=328G, iothread=1, discard=on, iops_rd=400, iops_rd_max=800, mbps_rd=60, mbps_wr=60` | `qm config 102` |
| Thin LV allocated | 87.84% of 328 GiB = **288 GiB** | `lvs` |
| Guest | one ext4 root LV (`ubuntu-vg/ubuntu-lv`, 321G, 243G used, 65G free), VG 0 free. Swap is a 14G `/swapfile` on root, 2.6G used | `lsblk`, `df`, `vgs`, `swapon` |
| Fit as a whole disk | VG `ssd` is plain LVM (thick), so it needs the full 328 GiB. **It fits, leaving 53 GiB free**, or 309 GiB after deleting `vm-9000-disk-0` | |

## 3. devvm write volume

Total from host LV `dm-319` (= `pve/vm-102-disk-0`), which matches guest `sda` within 0.01%. `pve_disk_write_bytes_total{id="qemu/102"}` has no series.

| Window | avg GB/day | p50 day | p90 day | max day |
|---|---|---|---|---|
| 7d | **105.7** | 99.5 | 143.0 | 156.0 |
| 30d | **193.9** | 132.5 | 536.0 | 679.6 |

Query: `quantile_over_time(q, increase(node_disk_written_bytes_total{instance="pve-node-r730",device="dm-319"}[1d])[7d:1d])`.
The 30d tail is the realestate test Postgres in docker, 2026-11-30 to 12-07 (docker.slice 345-473 GB/day). It moved to tmpfs on 12-05 (#20273).

Split by cgroup, `increase(cgroup_io_written_bytes_total{instance="devvm",live="1"}[7d])/7`. The cgroup tree is hierarchical. `(departed)` series are unreliable and left out (`docker.slice/(departed)` shows 121 GB/day, more than the total).

| cgroup | GB/day 7d | GB/day 30d | Note |
|---|---|---|---|
| total (`/`) | 105.7 | 193.9 | |
| `t3-serve@wizard` | **63.2** | 57.3 | 7d daily p50 43.6, p90 86.1, max 101.1 |
| of which the T3 server process itself | **~34** | | 25.64 GB in 18.3 h from `/proc/<t3 pid>/task/*/io`. It is the WAL-mode `statev2.sqlite` (3.5 GB) |
| of which agent children (claude, builds, MCP) | ~29 | | the rest of the cgroup |
| other `system.slice` | 14.8 | 26.2 | t3-migrate-idle 1.0, t3-backup-state 0.7, agent-update 1.7, containerd 3.0 |
| `docker.slice` | 7.8 | 75.7 | 30d includes the realestate Postgres |
| `user.slice` (all users) | 6.4 | 7.0 | emo 3.5, wizard 2.5, ancamilea 0.4 |
| `systemd-journald` | 0.17 | | journald is volatile |
| swap out | ~1.4 | | 4.2 pages/s x 4 KiB, `rate(node_vmstat_pswpout{instance="devvm"}[7d])` |
| root-cgroup remainder (ext4 jbd2) | ~13.5 | ~27 | total minus the three slices |

A 3-minute `/proc/*/io` sample at 13:55 UTC, a calm window with no builds: T3 server 651 KB/s (69%), claude CLIs 230 KB/s, jbd2 55 KB/s, everything else under 10 KB/s.

**T3's SQLite is already tuned.** T3 0.1.16 sets `journal_mode=WAL`, `synchronous=NORMAL` and `wal_autocheckpoint=10000`, and `T3CODE_PROVIDER_COMMIT_BATCHING` defaults to true (`strings ~/.t3/runtime/versions/0.1.16/t3`). The June note of `synchronous=FULL` (#6892) is out of date. No supported setting is left to reduce the 34 GB/day.

### Years to rated TBW

Formula: 105.8 TB / ((devvm GB/day x allowance + 6.4 GB/day current SSD load) x 365).
TBW counts host bytes, so 1.0x is the rating. The 1.5x column allows for small sync writes on a drive with no TRIM. The drive's lifetime average is 1.43.

| Scenario | devvm GB/day on SSD | Years at 1.0x | Years at 1.5x |
|---|---|---|---|
| Nothing moves | 0 | 45 | 45 |
| A. Whole devvm, 7d average | 105.7 | **2.6** | 1.8 |
| A. Whole devvm, 30d average | 193.9 | **1.4** | 1.0 |
| B. Root on SSD, T3 state, docker, swap on HDD | ~59 | 4.4 | 3.0 |
| C. Writethrough cache, T3 state uncached, expected | 20-40 | **6.2-11** | 4.4-8 |
| C. Same, upper bound (every write a cache hit) | ~72 | 3.7 | 2.5 |
| F. Toolchains and caches only, est. | ~5 | 25 | 21 |

The existing `DiskSSDWearPace` alert fires when the 7-day pace would use up what is left within 10 years. That line is now **29.0 GB/day for the drive, which leaves about 22.6 GB/day for devvm**. Options A and B would fire it within a week.

## 4. Would it fix the slowness

Today's stall (12:55-13:35 UTC): io PSI full peaked at **0.90** while devvm read only up to 138 reads/s at **22.1 ms** average await. sdc ran 155 r/s and 284 w/s at 21.7 ms read await and only 40% util, so the spindle was seek-bound, not out of bandwidth. Swap-in averaged 24 pages/s.

| devvm need (guest `sda`, 5-min rates) | 7d | 30d | SSD capacity |
|---|---|---|---|
| read IOPS p50 / p90 / p99 / max | 5.9 / 91 / **365** / 473 | p99 378, max 484 | 10,000 at QD1; the SSD's own p99 load is 303 |
| write IOPS avg / p99 / max | 42 / 213 / 612 | | 40,000 at QD1 |
| read MB/s p99 | 5.3 | | 540 |
| write MB/s p99 | 9.4 | | 520 |
| read await | 17.1 ms on sdc | | 0.23 ms on sdb (7d avg) |
| io PSI full p50 / p90 / p99 | 0.009 / 0.15 / **0.76**; 4.9 h above 0.5 in 7d | | |

At devvm's p99 of 365 reads/s and 0.23 ms each, the SSD would be about 8% busy. On sdc the same reads cost 365 x 17 ms = 6.2 s of wait per second, so they queue.

What stays slow after any move:

| Item | Why |
|---|---|
| CPU steal | The host is 93% busy (one E5-2699 v4, 44 threads); devvm steal was 21-26% on 2026-12-11 (#20273, #20289) |
| Network-bound tool time | 51 of 91.5 h of Bash time in a week was cluster or network commands; local file and git work was 2.5 h (#17655) |
| `iops_rd=400/800, mbps_rd=60` on `scsi0` | Set by `scripts/apply-mbps-caps.sh`. It clips a whole-disk move at 400 reads/s. A new cache disk would not carry it |
| Cache misses (option C) | First touch of cold data and long sequential scans still go to sdc |
| T3's own SQLite reads (options B, C) | The T3 server process reads 3.25 GB per 18 h, 15% of its cgroup's 21.3 GB; the other 85% is agent children. Those 15% stay on HDD |
| Other tenants of sdc | etcd, node roots and PVCs stay on sdc. devvm leaving takes 37 of sdc's 112 reads/s (33%), which helps them |

Zero-wear alternative: more devvm RAM. 92% of devvm reads were re-reads of evicted pages (`docs/research/2026-12-12-r730-disk-wear.md` item 15). The host has 33G available and already swaps 2.3G to sdc plus zram, so it needs host RAM first.

## 5. Options to protect the SSD from T3

| Option | SSD GB/day | Saved vs whole move (7d) | Felt gain | Cost and risk |
|---|---|---|---|---|
| A. Move the whole disk (`qm disk move 102 scsi0 ssd`) | 106-194 | 0 | All reads fast | 1.4-2.6 years of life. User data on an unmirrored drive, against the `storage.md` rule "never a database, never user data". The 2026-12-12 decision (#20448) declined this |
| B. Root on SSD, plus a second HDD disk for `~/.t3`, `/var/lib/docker`, containerd, `/swapfile`, `/var/backups/t3-state` | ~59 | ~47 | Reads fast except T3's SQLite | 4.4 years. Still user data on one SSD. Several fstab and service moves, T3 downtime |
| **C. Guest dm-cache writethrough, 32-60 GiB cachepool on a new SSD disk, over the root LV. T3 `userdata` on a new uncached HDD LV** | 20-40 est.; 72 bound | 66-86 | Hot reads at SSD speed, including MCP and claude start-up and repos | Free, uses 32-64G of the 381G. Attach 1.8 s online, detach 1.2 s (measured on this stack, `2026-09-12-lvmcache-for-devvm.md`). The SSD holds only copies. If the SSD dies, the root LV returns I/O errors until a rescue-boot repair: uptime lost, not data. Moving `userdata` needs a short T3 stop per user |
| F. SSD disk only for toolchains and caches (`~/.cache`, `~/.npm`, `~/.bun`, `~/.local`) | ~5 est. | ~100 | MCP and CLI start-up only; repos and swap stay slow | Free. Caches only, so the storage rule is met. Covers part of today's readers |
| Proxmox `mbps_wr` / `iops_wr` on the SSD disk | no daily cap | 0 | Makes writes slower | A rate limit, not a byte budget: 2 MB/s still allows 173 GB/day and would throttle builds (write p99 9.4 MB/s). Not a wear control |
| T3 SQLite settings | 0 | 0 | none | Already WAL + NORMAL + commit batching (section 3). Any further cut needs a T3 code change |
| Wear alert | 0 | 0 | none | `DiskSSDWearPace` and `SSDHighWriteRate` exist (`prometheus_chart_values.tpl` lines 1763, 2120). A per-volume rule on the cache LV's dm device at 20 GB/day would name devvm directly |

### Recommendation: C

C is the only option that gets most of the read gain, keeps every byte of user data on the RAID1 HDD, and keeps T3's 34 GB/day SQLite stream off the flash.
In writethrough mode SSD writes equal the cache write-hit rate times the writes (measured, #13090), and a smaller cache writes less. So start at 32 GiB and watch `node_disk_written_bytes_total` for the cache LV for 7 days. Grow the cache only while devvm stays under 22.6 GB/day.
Pair it with `noatime,commit=60` on the root mount (disk-wear doc item 3, est. 8-20 GB/day fewer writes), because ext4 journal blocks are hot and would count as cache hits.
The `storage.md` rule needs a one-line amendment to allow a writethrough cache.

## 6. Purchases (none recommended)

None of the options above needs money. A mirror for the SSD would remove the single-drive risk. The 2026-11-12 estimates, not re-checked today: 2x 1.92 TB SATA SSD for $500-800, or 2x used 4 TB U.2 NVMe (P4510) with adapters for $650-880 (`docs/research/2026-11-12-ssd-upgrade-cost-benefit.md`). One LFF bay is free. **Needs Viktor's approval before any spend.**
