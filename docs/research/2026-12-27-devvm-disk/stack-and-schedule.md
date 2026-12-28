# Devvm disk stack settings and scheduled jobs, 2026-12-27

## Question

Which settings between the devvm's processes and the R730's `sdc` spindle pair, and which scheduled jobs on the devvm and the Proxmox host, add or waste disk operations? What should change, ranked by operations saved or latency gained?

This file is read-only research. Nothing was changed. Every number is marked **(M)** measured or **(E)** estimated. Times are UTC unless marked EET (host clock, UTC+2).

## Answer in short

1. **The two weekly fstrim runs are the biggest scheduled waste.** `sdc` does not support discard (`discard_max_bytes=0`), so a trim only returns thin-pool chunks.
   - **Guest fstrim** (Mon 01:38). On 2026-12-21 it discarded 69 GB in about 25 min. The discards hit the 60 MB/s `mbps_wr` throttle and held devvm PSI full at 74-86% (M). The LV refilled to 98.6% within 6 days (M).
   - **Host fstrim** (Sun 22:17). Tonight it ran 22:17-23:04 and trimmed 484 GiB on `nfs-data`. Thin-pool metadata writes rose to 200-300/s (M). The devvm LV's reads took 15-37 ms longer than `sdc`'s own reads during the run (M). This is part of tonight's spike.
2. **Swap and page cache churn are the main settings-level waste.** zswap is off. The 14 GB swap file sits on the same HDD. File-page refaults run at 561 pages/s (M).
3. **Hourly jobs that walk the disk in the daytime:** `systemd-tmpfiles-clean` and `t3-provision-users`. `t3-provision-users` is started by playbook applies 4-5 times a day.
4. **New tonight:** the first `plocate` index run starts at 01:30, 8 min before the guest fstrim. It is capped at 100 reads/s, and the walk has no node_modules prune.
5. **Settings to keep as they are:** IO scheduler, queue depth, readahead, ext4 options, aio mode, cache mode, the throttle caps and iocost. Each has a measured or reasoned effect near zero, below.

## Method

All commands were read-only. Scratch scripts are in `/var/tmp/devvm-disk-analysis/scripts/`.

- Memory recall: `homelab memory recall "devvm disk io scheduler timers"`, `"devvm cleanup backup timer io"`, and the listed ids.
- Guest block layer: `cat /sys/block/{sda,sdb,dm-0}/queue/{scheduler,nr_requests,read_ahead_kb,wbt_lat_usec,...}`, `/sys/block/sda/device/queue_depth`, `blockdev --getra`.
- ext4: `/proc/mounts`, `/proc/fs/ext4/{dm-0,sdb}/options`, `tune2fs -l`, `dumpe2fs -h`, `df -i`, partition start in `/sys/block/sda/sda3/start`, `pvs -o pe_start`.
- VM: `/proc/sys/vm/*`, `/proc/swaps`, `/sys/module/zswap/parameters/*`, THP, MGLRU, `/proc/vmstat`, `/proc/meminfo`, slabinfo, cgroup `memory.{current,low,events,stat}`, `io.cost.{qos,model}`.
- Host (`ssh root@192.168.1.127`): `qm config 102`, `qm monitor 102 <<< 'info block'`, `/proc/<kvm pid>/fdinfo` for the O_DIRECT flag, `lvs` (chunk, zero, discards), `/sys/block/{sdc,dm-227}/queue/*`, `systemctl list-timers`, `journalctl -u fstrim -u nightly-chain`, `/etc/cron.d`, `/etc/pve/jobs.cfg`, `/usr/local/bin/apply-mbps-caps.sh`.
- Clock: `systemctl list-timers --all`, `systemctl show` per unit (calendar, last run duration, IO properties), each user's `systemctl --user -M <user>@ list-timers`, `/etc/crontab`, `/etc/cron.*`, `/var/spool/cron/crontabs`.
- Metrics (`homelab metrics query ... --json`, helpers `q.py` and `hourprofile.py`):
  - Per unit: `increase(cgroup_io_{read,write}_ios_total{job="devvm",cgroup=~"system.slice/<unit>.service"}[7d])`.
  - Disk ops and latency: `rate(node_disk_{reads,writes}_completed_total)` and `rate(node_disk_read_time_seconds_total)/rate(node_disk_reads_completed_total)` for job devvm (sda, sdb, dm-0) and job proxmox-host (sdc, dm-227 = vm-102-disk-0, dm-6 = pve-data_tmeta, dm-39 = nfs-data).
  - Stall time: `rate(node_pressure_io_stalled_seconds_total{job="devvm"})`.
  - Discards: `node_disk_discards_completed_total`, `node_disk_discarded_sectors_total`.
  - Swap: `node_vmstat_pswp{in,out}`.
