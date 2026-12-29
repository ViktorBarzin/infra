# Sofia R730 host root LV (pve/root, dm-5): what reads and writes it

Measured 2026-12-27 by a read-only session. Goal: cut disk operations per second on the R730. This part covers the host's own root volume, which averaged 55 reads/s and 7 writes/s over 11:00-14:00 UTC.

## Answer

The 55 reads/s is not organic load. 96% of the reads in that window came from a synthetic disk load test that another Claude session ran against the raw root LV:

```
2026-12-27T15:28:25+0200 ... setsid nohup python3 /root/hddload-test.py /dev/pve/root 300 32
2026-12-27T15:38:55+0200 ... setsid nohup python3 /root/hddload-test.py /dev/pve/root 600 32
```

(snoopy log, local time = UTC+2; two 35 s warm-up runs at 15:26:35 and 15:27:15.) That session deleted the script at 13:54 UTC, so I could not read its code. The attribution rests on three facts:

| Fact | Value |
|---|---|
| Reads on dm-5, 10:58:56-13:58:56 UTC, raw counter | 591,329 = 54.75 r/s |
| Reads in 13:26:56-13:52:56 UTC (the two test runs) | 567,155 (95.9%) |
| Bytes per read during the bursts | 4.0 KB exactly, 350-675 r/s |
| Reads in the other 154 minutes | 24,174 = 2.6 r/s |

The bursts start and stop within one 2-minute scrape of the test's start time and its 300 s and 600 s durations.

Without the test, root reads are close to zero: 0.35 r/s live over 15 minutes, 0.66 r/s mean over the last 24 h. The steady load on pve/root is writes, 7.4/s live and 6.3/s over 24 h (3.98/s on 12-25, before the journal went back to disk).

## 24 h pattern (Prometheus, job proxmox-host, dm-5 joined to node_disk_device_mapper_info)

Scrape interval is 2 minutes. The series has gaps (12-25 23:00 to 12-26 08:00 around the reboot, 12-26 19:00, 12-27 09:00).

| Metric over last 24 h | Value |
|---|---|
| Reads/s mean, all samples | 9.50 |
| Reads/s mean, without 13:26-13:54 | 0.66 (p50 0.05, p90 1.4, p99 7.7) |
| Writes/s mean | 6.33 (p50 5.86) |
| Writes/s mean on 12-25 (journal in RAM) | 3.98 |

Read bursts other than the load test, all small in operations:

| When (UTC) | Reads/s | KB/read | Cause |
|---|---|---|---|
| 12-26 10:50 | 52.6 (5 min) | 83 | Boot: VMs starting after the 12-26 reboot (inferred from uptime) |
| 12-27 11:10-12:00 | 7-9 | 16-20 | Page cache pressure: MemFree fell to 3 GB at 12:00 and zram swap-in reached 131 pages/s (inferred, not traced) |
| 12-27 14:05-14:10 | 4-12 | 395 | VM 301 (windows-server-eval) restart at 14:05:49, reading its install ISO on `local` storage |
| 12-26 12:10, 16:20; 12-27 05:15 | 1.4-6.2 | 300-950 | Large sequential reads, not traced; under 7 reads/s |

No hourly or nightly timer produces a read burst on the root LV.

## Live measurement, 14:15:51-14:30:52 UTC (900 s)

Instruments: `/sys/block/dm-5/stat` deltas; a kernel `block:block_bio_queue` tracepoint filtered to dev 252:5 in a private ftrace instance (the blktrace equivalent; bpftrace, blktrace and perf are not installed); `/proc/<pid>/io` every ~15 s for 1,149 processes; `debugfs icheck/ncheck` (read-only) to map blocks to files.

| Counter | Delta | Per second |
|---|---|---|
| Reads completed | 317 (4.8 MB) | 0.35 |
| Writes completed | 6,644 (72 MB) | 7.38 |
| Read latency | 116 ms per read | |
| Write latency | 3.7 ms per write | |

### Reads by process (322 traced bios)

