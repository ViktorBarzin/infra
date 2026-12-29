# What writes to the devvm's disks, what it costs in operations, and what to cut (2026-12-27/28)

Read-only investigation of devvm (VM 102) writes. Nothing was changed on the devvm, the host or in any repo. Every number is marked **(M)** measured or **(E)** estimated, with its window. "Guest ops" are write requests the guest issues to its virtual disk after merging, as counted by guest `/proc/diskstats`. "Host ops" are write requests on the host LV (`dm-227` = `pve/vm-102-disk-0`, root; `dm-228` = `pve/vm-102-disk-1`, T3 data), which is what lands on the shared HDD pair `sdc`.

## Answer

| Question | Answer |
|---|---|
| How much does the devvm write? | Last 24 h: guest 29.4 ops/s, 172 GB/day on `sda` (root) and 12.7 ops/s, 26.5 GB/day on `sdb` (T3 data) (M). On the host that is **57.5 + 16.7 = 74 ops/s, 22% of `sdc`'s 332 write ops/s** (M). 7 d: guest 27.6 + 10.1 ops/s, 131 + 20 GB/day (M). |
| What does a write cost on the host? | **host ops = guest ops + guest bytes / 64 KiB.** It fits every 2 h bucket of the last 24 h within about 5%, and a 564 s traced window within 4% (M). The host splits large guest writes at the 64 KiB thin-pool chunk and its 256 KiB request limit (M: `pve/data` chunk 64.00k, `dm-227` max_sectors_kb 256, guest 1280). So on this HDD **1 GB/day of writes costs about 0.18 host ops/s, as much as 0.18 small writes/s.** Bytes count, not only ops. |
| Who are the big writers? | (1) **T3's `statev2.sqlite` on `sdb`**: 18-28 guest ops/s of random 4 KiB checkpoint writes, the largest steady writer, plus 313-584 KB/s of WAL (M, 4 traces). (2) **ext4 metadata written home on root**: 16-41 guest ops/s, 46-85% of root ops (M), driven by file churn: git checkouts, package installs, docker container create and remove. (3) **kind clusters from infra's `tests/*.test.sh`**: 147 kind node containers wrote 246 GB in 7 days (M), about 6 host ops/s averaged, about 20 on the busy days (E). (4) **the Langfuse hook's 36 MB state file**, rewritten whole on every agent turn end: 569-985 rewrites/day since 12-26, 91-292 KB/s in the traces, about 20-30 GB/day (E from run counts x file size), 2-5 host ops/s (E). (5) **the ext4 journal**: 204-563 KB/s (M), 4-10 host ops/s (E), because promtail's fsync every 10 s keeps `commit=60` from ever applying. |
| Did tonight's jump come from devvm writes? | **Partly.** Over the last 6 h the root LV ran 78.8 host write ops/s against about 25 two days earlier (M). In the same 6 h a new LV, `vm-204-disk-0`, appeared at 88 ops/s (M, outside this brief). Devvm writes are not much above their 7-day level at the guest: `sda` 29-35 ops/s tonight against 27.6 (7 d). Reads are covered by the other agent. |
| Biggest cuts | Ranked in section 7: kind clusters reused or moved to GitHub Actions; Langfuse state made per-session; promtail `sync_period` 10 s to 60 s; a T3 upstream ask for longer checkpoint intervals; docker's data root on its own filesystem. |

## 1. Method

### Metrics

All through `homelab metrics query`. Windows: 1 h, 24 h, 7 d, 30 d ending 2026-12-27 about 23:20 UTC.

```promql
# guest device totals
sum by (device) (rate(node_disk_writes_completed_total{job="devvm",device=~"sda|sdb|dm-0"}[24h]))
sum by (device) (rate(node_disk_written_bytes_total{job="devvm",device=~"sda|sdb|dm-0"}[24h]))*86400/1e9
# host LVs (dm-227 = vm-102-disk-0 since 2026-12-19 23:58, dm-228 = vm-102-disk-1)
node_disk_device_mapper_info{job="proxmox-host",lv_name=~"vm-102.*"}
rate(node_disk_writes_completed_total{job="proxmox-host",device=~"dm-227|dm-228|sdc"}[24h])
# the host-ops model
rate(node_disk_writes_completed_total{job="devvm",device="sda"}[1h]) + rate(node_disk_written_bytes_total{job="devvm",device="sda"}[1h])/65536
# per cgroup (root LV only, bios before merges)
topk(25, sum by (cgroup) (rate(cgroup_io_write_ios_total{job="devvm"}[7d])))
sum by (cgroup) (increase(cgroup_io_written_bytes_total{job="devvm",cgroup=~"user.slice|system.slice|docker.slice"}[1d]))/1e9
# kind node containers: a docker scope with a kubelet.slice inside it
count(max_over_time(cgroup_io_written_bytes_total{job="devvm",cgroup=~"docker.slice/docker-[0-9a-f]+.scope/kubelet.slice"}[7d]))
# swap
rate(node_vmstat_pswpout{job="devvm"}[7d])
```

