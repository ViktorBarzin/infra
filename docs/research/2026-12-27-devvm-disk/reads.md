# What reads from the devvm's disks, why it misses the page cache, and what would cut it

Goal: cut read operations per second that the devvm (VM 102) sends to the R730's shared HDD pair (host sdc). Read-only investigation, 2026-12-27 23:23-23:50 UTC. Scripts and raw output: `/var/tmp/devvm-disk-analysis/reads-work/`. Every number is marked **(m)** measured or **(e)** estimated.

## Answer

- Over the last 24 h the devvm read **82.6 disk reads/s (m)** (sda + sdb), against 8-69/s on each of the six days before and 46/s over 30 days (m). Average read latency on sda was **51.9 ms (m)** over 24 h against 26.1 ms over the prior week (m). io PSI full averaged 34.6% over the 24 h, 3.6% over the day a week ago (m).
- **Who**: agents' Bash commands. Every Claude Bash call runs in its own `run-*.scope` under `user@1000.service/app.slice` (`claude-command-scope`). That cgroup made **52.7 of 93.4 dm-level reads/s (56%) over 24 h and 62% over 7 days (m)**, and 91-95% of read bios in the two busiest live samples (m). Next: T3's sqlite on sdb 9.6/s, system timers and services about 10/s, ssh login sessions (mostly `ansible-playbook devvm.yml` over ssh) 6.5/s, T3's agent processes 7.7/s, containers 5.6/s (m, 24 h).
- **What**: node_modules files (19-41% of estimated read ops in the build-heavy samples), the Go build and module caches (13-30%), npm/bun/pip caches (3-23%), tool archives that `ansible` checksums (74% of the pages read in one sample), git packs, Chrome and its Mesa libraries on a browser start, the T3 sqlite (2-4%), and swap-ins of the volatile journal when an agent runs a full `journalctl` scan (up to 180/s) (m).
- **Why they miss the cache**: these files have been read before. In a 10.5-minute trace, **69% of the pages that reads brought into the page cache had a shadow entry (m)**. A shadow entry means the page had been in the cache and was evicted. Three things push those pages out (m unless marked):
  1. The page cache is small: 8.6 GiB of file pages on a 31.3 GiB box. Anonymous memory takes 11-12 GiB and tmpfs/shm 2.7 GiB, and Prometheus shows shm peaking at 13.3 GiB in the last 24 h, when file cache fell to 2.8 GiB and reads rose to 159/s.
  2. Pages are charged to a cgroup that dies a few seconds later. **46% of the page cache (3.9 of 8.6 GiB) belongs to 1,943 dying memcgs**, mostly finished agent commands. The kernel's own refault counter saw only **12% of the shadow-bearing read page-ins (m)**. That fits MGLRU, which ignores a refault when the page comes back in a different memcg than the one it was evicted from. So the kernel never learns that `go-build`, `node_modules` and the toolchains are a working set (mechanism **(e)**, read from the 6.8 source and not traced to the line).
  3. Wizard's slice has used its whole 4 GiB swap allowance (4095 of 4096 MiB). Most of it is stale tmpfs scratch in `/tmp`, which holds 5.6 GB, 2.2 GB of it repo clones from 12-26. Reclaim in that slice can therefore take only file pages.
- **Biggest cuts (e)**: (1) keep RAM for the cache: clean or cap `/tmp` scratch and share the per-session MCP servers, about 4 GiB freed (e); (2) charge agents' shared files to long-lived cgroups; (3) keep the volatile journal out of swap and send agents to Loki for journal searches; (4) stop `devvm.yml` runs from re-reading 140 MB of tool archives, 13 runs a day (m); (5) T3 sqlite residency. Together these are estimated at 25-50 reads/s of the 24 h average. That estimate is not measured; the "how to verify" column says how to measure each one.

## 1. Who reads

### History by cgroup (cgroup_io_read_ios_total, dm-0 level, reads/s)