- A 10 s `/proc/diskstats` sample at 23:28.

Caveats:
- `cgroup-io-export` samples every 30 s. A job shorter than that, or whose cgroup is gone before a sample, lands in `system.slice/(departed)`: 4.27M reads over 7 days that cannot be given to a unit.
- Host dm numbers changed at the host reboot on 2026-12-26. Host per-LV history before then is joined through `node_disk_device_mapper_info` or not used.

## Corrections to remembered facts

| Memory | Says | Now (M) |
|---|---|---|
| #16853, #12883 | PVE-side `devvm-home-backup` rsync stat-walks /home nightly; weekly vzdump of VM 102 | `devvm-home-backup.timer` and `vzdump-vms.timer` are both `disabled` on the host. nightly-chain dropped devvm-home on 2026-11-12. `/etc/pve/jobs.cfg` and `vzdump.cron` have no jobs. The only host step that touches the devvm is `t3-state-pull`, 34 s on 2026-12-27 |
| #19467 | no updatedb; t3-backup-state daily | `plocate` was installed 2026-12-27 19:33 (a577761ab), first run tonight. `t3-backup-state` is weekly, Sun 03:30, 7 min |
| brief | VM config lives in Terraform `stacks/devvm` | The live VM 102 is not managed by `stacks/devvm`; that stack only creates drills and the future replacement through `modules/proxmox-devvm`. Live disk options are rewritten **every hour** by the host's `scripts/apply-mbps-caps.sh` (TARGETS `102:scsi0:60:60`, EXTRA_OPTS `[102]`). A `qm set` alone is reverted within the hour |

## Settings

### Block layer and QEMU