Two limits of the cgroup metrics, both checked against the exporter source (`playbooks/files/devvm/cgroup-io-export`):

- They count **the root LV only** (`dm-0` and its slave). `sdb`, the T3 data disk, is not in them. So `t3-serve@wizard` dropped from 146-181 GB/day to 2-23 GB/day on 2026-12-19, when T3's data moved to `sdb` (M).
- They count **bios before merges** (`io.stat` at submission). ext4 journal bios are 4 KiB each and merge 50-140 to 1 at the disk (M, section 4). So the cgroup view overstates the journal by about 100x in ops. The `(departed)` buckets jump when a dead cgroup is folded in, and their rates are not usable (`docker.slice/(departed)` shows 347 GB/day over 7 d, more than the disk wrote).

### Tracing

`bpftrace` 0.20.2 on kernel 6.8.0-155. Script `/var/tmp/devvm-disk-analysis/w/writes.bt`, driver `run.sh`, analysis `analyze.py`, `owners.py`, `meta.py`, `ckpt.py`, `metarep.py`. It records:

- `tracepoint:block:block_rq_issue` on `sda` (8:0) and `sdb` (8:16): every device request after merge, with rwbs, sector, size.
- `kprobe:submit_bio` for write and flush bios on `dm-0` and `sdb`: the cgroup the bio is charged to (`bio->bi_blkg->blkcg->css.cgroup->kn->id`), the submitting comm, and the inode of the enclosing `ext4_writepages` call (tagged by thread id).
- `tracepoint:ext4:ext4_sync_file_enter` (fsync and fdatasync, with comm and cgroup), `jbd2_start_commit`, `jbd2_run_stats`, `kprobe:jbd2_log_start_commit`, `ext4_mark_inode_dirty` counts by comm and inode, `jbd2_checkpoint` (run s4).
- File names from the in-memory dentry chain at `ext4_writepages`, `ext4_sync_file` and `__ext4_mark_inode_dirty`. No disk scan.

Each device request is attributed to the bio that starts at its sector (the root LV starts at `sda` sector 4,200,448: partition 4,198,400 plus LV offset 2,048 from `dmsetup table`). Root metadata requests are classed by block number against the group descriptors from `debugfs -c -R stats` (catastrophic mode, no bitmap reads) and the journal extents from `debugfs -c -R 'stat <8>'` (fs blocks 6,324,224-6,389,759).

Reconciliation, trace against guest diskstats in the same window:

| Window (UTC) | Length | `sda` trace / diskstats | `sdb` trace / diskstats |
|---|---|---|---|
| s1 23:29:19 | 121 s | 30.70 / 30.67 ops/s | 24.45 / 24.22 |
| s2 23:34:23 | 151 s | 34.62 / 34.97 | 32.43 / 32.18 |
| s3 23:41:01 | 301 s | 57.00 / 57.26 | 21.64 / 21.40 |
| s4 23:50:25 | 301 s | 39.89 / 39.88 | 21.42 / 21.19 |

Two more traces: `sy1` (180 s, whole-filesystem syncs and journal force paths) and `sy2` (240 s, `sync_filesystem`, `sync_blockdev`, `ext4_sync_fs` and sync metadata requests with kernel stacks).

