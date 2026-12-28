# Devvm disk operations: who reads, who writes, what to cut (2026-12-27)

Viktor asked for a deep analysis of the devvm's disk use after the 2026-12-27 agent IO stall. These three read-only investigations count operations per second, because ops are what limits the R730's shared HDD pair (`sdc`). They extend `docs/research/2026-12-27-r730-iops/`, which covered the Kubernetes nodes. Paths under `/var/tmp/devvm-disk-analysis/` point to scratch trace data from the session and are not kept.

| File | Question | Answer in one line |
|---|---|---|
| `writes.md` | What writes to the devvm's disks | T3's sqlite checkpoints (18-28 ops/s on `sdb`), ext4 metadata from file churn (16-41 ops/s on root), kind clusters from infra tests, the Langfuse hook's 36 MB state file |
| `reads.md` | What reads, and why it misses the page cache | agents' commands (56% over 24 h); 69% of page-ins are re-reads of evicted pages, because the cache is small and 46% of it is charged to dead per-command cgroups |
| `stack-and-schedule.md` | Which settings and scheduled jobs waste ops | two weekly fstrims, swap on the HDD with zswap off, hourly disk walks; scheduler, readahead, mount options and caps are fine |
| `hour-profile.md` | When the disk is busy | 09-16 and 20-01 UTC; quietest 05-08 UTC |

## Totals, last 24 h

| | reads | writes |
|---|---|---|
| devvm guest ops/s (root + T3 data) | 82.6 | 42.1 |
| host ops/s on `sdc` from the devvm | about 100 | 74 (22% of `sdc`'s 332) |
| prior days, guest, daily average | 8-69 | 12-49 |

On the host, a write costs `guest ops + guest bytes / 64 KiB` operations, because the thin pool splits requests at its 64 KiB chunk (`writes.md` section 2). So bytes count as well as ops.

## Cuts, ranked

Savings are estimates in host ops/s, each with a verification step in its file.

| # | Cut | Saves | Effort | File |
|---|---|---|---|---|
| 1 | Free RAM for the page cache: age out `/tmp` scratch (5.5 GB in tmpfs, wizard's 4 GiB swap allowance full), one shared `workspace-mcp` and `phpipam-mcp` per user instead of 13 copies each | 10-20 reads | low to medium | reads 4.1 |
| 2 | T3 upstream: checkpoint the sqlite every few minutes instead of every 20-35 s; larger sqlite cache | 7-13 writes, 3-6 reads | upstream | writes 5.1, reads 4.5 |
| 3 | Reuse one kind cluster per session in `tests/cloud-calico`, `cloud-access`, `kured-gate-admission`, or run them on GitHub Actions | 6 writes average, 24 on busy days | medium | writes 5.2 |
| 4 | One cgroup per agent conversation in `claude-command-scope`, so shared files stop being charged to dead per-command cgroups | 5-15 reads | medium | reads 4.2 |
| 5 | zswap on, and journald's tmpfs journal kept out of swap; agents search Loki instead of full `journalctl` scans | 3-8 reads, 3-6 writes | low | stack, reads 4.3 |
| 6 | `devvm.yml` stops checksumming 140 MB of tool archives on each of its ~13 daily runs | 3-5 reads | low to medium | reads 4.4 |
| 7 | Per-session Langfuse state (`CC_LANGFUSE_STATE_DIR`) instead of rewriting one 36 MB file per agent turn | 2-5 writes | small to medium | writes 5.4 |
| 8 | promtail `positions.sync_period: 60s`, so `commit=60` can batch the ext4 journal | 1-4 writes | trivial | writes 4 |
| 9 | Hourly `systemd-tmpfiles-clean` sweeps only `/tmp`; plocate prunes `node_modules` and caches and runs at 05:00; low IOWeight for `t3-provision-users` and `devvm-cleanup` | 2-4 reads | low | stack |
| 10 | Host fstrim moved from Sun 22:17 to 05:30 UTC: tonight it ran 46 min with thin metadata at 200-300 writes/s, the devvm's reads 15-37 ms slower | evening latency | low | stack |
| 11 | Docker's data root on its own filesystem, so each container teardown stops syncing the root filesystem | 1-5 writes at churn | medium | writes 4 |

Done the same night: the guest weekly fstrim is disabled (`playbooks/devvm.yml`, tag `fstrim`). It trimmed under the 60 MB/s write cap and kept the devvm stalled 74-86% for 25 minutes each week.

Left as they are, measured as not limiting: guest IO scheduler, queue depths, readahead, ext4 mount options, barriers, `vm.dirty_*`, QEMU aio and cache mode, the QEMU caps and iocost. Not recommended: the SSD read cache, removed on 2026-12-21 for wear; fewer worktrees alone, since bun repos already share `node_modules` by hardlink.