| Setting | Current (M) | Recommended | Why | Effect |
|---|---|---|---|---|
| Guest IO scheduler, sda and sdb | `none` | keep `none` | The guest queue rarely holds requests. sda in-flight average is p50 0.4, p95 8, p99 17 over 7 days (M), against a device depth of 128 (M). Requests go straight to QEMU, and the host's mq-deadline on sdc orders them. A guest scheduler only reorders requests that wait in the guest. BFQ measured 2.5x worse on reads (#12921). iocost works with `none` | mq-deadline: about 0 ops/s (E). BFQ: worse (M, #12921) |
| nr_requests / device queue_depth | 256 / 128 on sda and sdb (M) | keep | Never reached (p99 in-flight 17) | 0 (E) |
| Readahead | 128 KiB on sda, dm-0 and sdb (`--getra` 256) (M). Host sdc 512 KiB, which does not apply because QEMU uses O_DIRECT | keep 128 KiB | Average guest read is 21.7 KiB over 7 days (M), so most reads are small and random. More readahead makes each random mmap fault read more, on a page cache already evicting 561 pages/s. On an HDD a 128 KiB transfer costs about 1 ms against an 8+ ms seek | Raising it: no op saving for random reads, more cache churn (E) |
| Guest max IO size vs host | guest sda `max_sectors_kb=1280`; host dm-227 and sdc 256 KiB, 64 segments (M) | keep | The host splits big guest requests anyway. The QEMU read throttle counts guest requests, so this only affects accounting | 0 (E) |
| writeback throttling (wbt) | sda 0 (turned off by iocost), sdb 75 ms (M) | keep | iocost's write latency target (200 ms) takes wbt's place on sda | 0 |
| QEMU aio | `threads` on both disks (M) | keep | aio mode changes CPU and microseconds, not operations. The device latency is 10-40 ms. `threads` also keeps online moves to thick LVM possible (#22853) | <1 ms latency (E) |
| QEMU cache mode | Proxmox default `none`. HMP `info block` prints "writeback" for the throttle node, but the kvm fds for dm-227 and dm-228 carry O_DIRECT (`flags 02140002`) (M) | keep `none` | The PERC H730 write-back cache with BBU makes flushes cheap (w_await 0.05-0.2 ms, #6954). Host page cache on top would cache the same data twice | 0 |
| detect_zeroes | `unmap` (from discard=on) (M) | keep | Zero writes become discards that unmap thin chunks. Small; see discard | small (E) |
| QEMU caps scsi0 | iops_rd 400 (burst 800 for 30 s), mbps_rd/wr 60 (M) | keep | Over 7 days at 5-min level: reads p95 176, p99 311, max 463 r/s; bytes max 22 MB/s read, 23 MB/s write, p99 8 and 14.5 MB/s (M). Tonight guest sda read await equals host LV read await within 1-4 ms (for example 33.4 vs 33.8 ms at 21:00) (M), so the throttle adds no measurable wait. The spindle gives about 227 random reads/s, so 400 is above what it can deliver. **The one time the caps do hurt is fstrim**: discards count against `mbps_wr` (#20948), and the 2026-12-21 trim ran pinned at 49-61 MB/s (M) | none needed. Fix fstrim instead |
| QEMU caps scsi2 (T3 data) | mbps 60/60, no IOPS cap (M) | keep | sdb averages 15 ops/s (M) | 0 |
| Thin pool chunk | 64 KiB, zeroing on, discards passdown (M). No snapshots of vm-102-disk-0 exist, so no copy-on-write (M) | keep. A pool rebuild is not feasible | The thin layer splits every IO at 64 KiB chunk edges. Host LV ops over guest sda ops over 1 day: **writes 1.96x** (66 KiB guest average to 34 KiB host), reads 1.19x (M). Partition and PV start are 64 KiB aligned (sda3 at sector 4198400, PE start 2048), so this is not misalignment. sdc merges some split pieces back; how many was not measured. Zeroing adds one 64 KiB write when a chunk freed by a trim is written again partially | 1.96x write and 1.19x read op split at the LV (M). Reprovisioning after a trim: about 1.6 ops/s weekly average (E: about 1M chunks a week) |
| Guest fstrim | weekly, Mon 00:00 plus a fixed random delay, so 01:38. Mount option `nodiscard` (M) | **disable, or monthly at 05:30** | See "Discard", below | 25 min a week of write-throttle saturation, PSI full 74-86% (M) |
| iocost | `8:0 enable=1 ctrl=user rpct=95 rlat=100ms wpct=95 wlat=200ms min=50`, auto model rrandiops 370 (M) | keep | It works only while the guest is the bottleneck. When other VMs fill sdc, the latency target is missed and vrate sits at the 50% floor (#23099). Tonight guest read await followed host sdc read await closely (M), so most of tonight's latency was queueing on the host, outside iocost's reach | Inside the guest it decides who waits; it does not cut ops |

### ext4

| Setting | Current (M) | Recommended | Why | Effect |
|---|---|---|---|---|
| Root mount | `relatime,lazytime,commit=60`, data=ordered, barrier, journal 256 MiB, no fast_commit, no stride (M) | keep | relatime is needed: devvm-cleanup ages caches by access time. lazytime holds the updates in RAM for up to 12 h (`dirtytime_expire_seconds 43200`) | After commit=60 landed on 2026-12-17, writes unattributed to any cgroup (jbd2 and others, at dm-0) went 41.3 to 40.0 w/s (M). sda writes after merging went 42 to 27 w/s (M), but T3 moved to sdb the same day, so most of that drop is the move |
| barrier | on | keep on | Flushes cost about 0.1 ms on the BBU cache (#6954). Turning barriers off saves nothing and risks the journal | 0 |
| fast_commit | off | do not change now | It would cut journal blocks per fsync for sqlite and git. It is set with tune2fs while unmounted, so it needs a reboot. Fixes in it still arrive in kernel updates. The fsync rate was not measured | unknown (E) |
| stride / stripe_width | unset | optional test: `stride=16,stripe_width=16` to match the 64 KiB chunks | mballoc would align allocations of 64 KiB and more to chunk edges, which cuts some splits on new files. It does not help small rewrites in place | small, unmeasured (E) |
| sdb (T3 data) | `noatime`, commit 5 (M) | keep | SQLite fsyncs on every commit, so the commit interval barely matters | 0 |

### Memory and swap

| Setting | Current (M) | Recommended | Why | Effect |
|---|---|---|---|---|
| zswap | off (`enabled=N`, lzo, zbud). The kernel has zsmalloc and MGLRU (M) | **on: zstd or lz4, zsmalloc, max_pool_percent 20** | Swap is a 14 GB file on the same HDD, 5.4 GB used (M). Swap-in averaged 8.2 pages/s over 7 days, p99 231, max 1,880 pages/s (M); with `page-cluster=3` the p99 is about 30-230 reads/s. zswap serves recent swap-ins from compressed RAM and writes to disk only when the pool is full | Swap reads: about 1-4 ops/s average saved and p99 bursts removed. Swap writes: about 3-6 ops/s (E) |
| vm.swappiness | 10 (99-devvm-swappiness.conf) (M) | revisit only after zswap is on | The kernel evicts file pages almost only: file refaults 561 pages/s against anon swap-ins 3.3 pages/s since boot, 40 h (M). Many idle agent processes hold cold anon memory. With zswap on, a higher swappiness compresses that memory and leaves room for the page cache | unknown until zswap is on (E) |
| vm.vfs_cache_pressure | 100 (M) | 50 | Inode and dentry misses on an HDD are seeks. ext4_inode_cache holds 1.85M objects (2.2 GB) and dentries 2.6M (0.5 GB) (M), out of 5.5M inodes in use. Metadata walks (git status in worktrees, tmpfiles, plocate) would hit the cache more | small, mostly at the hourly walks (E) |
| Memory floors | user.slice MemoryLow 17G, system.slice 7G, each user slice 8G, the T3 floors. RAM is 31.3 GiB, anon 12.9 GB, shmem 2.8 GB (M) | for the memory owner: size the floors below what reclaim can honour | user.slice `memory.events low` = 4,797,857 in 40 h (M): reclaim went below the floor all the time. When floors add up close to RAM, the kernel falls back to protected pages (#20948), so the floors add scanning and protect little | unknown (E) |
| vm.dirty_* | ratio 20, background 10, expire 30 s, writeback 5 s (M) | keep | Since boot 95.3% of dirtied pages were written anyway (nr_dirtied 89.1M, nr_written 84.9M) (M), so a longer expire saves little. The k8s-node5 canary of writeback 500 to 3000 was inconclusive (docs/research/2026-12-27-r730-iops/README.md) | <5% of data writes (E) |
| THP | enabled madvise, defrag madvise (M) | `defer+madvise`, as on the host (#19497) | 141,944 compaction stalls in 40 h (M). This costs CPU stalls, not disk ops | 0 disk ops |
| zram | not loaded (module available) | not needed with zswap | | |

### Discard

| Item | Measured (M) |
|---|---|
| sdc discard support | `discard_max_bytes=0`. Discards stop at the thin pool and only unmap chunks |
| Guest fstrim on 2026-12-14 | 286k discards, 88.9 GB |
| Guest fstrim on 2026-12-21 | 01:45-02:15: 322k discards, 69 GB, 41-61 MB/s, which is the `mbps_wr=60` throttle. Guest PSI full 74-86% for the whole run, while sdc was 2-8% busy for half of it. sdc was idle, so the stall came from the throttle and fstrim's own wait |
| Thin LV fill | vm-102-disk-0 is 98.58% allocated (323 GB) while the guest filesystem uses 261 GB. The LV refilled in 6 days. Its size caps it at 328 GB. Pool `data` is 10.54 TiB at 79.43%, about 2.17 TiB free |
| Tonight's guest trim, 2026-12-28 01:38 | The devvm rebooted on 2026-12-26 and ext4 forgets trimmed groups at mount, so this run trims all free space: about 60 GB, about 17-25 min at the throttle (E). It starts 8 min after the first plocate run |
| Host fstrim, Sun 22:17 UTC (Mon 00:17 EET) | Tonight 22:17:50-23:03:42: `/srv/nfs` 484.2 GiB on pve/nfs-data, a full trim after the 2026-12-26 host reboot. data_tmeta (dm-6) writes 210-300/s against 13-24 before. sdc busy 77-81% against about 55% before. Devvm LV read await against sdc read await: 34.3 vs 9.8 ms at 22:30, 71.8 vs 45.3 at 22:45, 59.9 vs 32.2 at 23:00. Before the run the gap was 0-1 ms, for example 33.8 vs 33.6 at 21:00. Thin metadata work delays the devvm's reads |

## The clock

### Devvm system timers (M unless marked)

Read and write ops are 7-day totals from cgroup_io, root LV only. The devvm root LV did 33.16M reads and 58.47M writes in those 7 days (54.8 r/s, 96.7 w/s at dm-0). Busy hours, from the profile below: 09-10 and 13-16, plus 00-01 when the host backups run.

| Unit | When | Last run took | Reads 7d | Writes 7d | Busy-hour overlap | Note |
|---|---|---|---|---|---|---|
| t3-provision-users | daily 04:30, plus a start after each playbook apply | 130 s | 983,535 | 89,205 | **yes**: 30 runs in 7 days, most in daytime (for example 12-24 09:40 with 33k reads in 5 min) | Biggest timer reader. 5-33k reads a run, about 50-250 r/s while it runs (E). No IO properties set |
| devvm-cleanup | daily 04:00 | 533 s | 868,760 | 114,298 | no: quiet hour, but during the host nightly chain | 57-150k reads a run in 10-20 min. Nice 15 and idle class, which do nothing under `none` |
| claude-sessions-ingest | hourly :00 | 111 s | 545,846 | 1,370 | yes, every hour | Capped by `IOReadIOPSMax=60`. 3-19k reads a run |
| systemd-tmpfiles-clean | hourly (drop-in `tmpfiles-clean-hourly.conf`) | 95 s | 234,581 | 0 | **yes**, every hour | The drop-in was added for /tmp, which is RAM. The sweep also walks `/var/tmp/claude-*/*` on disk (`claude-scratch.conf`, mM:24h); `/var/tmp/claude-1000` holds 5,116 entries. Up to 19k reads a run (12-27 12:45), about 200 r/s for 95 s (E) |
| k8s-node-drift-check | hourly | 896 s | 109,388 | 8,895 | yes | 15 min of every hour, light on IO (about 650 reads a run) |
| cgroup-io-export | every 30 s | <1 s | 61,049 | 0 | always | about 0.1 r/s |
| prometheus-node-exporter-apt | every 15 min | 2 s | 38,774 | 268 | always | |
| t3-browser-cookies@ | every 10 min per user | 0-2 s | 38,728 | 212 | always | |
| agent-update | daily 03:30 | 1 s | 26,168 | 74,099 | no | |
| apt-daily-upgrade / apt-daily | 06:00 / 06:00 and 18:00, randomised | 8 s | 18,064 / 17,402 | 7,165 / 1,098 | 18:00 partly | |
| t3-watchdog | every minute | 1 s | 12,880 | 0 | always | |
| t3-backup-state | weekly Sun 03:30 | 436 s | 8,294 | 5,444 | no | `IOReadIOPSMax=/ 100`; wizard's dump is 888 MB gz |
| plocate-updatedb | daily 01:30 plus up to 10 min, **first run tonight** | not yet run | - | - | no, but it overlaps the host nightly chain and tonight's guest fstrim | IOWeight 1, `IOReadIOPSMax=/ 100`. PRUNENAMES has `.git` but not `node_modules`, `.cache`, `.npm`, `go/pkg/mod` or `.bun`. First full walk: 1-2 h at the cap (E). Reading directories also marks their atime once a day, and lazytime writes those inodes back within 12 h (E: well under 1 w/s average) |
| fstrim (guest) | weekly Mon 01:38 | about 25 min (12-21) | - | 69-89 GB of discards | night, but see Discard | |
| e2scrub_all | weekly Sun 03:10 | 0 s | ~0 | ~0 | no | No-op: the VG has 0 free extents for its snapshot |
| logrotate, dpkg-db-backup, clipboard-cleanup, codex-auth-backup, podman-auto-update, man-db | daily 00:00 | 1-125 s | ~0 | ~0 | 00:00 | journald is volatile, so logrotate has little to do |
| t3-prune-subagents@wizard | daily 00:30 | 69 s | not separated | | no | |
| vm300-drift-check, claude-skills-update | 05:30 | 384 s, 60 s | ~0 | ~0 | no | |
| t3-migrate-idle | 01:00-05:00 every 20 min | 0 s | ~0 | | no | |
| playwright-snapshot-refresh@, agent-mcp-sync@, claude-auth-sync@, agent-pool-fallback-canary@, devvm-io-fairshare, tmux-persist-save, playwright-reaper, homelab-restart-auto, devvm-pane-swap-guard, networkd-dhcp-watchdog, codex-budget-read, devvm-credential-expiry, fwupd-refresh, motd-news, yt-dlp-update, ntpsec-rotate-stats, update-notifier-* | various | 0-7 s | <6k each | <400 each | | negligible |

Timer units together: about 3.1M of 33.2M reads (9%) and 0.3M of 58.5M writes (0.5%) over 7 days (M, a lower bound because of the departed-cgroup caveat).

User timers (M): wizard has `agents-sync` every 15 min (12,119 reads/7d), `vault-token-renew` daily, `launchpadlib-cache-clean` daily and `tmux-plugin-update` weekly. emo, ivanpetrov, ancamilea and t3scratch have only the daily vault and launchpadlib timers. Kris has no user manager running. User docker daemons (ivanpetrov 47k, emo 24k reads/7d) are services, not timers.

Cron (M): both user crontabs hold only comments. `/etc/cron.d/sysstat` is present but `ENABLED="false"`. ntpsec, e2scrub, man-db and plocate cron scripts exit under systemd. `/etc/crontab` runs cron.daily at 06:25 (no anacron); apport and google-chrome are the only live entries and do almost no IO.

### Host jobs that touch the devvm disk or its spindles (M)

| Job | When | Took | Effect on the devvm |
|---|---|---|---|
| fstrim.timer (host) | weekly, Mon 00:17 EET = **Sun 22:17 UTC** | 46 min tonight | Thin metadata writes 200-300/s, sdc 77-81% busy, devvm LV reads 15-37 ms slower than sdc. Overlaps the devvm's evening use |
| nightly-chain | 02:00 EET = 00:00 UTC; steps nfs-mirror, lvm-pvc-snapshot, daily-backup, t3-state-pull, offsite-sync | 3.4-5.3 h | Only `t3-state-pull` reads the devvm (34 s). The other steps load sdc, so devvm read await at 00-01 UTC averages 26-35 ms against 8-14 at 04-07 |
| devvm-home-backup, vzdump-vms | - | - | **disabled**. #16853 and #12883 are stale |
| apply-mbps-caps | hourly | seconds | Rewrites VM 102's scsi0 caps. No IO cost, but it owns the caps |
| csi-leak-reconcile, pve-cgroup-io, snoopy-rotate, pve-devvm-tf-acl, disk-smart-status, host-patch-status | 1-60 min | seconds | none on the devvm disk |
| e2scrub_all (host) | Sun 03:10 EET | - | host root only |

Today's extra: a manual nightly-chain run 12:59-17:50 UTC ran dumps and nfs-mirror in the daytime. Its nfs-data reads stayed at 0.2-16 r/s after 13:30 (M), so it was not a large factor.

## Hour-of-day profile

7 days, 2026-12-20 01:00 to 2026-12-27 00:00, hourly means (M). `dv_*` is guest sda; `sdb_ops` is the T3 data disk, reads plus writes; `psi_full` is devvm io full %; `sdc_*` is the host spindle pair; `lv102_*` is host-side vm-102-disk-0. Units: ops/s, ms, %.

| hour UTC | dv_r | dv_w | dv_rawait | sdb_ops | psi_full | sdc_busy | sdc_r | lv102_r | lv102_w |
|---|---|---|---|---|---|---|---|---|---|
| 00 | 24 | 29 | 35 | 51 | 10 | 43 | 606 | 29 | 51 |
| 01 | 28 | 33 | 26 | 18 | 11 | 43 | 269 | 45 | 56 |
| 02 | 3 | 14 | 16 | 3 | 4 | 17 | 90 | 3 | 23 |
| 03 | 6 | 18 | 48 | 9 | 4 | 15 | 98 | 12 | 40 |
| 04 | 50 | 12 | 8 | 5 | 11 | 19 | 91 | 64 | 21 |
| 05 | 2 | 11 | 11 | 2 | 2 | 9 | 56 | 2 | 20 |
| 06 | 4 | 3 | 13 | 4 | 2 | 11 | 60 | 4 | 4 |
| 07 | 4 | 4 | 14 | 10 | 2 | 8 | 43 | 6 | 5 |
| 08 | 22 | 9 | 28 | 15 | 13 | 19 | 120 | 28 | 20 |
| 09 | 45 | 30 | 22 | 14 | 13 | 29 | 222 | 55 | 57 |
| 10 | 44 | 17 | 16 | 9 | 10 | 25 | 668 | 53 | 32 |
| 11 | 14 | 49 | 24 | 9 | 4 | 19 | 162 | 16 | 60 |
| 12 | 29 | 55 | 22 | 16 | 5 | 27 | 153 | 38 | 77 |
| 13 | 68 | 40 | 25 | 22 | 18 | 33 | 187 | 84 | 72 |
| 14 | 76 | 53 | 21 | 20 | 15 | 33 | 174 | 91 | 102 |
| 15 | 80 | 19 | 22 | 14 | 14 | 25 | 258 | 92 | 35 |
| 16 | 38 | 52 | 28 | 17 | 11 | 29 | 148 | 55 | 86 |
| 17 | 16 | 17 | 38 | 18 | 7 | 24 | 148 | 19 | 28 |
| 18 | 20 | 23 | 17 | 14 | 5 | 18 | 222 | 28 | 43 |
| 19 | 27 | 22 | 45 | 16 | 8 | 25 | 241 | 40 | 41 |
| 20 | 42 | 24 | 17 | 23 | 11 | 26 | 269 | 52 | 41 |
| 21 | 34 | 35 | 26 | 18 | 10 | 25 | 263 | 42 | 66 |
| 22 | 20 | 27 | 19 | 12 | 6 | 18 | 279 | 27 | 54 |
| 23 | 38 | 44 | 29 | 13 | 8 | 26 | 431 | 51 | 81 |
| all | 32 | 27 | 24 | 15 | 9 | 24 | 222 | 40 | 47 |

Today, 2026-12-27, for contrast (M; hours 08, 09 and 14 have no samples): devvm reads averaged 73 r/s, PSI full 33%, sdc 47% busy. Hours 11-13 and 16-22 sat at 46-79% PSI full with 58-138 r/s and 24-177 ms read await. The full table is in `hourprofile-today.md`. Tonight's 22:17-23:04 host fstrim falls in the 22 hour (PSI 66%, sdc 70%).

Quietest window: 05:00-08:00 UTC. PSI full is 2%, sdc 8-11% busy and devvm read await 11-14 ms (M).

## Ranked changes

Ranked by operations or latency recovered for users per unit of effort. "Playbook" means `playbooks/devvm.yml`. "Host playbook" means `playbooks/pve-host.yml`. "Caps script" means `scripts/apply-mbps-caps.sh` plus `modules/proxmox-devvm` for a rebuild.

| # | Change | Expected gain | Effort | Risk | Verify | Where |
|---|---|---|---|---|---|---|
| 1 | **Move the host fstrim** from Sun 22:17 UTC to about 05:30 UTC (timer drop-in, `RandomizedDelaySec=0`) | Removes about 46 min a week of thin metadata writes (200-300/s) and of 15-37 ms extra devvm read latency at the start of the busy evening (M for tonight's run; smaller runs on weeks without a host reboot (E)) | low | low | Next Sunday: no dm-6 write spike at 22-23 UTC; LV102 and sdc read await stay within a few ms of each other | Host playbook (the stock Debian timer is not declared today) |
| 2 | **Disable the guest fstrim**, or run it monthly at 05:30 | Removes 25 min a week with the write throttle saturated and PSI full at 74-86% (M), and about 1M chunk reprovisions a week with zeroing (E: about 1.6 ops/s average). Cost: up to about 67 GB of pool space, against 2.17 TiB free, capped by the LV size. sdc gets nothing from discards | low | low. Thin pool fill is watched; the LV cannot grow past 328 GB | No discards in `node_disk_discards_completed_total{job="devvm"}`; vm-102-disk-0 Data% stays at 100% or below; pool Data% trend flat | Playbook (`fstrim.timer` mask or drop-in). If it keeps running, remember that discards count against `mbps_wr` |
| 3 | **Before 01:38 tonight**: let the first plocate run and the guest fstrim not overlap. Then add `node_modules .cache .npm .bun pkg/mod .venv target` to PRUNENAMES and move the timer to 05:00 | First walk 1-2 h at 100 r/s (E). Each nightly run shrinks in proportion to the pruned trees, likely by more than half (E). It also leaves the host's nightly-chain hours | low | low. plocate stops listing files inside those trees | `journalctl -u plocate-updatedb` duration; `increase(cgroup_io_read_ios_total{cgroup="system.slice/plocate-updatedb.service"}[1d])` | Playbook (`files/devvm/updatedb.conf`, `plocate-updatedb.timer.conf`) |
| 4 | **Turn on zswap** (zstd or lz4, zsmalloc, max_pool_percent 20), at boot through the kernel command line or a oneshot unit | Swap reads drop from 8.2 pages/s average (p99 231, max 1,880) toward 0; about 1-4 read ops/s average and the swap-storm bursts removed; swap writes about 3-6 ops/s (E) | low | low to medium: CPU for compression on 32 cores, and more RAM taken when the pool fills | `/sys/kernel/debug/zswap/{stored_pages,written_back_pages,pool_total_size}`; `rate(node_vmstat_pswpin[1d])` drops; devvm reads at hours with swap storms | Playbook |
| 5 | **Sweep `/var/tmp/claude-*` daily and keep the hourly sweep for /tmp**, for example a drop-in that makes the hourly run `systemd-tmpfiles --clean --prefix=/tmp`, while the stock daily run covers everything | Saves about 23 of 24 disk walks a day: about 0.35 r/s average, and removes daily bursts of up to about 200 r/s for about 95 s (M per run, E saving) | low | low: dead session folders in /var/tmp live up to 48 h instead of 25 h | `increase(cgroup_io_read_ios_total{cgroup="system.slice/systemd-tmpfiles-clean.service"}[1d])` falls about 20x | Playbook (`files/devvm/tmpfiles-clean-hourly.conf`) |
| 6 | **Give t3-provision-users and devvm-cleanup a low IOWeight** (10-25; iocost now honours it) and consider `IOReadIOPSMax` | Ops unchanged; they yield to people when the guest is the bottleneck. t3-provision-users makes 5-33k reads a run, about 4 runs a day, mostly daytime (M) | low | low: a run can take longer | Run duration; user-visible read latency during a playbook apply | Playbook |
| 7 | **vm.vfs_cache_pressure 50** | Fewer inode and dentry re-reads in the hourly walks and git status in worktrees (E: small) | low | low: slab grows a little | ext4_inode_cache size; dm-0 reads at :45 and :00 | Playbook (sysctl.d) |
| 8 | **Size the memory floors** so they add up below what reclaim can honour | Unknown. The floors are breached about 33 times a second (4.8M low events in 40 h) (M) | medium | medium: changes who gets evicted | `memory.events low` stops climbing; `workingset_refault_file` rate | Playbook (user.slice and system.slice drop-ins) |
| 9 | THP defrag `defer+madvise` | CPU stalls, not disk ops | low | low | `compact_stall` rate | Playbook |
| 10 | Optional test: ext4 `stride=16,stripe_width=16`, then fast_commit at a planned reboot | Fewer 64 KiB chunk splits for new files, smaller fsync journal writes (E: unmeasured) | medium | medium | LV/guest write-op ratio, now 1.96x | Playbook plus a reboot |

No change: guest scheduler, queue depths, readahead, mount options, barrier, dirty_*, aio, cache mode, the QEMU caps and iocost. Each is measured above as not limiting or as not changing ops.

Outside this file's scope, for the host owners: sdc has `queue_depth=256` behind mq-deadline (`read_expire` 500, `writes_starved` 2). With that many requests outstanding at the PERC, the host scheduler rarely holds anything back, so it cannot favour reads over writes. iocost in the guest cannot reach this queue (#23099).

## Appendix: other raw numbers (M)

- Guest 10 s sample at 23:28: sda 217 r/s, read await 33 ms, 22 w/s, 75% util, queue 7.3. dm-0 244 r/s, 429 w/s (merged into 22 at sda). sdb 4 r/s, 70 w/s at 1.1 ms. The guard released a clamp at 23:2x with `reason=latency read_await_ms=14.3`.
- Live PSI at 23:30: devvm io full avg10 40%, avg60 48%, avg300 61%. Host io full 5%.
- /proc/vmstat since boot (40.1 h): pswpin 476,757, pswpout 3,132,282, workingset_refault_file 81.1M, pgsteal_kswapd 153.9M, pgsteal_direct 32.5M, allocstall 173k, compact_stall 141,944.
- Memory: MemAvailable 12.1 GB; user.slice 13.9 GB (low 17 GB, 4.2 GB swapped); system.slice 12.2 GB (low 7 GB); T3 slice 8.8 GB (low 5 GB); docker.slice 2.0 GB.
- Sizes: ext4 root has 5.54M of 21.4M inodes in use and 19 TB lifetime writes; sdb has 15k inodes and 202 GB lifetime writes.