Process view: `pio.py` sums `/proc/PID/task/*/io` over each window (the per-process file includes reaped children, memory #19467).

Cost of the investigation itself: the trace output files on `/var/tmp` added 0.1-0.5 guest ops/s and 14-181 KB/s (M, row "this investigation" in section 3). bpftrace took 38-60 s to start under tonight's IO pressure.

## 2. Totals

### Guest and host, by window

| Window | `sda` guest ops/s | `sda` GB/day | `sdb` guest ops/s | `sdb` GB/day | host `dm-227` ops/s | host `dm-228` ops/s | host `sdc` write ops/s |
|---|---|---|---|---|---|---|---|
| 1 h | 32.4 | 171 | 20.3 | 51 | 59.5 | 27.5 | 393 |
| 24 h | 29.4 | 172 | 12.7 | 26.5 | 57.5 | 16.7 | 332 |
| 7 d | 27.6 | 131 | 10.1 | 20.2 | (series starts 12-19) | | 276 |
| 30 d | 65.3 | 207 | 3.9 (disk added 12-17) | 7.1 | | | |

All (M). The 30 d `sda` average carries the realestate test Postgres of 2026-11-29 to 12-06 (177-299 guest ops/s daily), which moved to tmpfs on 12-05 (#20273). Its containers now write 4-24 KB each (M, `io.stat` of `realestate-crawler-postgres-test-1`, `wrongmove-land-pg-*`, `devpg-*`), so it is no longer a writer.

`dm-0` (the LV inside the guest) shows 94-176 "writes"/s for the same bytes as `sda`: it counts bios before merges. `sda` is the figure the virtual disk sees.

### Daily, last 9 days

| Day | `sda` ops/s | `sda` GB | `sdb` ops/s | `sdb` GB | model host ops/s, root + T3 | measured host `dm-227` + `dm-228` | `sdc` write ops/s |
|---|---|---|---|---|---|---|---|
| 12-19 | 22 | 37 | 6 | 13 | 28 + 9 | | 209 |
| 12-20 | 5 | 57 | 7 | 12 | 15 + 9 | | 223 |
| 12-21 | 18 | 66 | 12 | 23 | 31 + 16 | | 227 |
| 12-22 | 26 | 131 | 9 | 17 | 51 + 12 | | 247 |
| 12-23 | 39 | 197 | 10 | 17 | 74 + 13 | partial | 258 |
| 12-24 | 32 | 159 | 9 | 16 | 56 + 12 | 36 + 28 (partial) | 257 |
| 12-25 | 8 | 39 | 5 | 7 | 15 + 6 | 34 + 15 | 221 |
| 12-26 | 37 | 130 | 12 | 27 | 60 + 17 | 54 + 16 | 329 |
| 12-27 | 29 | 172 | 13 | 27 | 61 + 18 | 59 + 17 | 340 |

All (M) except the model column (E, by the formula). The devvm rose by about 20-25 host ops/s between 12-25 and 12-26/27 while `sdc` rose by 110-120. The rest came from other VMs.

### The host-ops model, checked

| Bucket (2 h, 12-27) | guest `sda` ops/s | + bytes/64 KiB | = model | measured `dm-227` |
|---|---|---|---|---|
| 03:00 | 10 | 28 | 38 | 37 |
| 11:00 | 39 | 71 | 110 | 109 |
| 17:00 | 63 | 80 | 143 | 141 |
| 19:00 | 59 | 22 | 81 | 78 |
| 21:00 | 37 | 55 | 92 | 89 |
| 23:00 | 39 | 34 | 73 | 70 |

`sdb` the same way: 23:00 24 + 11 = 35 against 33 on `dm-228`. Traced window 23:41:01-23:50:25 (564 s): `sda` 41.9 + 32.1 = 74.0 against `dm-227` 71.0; `sdb` 22.0 + 8.2 = 30.2 against `dm-228` 29.2 (M, host diskstats over ssh at 23:40:58 and 23:50:21). `sdc` merged only 26 of 400 writes/s in a 30 s host sample (M), so the split pieces mostly stay separate operations on the spindles.

## 3. Writers by owner

### 7-day view, root LV, by bytes (cgroup metrics)

| Owner | cgroup | GB/day 7 d | host ops/s from bytes (E) | Note |
|---|---|---|---|---|
| kind node containers | `docker.slice/docker-*.scope` holding a `kubelet.slice` | **35** (246 GB / 7 d) | 6.2 | 147 node containers; 17, 36, 13, 5 and 2 alive on 12-22, 12-23, 12-24, 12-25 and 12-27. Created by infra's `tests/cloud-calico.test.sh`, `tests/cloud-access.test.sh`, `tests/kured-gate-admission.test.sh` (`kind create cluster` per run). About 1.7 GB per node container; the first ones 3.9 GB each |
| Agent and user commands of wizard | `user@1000.service` (Claude Code's Bash tool runs each command in a `run-*.scope` here) | 40 (app.slice 33) | 7.1 | builds, installs, git, tests. 16 scopes on 12-22/23 wrote 3.07 GB each in about 12,200 large bios (49 GB, 7 GB/day of the 7 d average); command not identified, journald no longer holds it |
| other docker containers | rest of `docker.slice` | about 11 | 1.9 | `tv-apk-builder-*` gradle containers (one wrote 1.85 GB since 13:27), BuildKit (0.9-7 GB/day), test databases (now near zero) |
| containerd (image unpack) | `system.slice/containerd.service` | 10.2 (25 on 12-27) | 1.8 | e.g. `kindest/node:v1.35.0` pulled 12-27 14:25 |
| docker daemon | `system.slice/docker.service` | 6.5 | 1.2 | |
| T3 agents (the claude processes) | `t3-serve@wizard.service/agents` | 6.2, **21 on 12-27** | 1.1, 3.7 on 12-27 | transcripts, `.claude.json`, and the Langfuse hook state (section 5.4) |
| T3 server on root | `t3-serve@wizard.service/server` | 1.8 | 0.3 | git checkpoint refs; its sqlite is on `sdb` |
| other users | `user-1002`, `user-1005`, others | about 3.5 | 0.6 | |
| housekeeping | agent-update 1.3, t3-backup-state 0.76, journald 0.30 (its swapped tmpfs), rsyslog 0.17, apt-daily 0.15, devvm-cleanup 0.07, promtail 0.04 | 2.8 | 0.5 | |
| journal (root cgroup remainder) | `/` minus the three slices | about 14 | 2.5 | in traces 17-49 GB/day pace (section 4) |
| **Root total** | `/` | **137.8** (guest `sda` 131) | **23** + 27.6 guest ops | |

T3 data disk (`sdb`, not in cgroup metrics): 20.2 GB/day, 10.1 guest ops/s, about 13.7 host ops/s by the model (M + E). The T3 server process dirtied 476-584 KB/s in all four windows (M, `/proc/4850/task/*/io`).

### Live view: device requests by owner, four windows

Columns: guest requests/s, KB/s, estimated host ops/s (= requests + KB/s / 64). (M) for the first two numbers, (E) for the third.

| Owner | disk | s1 (121 s) | s2 (151 s) | s3 (301 s) | s4 (301 s) |
|---|---|---|---|---|---|
| ext4 metadata written home (inode tables, bitmaps, directory and extent blocks) | sda | 17.0, 146, 19.3 | 15.8, 140, 18.0 | **40.9**, 440, 47.8 | **34.1**, 297, 38.7 |
| **T3 `statev2.sqlite` checkpoints** | sdb | **20.3**, 97, 21.9 | **28.2**, 136, 30.3 | 18.1, 90, 19.5 | 18.0, 86, 19.3 |
| T3 `statev2.sqlite-wal` | sdb | 0.4, 351, 5.9 | 0.7, 584, 9.8 | 0.4, 313, 5.3 | 0.4, 322, 5.5 |
| ext4 journal (jbd2) | sda | 0.6, 204, 3.8 | 0.8, 402, 7.0 | 1.0, 563, 9.8 | 0.7, 367, 6.4 |
| package installs (`node_modules`, bun cache) | sda | 2.9, 163, 5.4 | 7.5, 1381, 29.1 | 2.1, 118, 3.9 | 0.6, 34, 1.1 |
| swap-out | sda | 0, 0, 0 | 2.3, 132, 4.4 | 5.5, 411, 11.9 | 0, 2, 0.1 |
| Langfuse hook state file | sda | 0.2, 193, 3.2 | 0.2, 184, 3.1 | 0.4, 292, 4.9 | 0.1, 91, 1.5 |
| apt/dpkg upgrade (terminal-lobby package) | sda | 2.8, 814, 15.6 | 0 | 0, 13, 0.2 | 0 |
| git worktrees and repos | sda | 0.3, 8, 0.4 | 1.9, 293, 6.5 | 1.5, 123, 3.4 | 0.3, 13, 0.5 |
| Go build cache | sda | 0 | 0.3, 205, 3.5 | 0.1, 54, 0.9 | 0 |
| other file data on root | sda | 1.2, 37, 1.7 | 2.6, 243, 6.4 | 1.6, 128, 3.6 | 2.0, 216, 5.4 |
| flushes without data (fsync preflush) | sda | 3.7 (dpkg), 0 | 0.2 | 0.7 | 0.3 |
| docker/containerd files | sda | 0 | 0 | 1.2, 6, 1.3 | 0.2, 1, 0.3 |
| Claude transcripts (`~/.claude/projects`) | sda | 0.8, 8, 0.9 | 1.3, 15, 1.5 | 0.7, 6, 0.8 | 0.8, 8, 0.9 |
| T3 logs (`logs/provider/events.*.log`, `server.trace.ndjson`) | sdb | 1.2, 9, 1.4 | 0.8, 10, 1.0 | 0.8, 6, 0.9 | 0.8, 6, 0.9 |
| `/var/log` (rsyslog) | sda | 0.2, 12, 0.4 | 0.4, 5, 0.4 | 0.4, 5, 0.5 | 0.3, 5, 0.4 |
| this investigation's trace files | sda | 0.1, 14, 0.3 | 0.5, 181, 3.3 | 0.5, 158, 3.0 | 0.2, 48, 1.0 |
| sdb metadata, journal, shm, flush | sdb | 2.0 | 2.2 | 2.1 | 1.9 |
| unmatched (request start sector not seen as a bio start) | both | 1.1 | 1.3 | 0.7 | 0.5 |
| **Total `sda`** | | **30.7**, 1953, 61 | **34.6**, 3536, 90 | **57.0**, 2424, 95 | **39.9**, 1161, 58 |
| **Total `sdb`** | | **24.4**, 530, 33 | **32.4**, 839, 46 | **21.6**, 491, 29 | **21.4**, 492, 29 |

What ran in each window: s1, an `apt-get`/`dpkg` upgrade of the terminal-lobby package (3.6 fsync/s). s2, a `bun install` into a T3 worktree (`~/.t3/worktrees/terminal-lobby/.../node_modules`, 1,694 inode updates/s). s3, a git checkout (1,067 inode updates/s), docker containers starting and stopping, and swap-out. s4, quieter, with docker container churn.

Not seen in any window: agent scratch clones under `/var/tmp/claude-1000` (0.08 ops/s in s1, zero elsewhere), so memory #21147's 1-3 GB/h there did not hold tonight. Logging is small: rsyslog 0.2-0.4 ops/s, journald is volatile and its only disk cost is the swap of its tmpfs.

## 4. Journal, fsync and metadata

### Root (`dm-0`, ext4, `commit=60`, journal 256 MiB)

| | s1 | s2 | s3 | s4 |
|---|---|---|---|---|
| jbd2 commits/min | 14.4 | 13.5 | 16.6 | 10.0 |
| blocks logged per commit | 210 | 449 | 506 | 547 |
| journal bios/s, KB/s | 51, 204 | 101, 406 | 141, 563 | 92, 367 |
| journal device requests/s (sequential, merged) | 0.63 | 0.77 | 1.02 | 0.66 |
| preflush + FUA commit writes/s | 0.24 | 0.22 | 0.28 | 0.18 |
| fsync + fdatasync/s on root | 3.7 (dpkg 3.6) | 0.21 | 0.60 | 0.23 |

All (M). Findings:

- **The journal is cheap in guest ops (2% of `sda`) but not in host ops**: 204-563 KB/s is 17-49 GB/day at the traced pace, about 4-10 host ops/s by the 64 KiB model (E).
- **`commit=60` never applies.** `/proc/fs/jbd2/dm-0-8/info` reports 372,330 transactions, 372,329 of them "requested" (forced), averaging 374 ms of running time and 26 logged blocks (M). In s4 the gaps between commits were mostly 9-10 s (23 of 50) or back to back (14). The 10 s beat is **promtail**: it fsyncs a new `positions.yaml` every 10 s (0.10 fsync/s in all four windows, its default `sync_period`; `/etc/promtail/config.yml` sets no `sync_period`). Other steady sources: git refs (0.03/s), containerd and dockerd bbolt files during container work (0.04-0.25/s each).
- **Metadata written home is the biggest root writer**: 16-41 ops/s, 46-85% of `sda` requests (M). By region: inode tables 5.8-30 ops/s, directory and extent blocks 3.9-15, block bitmaps 1.7-4.3, group descriptors and superblock 0.6-0.9 (M). Within each window **25-45% of these writes rewrote a block already written earlier in the same window**, median gap 17-50 s (M). That is the 30 s `dirty_expire_centisecs` plus the 5 s flusher. The 34-42 group-descriptor and superblock blocks were written 2-7 times each per window. Setting owners: the disk-settings agent.
- **Docker container teardown syncs the whole root filesystem.** `sy2` caught `dockerd` unmounting a container overlay: `cleanup_mnt` → `generic_shutdown_super` → `sync_filesystem` → `ovl_sync_fs` → `sync_blockdev(dm-0)` (M, kernel stack). In 240 s there were 2 such syncs of the root and 1,273 synchronous metadata writes (`WSM`) on `sda`: 324 issued by dockerd itself, 72 by jbd2 and 877 dispatched by the block layer's high-priority kworkers (M). That most of those 877 belong to the two syncs is inferred, not traced. In s3 and s4 such syncs were 7-10 ops/s of the metadata (rows `meta:dockerd`, M). It also forces out blocks that the 25-45% rewrite rate would otherwise have absorbed.
- No forced journal checkpoints (`jbd2_checkpoint` fired 0 times in s4, M), so the 256 MiB journal is not a limit.

### T3 data (`sdb`, ext4, `noatime`)

13.4-15.1 commits/min, 10-12 blocks each, 11-13 KB/s of journal, 0.45-0.5 journal requests/s (M). Commits are requested by T3's sqlite (`WorkerThread`, 0.07-0.09 fsync/s on `statev2.sqlite`) and its log writer (`libuv-worker`). Not worth cutting.

## 5. Writers in detail

### 5.1 T3 `statev2.sqlite` (sdb)

T3 0.1.17 runs the 4.87 GB database in WAL mode with `synchronous = NORMAL`, `journal_size_limit = 134217728` and `wal_autocheckpoint = 20000` (M, strings in the binary). The WAL file is at its 128 MiB limit.

| | s1 | s2 | s3 | s4 |
|---|---|---|---|---|
| WAL written | 49.8 MB (403 KB/s) | 103.7 MB (672 KB/s) | 115.4 MB (375 KB/s) | 117.7 MB (382 KB/s) |
| checkpoints | 4 | 6 | 10 | 10 |
| interval | 20-35 s | 20-30 s | about 30 s | about 30 s |
| database pages written per checkpoint | 533-825 | 524-893 | about 545 | about 542 |
| pages written in the window | 2,459 | 4,259 | 5,450 | 5,416 |
| distinct pages in the window | 1,594 | 2,497 | 2,917 | 2,915 |

All (M). Each checkpoint writes 520-890 scattered 4 KiB pages of a 4.87 GB file in under 0.5 s, with REQ_SYNC. That is 18-28 random writes/s on `sdb`, 85-92% of its requests. Between consecutive checkpoints 186-307 pages repeat (M). **If T3 checkpointed every 2-5 minutes instead of every 20-35 s, the same work would need 35-46% fewer page writes**: the distinct-page counts above (E, assumes the same write mix; the WAL limit of 128 MiB holds 3-5 minutes at 375-672 KB/s). The interval is T3's choice: none of `wal_autocheckpoint = 20000` (80 MB) explains a checkpoint every 11-17 MB of WAL, so a timer or another connection is likely (E, not traced). No T3 setting exposes it (`docs/research/2026-12-16-devvm-ssd-move.md` reached the same conclusion for 0.1.16).

### 5.2 kind clusters (root, docker)

147 kind node containers in 7 days, 246 GB written, 4.09 M write bios (M). Per day alive: 17 (12-22), 36 (12-23), 13 (12-24), 5 (12-25), 2 (12-27) (M). The `docker.slice` day totals match: 60, 138, 44 GB on 12-22..12-24 (M). Each `kind create cluster` unpacks the `kindest/node` image and runs a fresh containerd and kubelet inside the node container. The three infra tests create a cluster per run (`tests/cloud-calico/kind.sh` line 36). On 12-23, `docker.slice`'s 138 GB alone was about 24 host ops/s from bytes (E).

### 5.3 File churn that feeds the metadata writes (root)

| Window | Top `ext4_mark_inode_dirty` sources per second (M) |
|---|---|
| s1 | dpkg 72, bun worker threads (`bun`, `Bun Pool N`: claude CLIs and other bun programs) 152 in total, rsyslog 12 |
| s2 | `libuv-worker` (bun install into `~/.t3/worktrees/terminal-lobby/.../node_modules`) 1,694, git 280 |
| s3 | git 1,067 (a checkout), rm 28, tar 19 |
| s4 | (dockerd container churn, see 4) |

infra alone has 3,671 tracked files and 23 live `.worktrees` (M). Each fresh worktree or `node_modules` install creates thousands of inodes and directory entries, which become inode-table, bitmap and directory-block writes.

### 5.4 Langfuse hook state (root)

`/opt/langfuse/claude-observability-plugin` 1.2.2, run from the managed `Stop`, `SubagentStop` and `SessionEnd` hooks through `/usr/local/libexec/langfuse/claude-hook`. On every run `save_hook_state` rewrites `~/.claude/state/langfuse_state.json` whole (`json.dumps(indent=2)` to a `.tmp`, then `os.replace`). wizard's file is **36.3 MB, 2,187 sessions** (M). 29.4 MB of it is `open_turn` rows, 22 sessions over 100 KB each, 13.0 MB in sessions idle for over a day; the plugin keeps entries 30 days (M). emo's file is 1.5 MB, ivanpetrov's 24 KB (M).

Runs per day (from `langfuse_hook.log`): 4,793 on 12-23 (the backfill), 581, 199, 985 on 12-26, 569 on 12-27 (M). At 30-36 MB each that is 20-30 GB/day on 12-26 and 12-27 (E), which matches `t3-serve@wizard/agents` writing 21 GB on 12-27 (M). Traced: 91-292 KB/s (M), 1.5-4.9 host ops/s (E), plus a new 36 MB file allocated and the old one freed every run (bitmaps, extents). The plugin honours `CC_LANGFUSE_STATE_DIR` (M, `_resolve_state_dir`).

### 5.5 Swap-out (root `/swapfile`)

| Window | pages/s out |
|---|---|
| 1 h | 54.6 |
| 24 h | 11.3 |
| 7 d | 24.0 (about 8.5 GB/day, E) |
| 30 d | 12.2 |

(M). In the traces, swap-out was 0-5.5 guest ops/s at 14-19 pages per request (M). Owners of the 5.4 GB in swap now: wizard's slices 4.1 GB with 1.6 GB of shmem (the 8 GB `/tmp` tmpfs holds 5.6 GB), `system.slice` 1.0 GB, journald's tmpfs journal 267 MB of its 483 MB (M, `memory.swap.current`). On the 7-day average that is about 1.5 guest ops/s plus 1.5 from bytes, so about 3 host ops/s (E). Tmpfs content that does not fit in RAM turns into swap writes. Memory is the other agent's brief.

## 6. sdb against sda, and the host after merges

| | `sda` (root) | `sdb` (T3 data) |
|---|---|---|
| Guest ops/s, 24 h / 7 d | 29.4 / 27.6 | 12.7 / 10.1 |
| GB/day, 24 h / 7 d | 172 / 131 | 26.5 / 20.2 |
| Average request | 68 KB | 24 KB |
| Host ops/s, 24 h (M) | 57.5 (1.96 x guest) | 16.7 (1.32 x guest) |
| Main cost | small metadata writes plus large data writes split at 64 KiB | random 4 KiB sqlite checkpoint writes |
| Guest write latency, 24 h | 46 ms per write | 15 ms per write |

All (M). `sdb` writes fewer bytes but its ops are the steadier random ones. `sda` costs the host twice its guest count because of its bytes.

## 7. Cuts, ranked by host write ops saved

| # | Cut | Saves (host ops/s) | Effort | Risk | Who it affects | How to verify |
|---|---|---|---|---|---|---|
| 1 | **Stop building a kind cluster per test run.** Reuse one cluster per session (create if missing, reset namespaces between runs), or run these tests on GitHub Actions as ADR-0002 sets for test compute. Files: `tests/cloud-calico/kind.sh`, `tests/cloud-access.test.sh`, `tests/kured-gate-admission.test.sh` | about 6 on the 7 d average, about 24 on a 12-23-like day (E) | medium | low; a reused cluster can carry state between runs | agents working on Cloud, Calico, kured | `count(max_over_time(...kubelet.slice[1d]))` per day falls; `docker.slice` GB/day |
| 2 | **Per-session Langfuse state.** Have our runner (`scripts/session-viewer/claude_hook_runner.py`) set `CC_LANGFUSE_STATE_DIR` to a per-session directory, migrating the session's entry once; or ask upstream to store per-session files or drop stale `open_turn` rows. Compact JSON alone saves only about 17% (30.3 against 36.3 MB) | 2-5 now, growing with the file (E); 20-30 GB/day of writes (E) | small to medium | medium: a session whose state is not found re-exports from offset 0, duplicating its traces in Langfuse unless migrated | every devvm user with session viewer on | `langfuse_state.json` stops changing size; `t3-serve@wizard/agents` GB/day drops from 21; a trace shows the state writes at KB, not MB |
| 3 | **promtail `positions.sync_period: 60s`** in the devvm promtail config (`playbooks/devvm.yml`, it sets none, so the 10 s default applies) | 1-4 (E, low confidence): lets `commit=60` batch, re-logs hot metadata blocks fewer times, removes about 0.1 preflush+FUA/s | trivial | after a crash, up to 60 s of log lines are shipped twice | nobody visible | `/proc/fs/jbd2/dm-0-8/info` commit count rate; journal KB/s in a trace; gaps between `jbd2_start_commit` grow past 10 s |
| 4 | **T3 upstream: checkpoint every few minutes instead of every 20-35 s** (or expose the interval). The WAL limit already allows 3-5 minutes | 7-13 on `sdb` (E, 35-46% of 18-28 ops/s) | an upstream issue; nothing to change here | longer WAL means more WAL to scan on reads and on recovery | all T3 users | `ckpt.py` on a new trace: checkpoints per minute and pages per checkpoint; `dm-228` write ops/s |
| 5 | **Docker's data root on its own filesystem** (its own LV or virtual disk), so `ovl_sync_fs` on every container teardown syncs only docker's filesystem and not the root's metadata | 1-5 at container-churn times, near 0 otherwise (E: 7-10 `dockerd` metadata ops/s in s3/s4, of which the forced part is the 25-45% that would otherwise be rewritten) | medium (data move, playbook) | low | docker users | `sy2.bt`: `sync_blockdev` from `ovl_sync_fs` no longer hits 252:0; `WSM` from dockerd on `sda` near 0 |
| 6 | **Fewer fresh worktrees and installs**: reuse worktrees, share `node_modules` across worktrees of one repo | 2-30 while they run (s2: 29 host ops/s for one bun install), small on average (E) | medium, habit and tooling | low | agents | `ext4_mark_inode_dirty` by comm; metadata ops/s |
| 7 | **Longer `dirty_expire_centisecs`** (disk-settings agent's brief) | up to 25-45% of the metadata writes, 4-18 guest ops/s in these windows (E, upper bound) | trivial | more data lost on a crash; bigger writeback bursts | everyone | `metarep.py` rewrite share drops; metadata ops/s |
| 8 | Swap-out (memory agent's brief): keep tmpfs and journald's runtime journal from being swapped | about 3 on the 7 d average, 12 in s3 (E) | | | | `rate(node_vmstat_pswpout[1d])` |

Checked and left out:

- **realestate test Postgres**: already on tmpfs since 12-05 (#20273); its containers wrote 4-24 KB each tonight (M). Nothing left to cut.
- **Agent scratch clones in `/var/tmp/claude-1000`**: 0-0.08 ops/s in the four windows (M). Not supported by tonight's data.
- **ext4 `commit=` interval**: it is already 60 and has no effect while fsyncs force a commit every 10 s (section 4). Cut 3 is what makes it matter.
- **journald and log files**: journald is volatile; rsyslog wrote 0.17 GB/day and 0.2-0.4 ops/s (M).
- **sqlite settings T3 exposes**: none left (`synchronous = NORMAL` is already set).
- **The 16 command scopes of 3.07 GB each on 12-22/23** (49 GB, 7 GB/day of the 7 d average): command not identified; journald had rotated it out. If it recurs, `cgroup_io_written_bytes_total` of `run-*.scope` above 3e9 finds it again.

## Appendix: files

All under `/var/tmp/devvm-disk-analysis/w/`:

- `writes.bt`, `run.sh`, `analyze.py`, `owners.py`, `meta.py` (+ `region.py`), `ckpt.py`, `metarep.py`, `ckp.py`, `pio.py`, `cgmap.py`, `rq.py`.
- `traces/s1..s4.{txt,report,pio,ds0,ds1,t0,t1}`, `traces/owners.md`, `traces/sy1.txt`, `traces/sy2.txt`, `traces/s3.host0`, `traces/s4.host0`.
- `fs-stats.txt`, `journal-inode.txt`, `sdb-stats.txt` (`debugfs -c` output).

The raw trace files are 12-50 MB each; delete the directory when done.