Root LV only: the exporter reads `io.stat` for dm-0 and its PV and leaves out sdb (T3 data), which is listed separately.

| cgroup | 1 h | 24 h | 7 d | 30 d |
|---|---|---|---|---|
| all (`/`) | 125.5 | 92.7 | 55.2 | 58.0 |
| wizard `user@1000.service` (agent Bash commands, `run-*.scope`; lobby services) | 61.6 | 52.3 | 34.2 | 11.6 |
| wizard login sessions (`session-*.scope`: ssh, vscode-server, ansible over ssh, tl-reconcile apt) | 30.6 | 6.4 | 2.5 | 1.1 |
| `t3-serve@wizard/agents` (claude, MCP servers, hooks) | 3.8 | 7.7 | 3.6 | 4.5 |
| `t3-serve@wizard/server` (root LV only) | 7.2 | 4.1 | 3.3 | 1.4 |
| system services other than T3 | 13.4 | 9.9 | 6.9 | 11.2 |
| `docker.slice` | 1.9 | 5.6 | 2.3 | 7.7 |
| other users (emo, ivanpetrov, ...) | 1.1 | 2.8 | 1.5 | 2.6 |
| sdb (T3 data disk, from node_disk) | 11.3 | 9.6 | | |

All (m). Notable system units, 24 h / 7 d: `t3-provision-users` 2.3 / 1.6, `docker.service` 1.8 / 0.8, `containerd` 1.2 / 0.5, `systemd-tmpfiles-clean` 0.9 / 0.4, `claude-sessions-ingest` 0.9 / 0.9, `devvm-cleanup` 0.7 / 1.4, `agent-pool-fallback@wizard` 1.3 / 0.2 (m). The 30 d column includes the days with the SSD read cache (to 12-19), where dm-0 reads exceed disk reads.

### Daily, last 14 days (reads/s)

| days ago | disk (sda+sdb) | dm-0 total | wizard agent cmds | wizard ssh sessions | T3 agents | T3 server | system other | docker | io PSI full | swap-ins/s |
|---|---|---|---|---|---|---|---|---|---|---|
| 0 (12-27) | 82.6 | 93.4 | 52.7 | 6.5 | 7.7 | 4.2 | 10.0 | 5.6 | 34.6% | 4.7 |
| 1 | 23.0 | 26.7 | 19.5 | 0.5 | 0.8 | 1.4 | 3.1 | 0.2 | 12.0% | 0.7 |
| 2 | 8.2 | 7.3 | 3.8 | 0.7 | 0.1 | 0.3 | 1.8 | 0.3 | 2.7% | 0.3 |
| 3 (12-24) | 69.1 | 108.5 | 93.3 | 0.8 | 3.2 | 1.8 | 6.6 | 1.6 | 11.8% | 44.5 |
| 4 | 21.7 | 37.1 | 12.1 | 0.9 | 3.0 | 1.8 | 10.6 | 6.6 | 9.3% | 0.2 |
| 5 | 46.4 | 50.1 | 26.8 | 4.9 | 3.3 | 4.3 | 7.4 | 1.4 | 12.1% | 3.9 |
| 6 | 42.2 | 41.2 | 18.9 | 3.5 | 4.3 | 7.6 | 5.4 | 0.1 | 7.9% | 3.2 |
| 7 | 15.1 | 13.1 | 7.8 | 0.5 | 0.2 | 0.3 | 3.4 | 0.3 | 3.6% | 0.2 |

All (m). The load tracks agent activity: in the idle hours 15-18 h ago the box read 1-3/s (m, hourly table in `reads-work/hourly24.txt`). Swap-ins are pages, not IOs (page-cluster 3 reads up to 8 pages per IO).

### Live samples (bpftrace, 50 s each)