| Process | Bios | What |
|---|---|---|
| qm (another session's `qm guest cmd 301 ping`) | 127 | 4 cold inode lookups, each a 32 x 4 KB inode-table readahead |
| my own commands (exec of journalctl and tune2fs, tune2fs, python3, df) | ~85 | Measurement footprint |
| kvm (VM 301 threads) | 76 | 13 reads of the Windows ISO (1.7 MB), 63 inode-table readahead |
| rrdcached | 14 | RRD file headers in /var/lib/rrdcached/db |
| node_exporter, restic-rest-server, ssh-keygen, sshd | 17 | Binary pages re-read after eviction |

Organic reads without my footprint: about 0.26/s. 255 of the 322 reads were ext4 inode-table blocks, because `inode_readahead_blks=32` turns one cold inode into 32 separate 4 KB reads.

### Writes by file (6,644 traced bios)

| Target | Bios | Share | Writers |
|---|---|---|---|
| ext4 journal (jbd2 commits) | 3,097 | 46.6% | jbd2/dm-5-8 |
| /var/log/journal (journald data) | 1,915 | 28.8% | kworker writeback, journal-offline |
| Metadata checkpoint: inode tables 349, block bitmaps 189, dirs and extents 223, inode bitmaps 15 | 776 | 11.7% | kworker, promtail |
| ext4 orphan file (inode 12) | 302 | 4.5% | kworker (truncate and unlink-while-open tracking) |
| RRD files and rrdcached journal | 307 | 4.6% | kworker |
| /var/lib/pve-cluster/config.db, -wal, -shm | 109 | 1.6% | pmxcfs |
| /var/log/pveproxy/access.log | 79 | 1.2% | kworker |
| PVE task logs, promtail positions, rest | 59 | 0.9% | |

### Journal commits and fsync (separate 300 s trace, 14:36:29-14:41:29 UTC)

`ext4:ext4_sync_file_enter`, `jbd2:jbd2_start_commit` and `jbd2:jbd2_run_stats`, filtered to dev 252:5.

| Value | Measured |
|---|---|
| Commits | 62 (one per 4.8 s), 53 of them "requested" |
| Logged blocks per commit | 15.6 |
| fsync calls on root | 33: promtail 30 (positions file, every 10 s), journald 2, other 1 |
| Since boot (/proc/fs/jbd2/dm-5-8/info) | 29,735 transactions, 82% requested |

Root is mounted `rw,relatime,errors=remount-ro`, which means `commit=5` and `data=ordered`. The commit timer and promtail's fsync together set the 5 s cadence. Removing only one of them leaves the other in charge.

### Journal lines feeding journald

| Window | Lines/hour | Top sources |
|---|---|---|
| 12-26 16:00-23:00 UTC | 4,200-16,000 | NUT spam, root linger, per-login pve-scripts-sync (fixed 2026-12-27, infra 602db5a9f, 974289f5) |
| 12-27 03:00-13:00 UTC | 550-1,850 | systemd unit and session lines, sshd-session, systemd-logind |
| Live window | 4,116 (1,029 in 15 min) | sshd-session 427, systemd 265, systemd-logind 256 = 92% from SSH logins |

The live window ran 3 to 4 times the usual line rate, so its journald share overstates the daily one. My session made about 12 of its 86 SSH logins; another session took a VM 301 screendump over SSH every 40 s (46 logins).

Line sources, 12-26 16:00 to 12-27 14:00 UTC (69,671 lines): systemd 25,658, sshd-session 14,959, systemd-logind 9,275, NUT 12,031 (now removed). Of the systemd lines over 01:00-12:00 UTC, `pve-devvm-tf-acl.timer` (`OnCalendar=minutely`) wrote 1,980 (Starting, Finished, Deactivated each minute) and SSH session scopes wrote 880.

SSH logins today, 00:00-16:15 local (1,252):

| Source | Key | Logins |
|---|---|---|
| devvm 10.0.10.10 | vbarzin@gmail.com (Claude sessions) | 766 |
| k8s nodes 10.0.20.102 and .104 | woodpecker-pve-nfs-exports-sync (Woodpecker pipelines) | 420 |
| NAS 192.168.1.13 | boot-watchdog@nas (`boot-watchdog-pve` every 5 min) | 201 |

One devvm session has polled `systemctl is-active nightly-chain.service` over a new SSH login every minute since 00:50 UTC (197 logins).

## Exec rate (snoopy, /run/snoopy/snoopy.log)

7,000-9,000 execs/hour on 12-27 (120-150 a minute), 43,810 at the 12-26 16:00 UTC peak. By session on 12-27: fan-control 75,460 of 146,754 (51%), pve-firewall 17,580, udevd `dmsetup splitname` 4,245, ksmtuned 3,584, daily-backup 2,612. These execs cost no disk reads: the trace shows only 17 binary-page reads in 15 minutes. The commands and libraries stay in page cache.

## Memory

MemAvailable has been 17-54 GiB over 30 h, with PSI memory pressure at 0. Swap is two 8 GiB zram devices plus dm-4 (0 B used). The major-fault spike at 11:00-12:00 UTC (31-132/s) matches pswpin exactly, so those were zram swap-ins, not root reads.

## Ranked fixes

Savings are estimates (inferred) unless marked measured.

| # | Fix | Saves | Risk | Where |
|---|---|---|---|---|
| 1 | Run disk load tests against a scratch LV, never pve/root, and leave them out of IOPS baselines | 52 of the 55 reads/s in the reported window (measured) | None | Memory entry; the node boot-test runbook if one gets written |
| 2 | Mount root with `lazytime,noatime,commit=60` and set promtail `positions.sync_period: 60s` | 2-3 writes/s of the 4.3/s from jbd2 plus checkpoint | Low. A crash loses up to 60 s of root metadata, timestamps may be stale, and promtail may re-ship up to 60 s of lines. pmxcfs and journald fsync their own data. | `playbooks/pve-host.yml`: a new task for `/` next to the data-volume mount task (line 714 already uses `noatime,commit=30`), applied with `mount -o remount`. `scripts/pve-promtail.yaml` line 26. |
| 3 | Drop the per-minute unit chatter: `LogLevelMax=notice` on pve-devvm-tf-acl.service, snoopy-rotate.service and csi-leak-reconcile.service. systemd.exec(5) says this also filters PID 1's Starting and Finished lines for the unit. | About 230 of 550-1,850 lines/h, roughly 0.2-0.4 w/s | Low. Errors still log. | `scripts/pve-devvm-tf-acl.service` and the units deployed by `playbooks/pve-host.yml` |
| 4 | Fewer SSH logins: ControlMaster/ControlPersist for host pve on the devvm, multiplexed SSH in Woodpecker pipelines (as pve-scripts-sync already does), longer boot-watchdog interval | Each login is about 11 journal lines. Halving 77 logins/h saves about 0.3-0.5 w/s. | Low. Keep sshd's "Accepted" lines: the S1 alert reads them. | `playbooks/devvm.yml` (`/etc/ssh/ssh_config.d`), `.woodpecker/*.yml`, `scripts/server_safe_poweroff` |
| 5 | rrdcached `-w 1800` instead of the 300 s default | About 0.25 w/s | Up to 30 min of graph data lost on a crash | `playbooks/pve-host.yml`, `/etc/default/rrdcached` |
| 6 | Volatile journal again | 1-2 w/s (12-25 vs 12-27 Prometheus rates) | Reverses spec 008's journal.persistent decision, which keeps boot forensics after a hang. Viktor's call. Not recommended while 2-4 are open. | `playbooks/pve-host.yml` line 407 |

Not worth doing: lowering `inode_readahead_blks` would save under 0.2 reads/s. Detaching VM 301's ISO saves reads only while that VM boots from it.

## Footprint and cleanup

My measurement added about 85 reads and 15 SSH logins. Tracing ran in private ftrace instances `nodeiops` and `nodeiops2`. Both were removed by an EXIT trap, and `/sys/kernel/tracing/instances` is empty again. Scratch files lived in /dev/shm/node-iops and were deleted. Nothing on the host was configured, installed or restarted.

Raw data on the devvm: `/tmp/node-iops/capture/` (trace.txt, trace2.txt, procs.json, series.tsv, icheck and ncheck outputs, analyze.py), `/tmp/node-iops/root_*_48h.json`, `/tmp/node-iops/root_*_2m.json`, `/tmp/node-iops/snoopy_stats.txt`.