| sample (UTC) | disk r/s sda / sdb | read bios/s by owner | top programs (read bios or requests in 50 s) |
|---|---|---|---|
| T1 23:27:30 | 174 / 8 | agent cmds ~69, containerd 41, throttled bios re-issued by kworker 37, ssh sessions 27 (tl-reconcile apt, ansible), T3 sqlite 8 | containerd 2,069, kworker 1,900, dpkg 777, link 730, python3.12 552, bun ~1,400, WorkerThread (T3) 404 |
| S2 23:33:07 | 202 / 5.7 | agent cmds 236 (91%), ssh ansible 16, T3 sqlite 5.7 | node (tsc, vite) 1,927, libuv 1,538, pip 1,618, python3 1,334, biome 1,064, journalctl 980, git 907, link 884, bun 849, go 639 |
| S3 23:35:04 | 233 / 6.0 | agent cmds 222 (95%), T3 sqlite 6.2, ssh 2.6 | rolldown (vite build) 2,357, node 1,867, journalctl 1,599, go 1,378, link 1,240, libuv 779 |
| S4 23:48:37 | 134 / 5.5 | agent cmds 81 (45%), T3 agents 45 (Chrome start), `t3-provision-users` 40, T3 sqlite 5.9 | git 2,341, chrome 1,793, journalctl 1,116, bun 1,057 |

All (m). 98% of T1's requests did not follow the previous one on the disk, and 79% were 4-8 KiB (m). The workload is small random reads, so the IO count matters more than the byte count. The commands behind the top S2/S3 scopes: `bun run typecheck` (tsc) in `jobs/.worktrees/thread-actions`, `npm ci` + `npx biome lint`, `homelab work land` running `vite build` in `realestate-crawler/.worktrees/wal-writes`, `bun test` under ivanpetrov via sudo, `git log -S` over infra, and `journalctl --since 2026-12-22` / `journalctl -g` full scans.

## 2. What files

Estimated read ops per file class. The trace counts a new op whenever the page does not follow the last page of the same file, or every 32 pages (128 KiB readahead).

| file class | S2 ops | S3 ops | S4 ops | S1 pages |
|---|---|---|---|---|
| node_modules (main + worktree checkouts) | 37% | 41% | 10% | 7% |
| Go build cache `~/.cache/go-build` | 12% | 22% | 0% | 1% |
| Go module cache + toolchains `~/go/pkg/mod` | 4% | 8% | 0.4% | 0% |
| npm cache (`_cacache`, `_npx`) | 9% | 1.5% | 0% | 0% |
| python site-packages (pip) | 11.5% | 3% | 0% | 1% |
| bun install cache | 2% | 1% | 13% | 0.3% |
| git objects and packs | 8% | 0.1% | 16% | 0.5% |
| T3 `statev2.sqlite` (sdb) | 3.2% | 3.6% | 2.4% | 0.8% |
| Chrome `/opt/google/chrome` + `/usr/lib` (libLLVM, vulkan) | 0.2% | 1.3% | 47% | 0.2% |
| tool archives in `/usr/local/lib` (tofu zip, helm, kubelogin, fj, beads) | 0% | 1% | 0.2% | **74%** |
| estimated ops/s | 178 | 166 | 92 | (pages 281/s) |

All (m), classified from dentry names. The estimate does not include ext4 metadata reads (directories and inode tables, through the block device's cache). In T1 those were 3,400 pages, mostly from bun, pip and git (m).

Single files with the most estimated ops: `statev2.sqlite` 109-301 per 50 s in every sample; the Go 1.26.0 `link` binary 195; Chrome 1,301 on one start; `libLLVM.so.20.1` 536; TypeScript `_tsc.js` 87 (a 6 MB file read in pieces); rolldown's native binding 227 (m).

### Specific readers

- **ansible `devvm.yml`** (agents' `--check` and apply runs): 13 full runs in 24 h, counted from journal entries for the per-run `stat` of `managed-settings.json` (m). In T1 one run read 67 MB `tofu_linux_amd64.zip`, 15 MB `forgejo-cli` tarball, `kubelogin`, the `helm` and `beads` tarballs and `terragrunt` to checksum them: 74% of the sample's pages (m). It runs over `ssh localhost`, so it lands in `session-*.scope` and outside the build gate.
- **journalctl full scans**: the journal is volatile (`Storage=volatile`, `RuntimeMaxUse=512M`, from `playbooks/files/devvm/journald-volatile.conf`) and holds 483 MB in `/run/log/journal` (m). Under memory pressure its tmpfs pages go to the swapfile on the root LV. During 23:40:15-23:42:45, swap-ins ran at 100-180 pages/s, all from two agent scopes running `journalctl --since 2026-12-22` and `journalctl -g run-r...` (m, `swapin.txt`). `journalctl` also appeared with 980-1,599 read bios per 50 s in S2-S4 (m). The devvm journal is already in Loki (`{job="devvm-journal"}`).
- **T3 sqlite**: `statev2.sqlite` is 4.87 GB with a 134 MB WAL; 4.5% (216 MB) of it was in the page cache (m, `vmtouch` residency, no content read). T3's `WorkerThread` read sdb at 5.5-8 r/s in every sample (m). This supports #19596 (cold random reads when a thread opens). I did not check T3's sqlite `cache_size` or `mmap_size`: the local t3code clone dates from 2026-08.
- **Chrome starts**: a Chrome start in S4 read the `chrome` binary (1,301 ops) and Mesa/LLVM libraries (853 ops) in 50 s; 99% of those pages had been cached before (m). `t3-preview-pin` (vmtouch `-l`, 0.65 GB locked) pins `chrome-headless-shell` and fonts, not `/opt/google/chrome` or `libLLVM` (m).
- **`t3-provision-users`**: 40 reads/s during S4 (bun cache, `usermod`), 2.3/s averaged over 24 h (m).
- **Swap overall**: 4.7 swap-in pages/s over 24 h, 44.5/s on 12-24 (m).

## 3. Why reads miss the cache

### Memory at 23:25 UTC (m)

| | GiB |
|---|---|
| MemTotal | 31.3 |
| anonymous (AnonPages) | 11.0-12.2 |
| file LRU (active 6.0 + inactive 2.7) | 8.6 |
| shmem/tmpfs in RAM | 2.7-2.9 |
| slab (3.0 reclaimable) | 3.8 |
| mlocked (vmtouch pins) | 0.75 |
| free | 2.0-3.0 |
| swap used | 5.3 of 14.0 (processes 1.0, rest tmpfs) |

24 h ranges (m): file cache hourly average 2.8-13.9 GiB, shmem up to 13.3 GiB, anon up to 17.0 GiB, MemFree down to 0.22 GiB. The hour when shmem averaged 11.3 GiB (about 13:00 UTC) had a 2.8 GiB file cache, 159 reads/s and 66% io PSI full (m).

Largest anonymous users (RssAnon, m): node main threads (T3 server, vite, tsc, expo hub) 2.1 GB in 12 processes; wizard's claude 1.9 GB in 20; **`workspace-mcp` 1.5 GB in 13 copies**; T3 server 1.3 GB; emo's claude 0.8 GB; **`phpipam-mcp` 0.5 GB in 13 copies**; mysqld in docker 0.4 GB. `/tmp` (8 GB tmpfs) holds 5.6 GB, of which `tv-dlhd` 1.1 GB and `tv-seir` 1.1 GB are repo copies from 12-26, plus `tmp.cOrWFCkj4o` (npm, 0.7 GB) and `zr` (0.55 GB) (m).

### Re-reads, not first reads (m)

10.5-minute trace (23:36:47-23:47:17), pages that `read()` or a page fault brought into the page cache:

| | value |
|---|---|
| read page-ins | 405,173 (643 pages/s) |
| with a shadow entry (evicted earlier) | 278,531 = **69%** (32-99% per 30 s interval) |
| kernel `workingset_refault_file` over the same window | 53.6 pages/s, which is **12%** of the 442/s with a shadow |
| read bios dm-0 + sdb | 251/s |
| swap-ins | 48 pages/s (100-180/s during the journal scans) |
| reclaim | direct 1,606 pages/s average, in bursts up to 13,096/s; kswapd 0 |

Per class in S3, the share of read page-ins that had a shadow: go-build 100%, npm cache 100%, tool archives 100%, Go module cache 98%, node_modules 71-78%, T3 sqlite 99% (m). Within a 50 s window only 0.6-1.5% of pages were read twice (m), so short loops are not re-reading data. The re-reads span minutes to hours, which is cache retention.

Direct reclaim ran while 2-6 GiB was free and kswapd was idle (m). The reclaim therefore came from cgroup limits, not from a global memory shortage: a 6G per-command scope, a container limit, or wizard's slice. A 40 s tracepoint run caught no reclaim, so the exact cgroup is **not identified**.

### Page cache charged to dying cgroups (m)

From `/sys/kernel/debug/lru_gen` at 23:38:

| memcgs | file pages | anon/tmpfs |
|---|---|---|
| 218 live | 4.66 GiB | 12.66 GiB |
| 1,943 dying (`run-*` scopes 1,774; ssh sessions 80) | **3.91 GiB** | 1.89 GiB (tmpfs written by finished commands) |

The kernel reports 2,066 dying cgroups (`cgroup.stat`). The oldest page generation in the T3 server and agents memcgs (4 GiB `MemoryLow`) is 11,250 s old. In agent command scopes it is 92-6,800 s (m).

Why this matters (e): a shared file (go-build entry, `node_modules` file, toolchain binary) is charged to the scope of the command that first read it. That scope ends seconds later. As far as I can read the 6.8 MGLRU code, an offline memcg goes to the oldest bin of the memcg LRU, so its pages are reclaimed first. A refault into a different memcg is not counted and not promoted, which matches the 12% figure above. The result: the files that every build reads are among the first evicted, and the kernel never promotes them. I did not trace this mechanism to the kernel line on this box. The 46% share and the 12% counter ratio are measured.

### Memory floors and quotas (m)

- `MemoryLow`: `user.slice` 17 GiB, `system.slice` 7 GiB, each `user-<uid>.slice` 8 GiB (5 users), `system-t3-serve.slice` 5 GiB, `t3-serve@wizard` 4 GiB. The two top-level floors sum to 24 of 31.3 GiB. `user.slice` `memory.events low` is 5.3 M since boot, so reclaim breaks the floors often.
- `user-1000.slice`: `MemoryMax` 24 GiB (hit 3,533 times, 4 OOM kills since boot 40 h ago), `memory.swap.max` 4 GiB with **4,095 MiB used**. Wizard's tmpfs and anon can no longer go to swap, so any reclaim inside his slice takes page cache.

### Worktrees and duplicated content (m)

- 84 extra git worktrees across 32 repos (`git worktree list` per repo): infra 29, terminal-lobby 11, realestate-crawler 11, claude-agent-service 4, app-kit 4, then 3 or fewer.
- bun repos already share `node_modules` by hardlink: `typescript/lib/_tsc.js` in `jobs` and its worktree is one inode with 23 links; `react-dom` in realestate-crawler has 19 links. Their node_modules misses come from eviction, not from duplication.
- npm repos do not share: terminal-lobby `frontend-v2` uses `package-lock.json`, and each of its 5 checkouts with `node_modules` has its own copy (link count 1).
- Go: system go is 1.22.2 with `GOTOOLCHAIN=auto`, and `~/go/pkg/mod` holds 7 toolchains (1.23.6, 1.24.0, 1.25.0, 1.26.0, 1.26.10, 1.26.11, 1.26.12). Build-cache entries are keyed by toolchain, so modules on different Go versions do not share compiled standard-library packages.
- Worktree checkouts duplicate source files. Bun hardlinks the bulk, so fewer worktrees alone would save little. This narrows the 2026-09 finding (#12517).

## 4. Cuts, ranked by estimated read ops/s saved (24 h average 82.6 disk r/s)

| # | cut | est. saving | effort, risk | affects | how to verify |
|---|---|---|---|---|---|
| 1 | **Free RAM for the page cache.** (a) Clean `/tmp` scratch: a `systemd-tmpfiles` age rule for directories in `/tmp`, for example 12 h, and a smaller tmpfs, or send agents' repo copies to disk (`/var/tmp`, which costs writes). That frees about 2.7 GiB of RAM and most of wizard's full 4 GiB swap allowance. (b) Run one shared HTTP instance of `workspace-mcp` and `phpipam-mcp` per user instead of a stdio copy per session: about 1.8 GiB. | 10-20 r/s (e), more in bursts: 69% of read page-ins are re-reads, and +4 GiB is +50% page cache | low for (a); medium for (b) (MCP config in `agent-mcp-sync`) | all agents | file LRU size and `node_disk_reads_completed_total` at matched load; refault share with `refault.bt` |
| 2 | **Charge shared reads to long-lived cgroups.** Give `claude-command-scope` one scope per conversation instead of one per Bash call, keeping the 6G cap and `OOMPolicy=continue`. Or warm the hot read-only sets (Go toolchain, go-build, bun/npm caches, `/opt/google/chrome`, `libLLVM`) from a long-lived unit such as `t3-preview-pin`. | 5-15 r/s (e) | medium. A per-conversation cap is shared by that conversation's parallel commands, which weakens the per-command isolation `claude-command-scope` describes. Test on one user first. | agents | dying-memcg file share in `lru_gen` (now 46%); kernel refault counter against the `refault.bt` shadow count (now 12%) |
| 3 | **Keep the volatile journal out of swap.** `MemorySwapMax=0` on `systemd-journald.service` (512 MB cap) or `Storage=persistent` on sdb; steer agents to Loki `{job="devvm-journal"}` for searches older than an hour, for example with a PreToolUse hint on `journalctl` without `-u` or `--since`. | 2-4 r/s average (e); removes 100-180 swap-in/s bursts (m) | low; up to 0.5 GB of RAM held | agents, operators | `pswpin` rate; `swap_read_folio` by comm during a `journalctl -g` |
| 4 | **Stop `devvm.yml` re-reading tool archives.** Check installed versions (`creates:`, a version stamp) instead of checksumming 67 MB `tofu` zip, `helm`, `kubelogin`, `forgejo-cli`, `beads` and `terragrunt` on every run. Run `--check` only when the playbook changed. | 3-5 r/s (e); ssh-session cgroups were 6.5 r/s over 24 h with 13 runs (m) | low to medium, playbook edit | agents landing infra, Viktor | `session-*.scope` read ios per run; T1-style trace during one `--check` |
| 5 | **T3 sqlite residency.** Ask upstream for a larger `cache_size` or `mmap_size` (#19596), or archive old threads to shrink the 4.87 GB file, of which 4.5% is cached. | 3-6 r/s on sdb (e); sdb was 9.6 r/s over 24 h (m) | medium, upstream | every T3 user | sdb read rate; `vmtouch` residency of `statev2.sqlite` |
| 6 | **Daily and system jobs.** `t3-provision-users` (2.3 r/s over 24 h, bursts of 40/s; skip users whose state did not change), `devvm-cleanup` (1.4 r/s over 7 d, find/du), `systemd-tmpfiles-clean` 0.9, `claude-sessions-ingest` 0.9. | 2-4 r/s (e) | low | none in daytime | per-unit `cgroup_io_read_ios_total` |
| 7 | **One Go toolchain.** Install one current Go system-wide and align modules to it, instead of 7 auto-downloaded toolchains. | 0.5-2 r/s (e) | low; module go.mod changes | Go repos | go-build ops in a trace during `go build` |
| 8 | **npm repos to hardlinked installs** (terminal-lobby to bun or pnpm). | 0.5-2 r/s (e) | medium per repo | terminal-lobby | inode link counts across worktrees |

Not recommended:
- **Readahead tuning.** 79% of requests are 4-8 KiB random reads (m); `read_ahead_kb` 128 does not change their count.
- **Fewer worktrees as a read fix by itself.** bun repos already share node_modules inodes (m).
- **The SSD read cache.** It cut read latency to 2-3.5 ms p50 but wore the 850 EVO at 51 GB/day, and Viktor removed it on 2026-12-21 (#21518). It hides the misses and does not remove them.

Mitigations already present, for context: the build gate (3 slots, 1 above 40% PSI) and `devvm-io-guard`. In T1, 20% of read requests were bios that io.max held back and a kworker issued later (cgroup id 1) (m).

## Method

- History: `homelab metrics query`. Per cgroup: `sum by (cgroup) (increase(cgroup_io_read_ios_total{job="devvm"}[24h]))`, also for 1h, 7d and 30d (`cg_*.json`). Long-lived parent cgroups only: the `(departed)` buckets double-count on `increase()`. Daily: `sum(rate(node_disk_reads_completed_total{job="devvm",device=~"sd[ab]"}[1d] offset Nd))`, `rate(node_pressure_io_stalled_seconds_total{job="devvm"}[1d])`, `rate(node_vmstat_pswpin{job="devvm"}[1d])`. Hourly 36 h: `hourly24.txt`. Some hours show 0 for every series; those are missing data, not idle hours.
- Block level (T1, `reads.bt`): `tracepoint:block:block_rq_issue` for read rwbs, by comm, dev and cgroup id, with sequential/random against the previous request's end sector, plus `kfunc:page_cache_ra_unbounded` by file and `kprobe:filemap_add_folio`.
- Attribution (S1-S4, `reads2.bt` through `run2.sh`): `kprobe:submit_bio_noacct` for reads to dm-0 (252:0) and sdb (8:16) at first submit, before io.max throttling, keyed by the task's cgroup names. `kprobe:filemap_read`/`filemap_fault` set the file per thread; `kprobe:filemap_add_folio` counts pages and estimated ops per dentry path (6 levels); `kprobe:workingset_refault` inside a read counts page-ins with a shadow entry; `kprobe:swap_read_folio` counts swap-ins. Classification: `an3.py`, `rf.py`, `cgcat.py`.
- Refault series (`refault.bt`, 21 x 30 s) next to `/proc/vmstat` and `/proc/meminfo` every 30 s (`refault_vm.txt`).
- Swap-in owners: `kprobe:swap_read_folio { @[comm, cgroup parent, cgroup leaf] = count() }`, 25 s.
- Memory: `/proc/meminfo`, cgroup `memory.stat`, `memory.low`, `memory.events`, `/sys/kernel/debug/lru_gen` (`lru_gen_2.txt`), RssAnon/VmSwap per process from `/proc/*/status`.
- Files: `vmtouch` (residency only) on named files, `stat` link counts, `git worktree list` per repo under `~/code`, `du -sx` on the `/tmp` tmpfs only.

## Caveats

- The traces ran at night while about 10 agent sessions worked. They show the composition of a busy period, not a typical day. The 24 h and 7 d cgroup numbers carry the ranking.
- My own work added reads: the four traces, a `git worktree list` sweep over 147 directories (about 2 min), and two `journalctl --since -24h` queries at 23:44-23:46 that swapped in journal pages. The 23:40-23:43 swap-in burst came from other agents' scopes (m), not from mine.
- The estimated ops per file count discontinuous page runs. They undercount ext4 metadata reads and do not see merged requests. Trust shares over absolute values. `@seen` and the auto-printed maps appear twice in the raw files; the scripts parse the first copy.
- The 1:1 link from refault to a cache hit is optimistic: a larger cache helps only pages whose reuse distance fits in it. Savings in section 4 are estimates and need the A/B checks listed.
- I did not identify which cgroup limit drove the 23:38-23:46 direct reclaim, and I did not check T3's sqlite pragmas.
