# Are agents' tests and builds on the devvm slow because of disk contention?

Partly. Over 28 days, runs of the same command took a median 1.17x longer when the devvm's disk stall was 30-50%, and 1.55x longer above 50%. Those two bands held 11% of runs and 19% of run time. Contention costs roughly 12-18% of agents' foreground test and build time. The larger losses are queueing behind the build gate in bursts (51 hours of waiting in 36 hours) and agents polling their own background jobs (406 hours in 10 days).

Research, 2026-12-30 UTC, for change 8 of `docs/plans/2026-12-30-token-cost-cuts.md`. Read-only apart from two timed test runs. No infrastructure changed.

| Where jobs run | Disk | CPU | Warm cache | Verdict |
|---|---|---|---|---|
| devvm, as today | `sdc` HDD mirror, shared with every VM and etcd | 44 host threads shared by all VMs, 85% busy at p95 | yes, but it lives on the HDD | **keep** |
| Cluster Job with a warm cache volume | the same `sdc` (worker data disks and `proxmox-lvm` PVCs) | the same 44 threads | yes, on the same HDD | no faster; nodes have no room |
| GitHub-hosted runner | GitHub's own SSD | 4 vCPU public, 2 vCPU private | no, but a cold install took 2-13 s | faster for public repos only; private repos are out of free minutes |

I recommend keeping agent jobs on the devvm, with three changes in order: give it the RAM VM 300 freed, move public-repo suites that make kind clusters to GitHub's free runners, and cut polling. Confidence: high that a cluster Job is no faster, medium on the 12-18% share, low on per-suite GitHub timings beyond the one template app measured.

## 1. Command durations against disk pressure

2,557 foreground runs of 101 repeated commands, 2 to 30 December, from `claude.blocks` (tool_use to tool_result). A command key is the project plus the test, build or e2e invocation with paths and numbers removed. Each run's duration is divided by its key's median, then joined to the devvm's 10-minute metrics at the run's midpoint.

| devvm IO stall (`node_pressure_io_stalled`, full) | Runs | Share of run time | Median vs key median | p90 |
|---|---:|---:|---:|---:|
| under 15% | 1,963 | 70% | 0.98 | 2.44 |
| 15-30% | 301 | 11% | 1.05 | 3.65 |
| 30-50% | 208 | 10% | 1.17 | 4.78 |
| over 50% | 85 | 9% | 1.55 | 19.24 |

- **Correlation is weak.** Spearman rank correlation of the duration ratio with IO stall is 0.14 over all runs: builds and type checks 0.20, unit tests 0.08, e2e 0.03.
- **CPU steal matters as much as disk.** Steal correlates at 0.14 too. With steal over 20% (2% of runs) the median ratio is 2.17. The R730's 44 threads run about 104 guest vCPUs and were 54% busy at p50 and 85% at p95 over 7 days. Any placement on this host shares that CPU.
- **Estimate of the cost.** Runs in contended periods (stall at least 15% or steal at least 10%) held 36% of the 38.8 matched hours and ran 6.8 hours over the calm median. Calm runs themselves sit 14% over it from ordinary variance, which leaves roughly 4.7 hours, 12% of the total. I give 12-18% because the key mix changes over the month.
- **Terraform** had too few repeated runs (14) to measure. A 3-resource plan reads about 9 MB (memory 23390); plan time follows the API servers, not the disk.
- **e2e** suites are dominated by their own timeouts. In the warm run below one dev-server test spent 80.6 s and failed.

## 2. Build gate queueing

From `journalctl -t build-gate`, 2026-12-28 20:15 to 2026-12-30 08:30 (the journal holds nothing older).

| | Value |
|---|---|
| Jobs admitted | 2,226, of which 781 waited first |
| Total waiting | 51.2 h |
| Slot time held | 46.2 h of 108.7 h available (3 slots), 43% |
| Worst window | 12-28 23:00 to 12-29 01:00: 28.7 h of waiting in 2 hours |
| Waits with all 3 slots held | 70% |
| Waits with 1-2 holders (IO stall floor of 40%) | 25% |
| Largest holders | `bun run test` 13.0 h over 209 runs; `bun run test:e2e` 11.7 h over 98 runs |

The gate is idle most of the day and saturated in evening bursts of parallel agents. More slots would cut the waits in a burst, but each extra job then runs in the contended bands of section 1, where the IO stall floor already holds a quarter of the waiters.

## 3. Disks, CPU and memory of each placement

| Device | Holds | 7-day busy p50 / p95 | 7-day ops/s p50 / p95 |
|---|---|---:|---:|
| `sdc` HDD RAID1 | devvm root, every k8s node's data disk (containerd layers, emptyDir), `proxmox-lvm` PVCs, etcd, NFS | 32% / 76% | 552 / 1,301 |
| `sdd` SAS RAID1 | Postgres, ClickHouse, Garage, Woodpecker volumes | 14% / 89% | 133 / 906 |
| `sdb` 850 EVO, single disk | k8s worker OS disks (30 GB, written only on container start), HA VM, `nfs-ssd`; 720 of 1,000 GB used | 0% / 1% | 7 / 47 |

- devvm IO stall, full: p50 2.8%, p95 49% over 28 days; p50 7.6%, p95 69% over the last 7. Read await p50 15 ms, p95 66 ms over 28 days.
- Kubernetes workers: memory requests are 88-97% of allocatable on node1-5 and CPU requests 40-92% (`kubectl describe node`, 2026-12-30). A 4 CPU, 8 GB build pod would not schedule on most nodes. Their bulk disk is `local-lvm` on `sdc` (`stacks/k8s-flatcar-workers/main.tf`).
- The homelab GitHub runner (gha-runner pipeline) runs on `woodpecker-agent-builder` in the cluster, so it sits on the same host. GitHub-hosted runners are GitHub's VMs: 4 vCPU and 16 GB for public repos, free; 2 vCPU and 8 GB for private repos, drawn from 2,000 minutes a month (`docs/architecture/ci-cd.md`; GitHub docs).
- The SSD is the only idle disk, but it is one unmirrored consumer drive, and the devvm read cache on it was removed on 2026-12-21 for write wear (about 51 GB a day against a 22.6 GB budget).

## 4. Cold against warm cache, one repo

`viktor/cloud` (TanStack Start on Bun, 2,807 tests in 195 files) at `ac73537`, one run each, under the build gate, 2026-12-30 08:28-08:38 UTC, IO stall under 1% during both.

| Step | Warm: bun's shared cache in `~/.bun` | Cold: empty cache, packages from the network |
|---|---:|---:|
| Shallow clone from Forgejo | 4.1 s | 3.0 s |
| `bun install --frozen-lockfile` | 38.7 s after 55 s in the gate queue; 77 MB read from disk | 12.7 s, no queue; 709 MB written |
| `bun run test` | 265 s after 8 s queued; 1 failure, a dev-server test that took 80.6 s; 170 MB read, 601 major faults | 171 s, 0 failures; 0.1 MB read, 3 major faults |
| CPU time of the tests | 220 s user + sys | 184 s user + sys |
| Total | 308 s, 371 s with queueing | 187 s |

- On this HDD the warm cache was slower. Bun hard-links packages from `~/.bun/install/cache`; finding and reading those files cost random reads on `sdc`, while a cold install fetched 406 packages in under 13 s and left them in the page cache.
- Without the 80.6 s test the warm suite took about 184 s, close to the cold 171 s. The suite used about one core on average, so 2 or 4 vCPU does not limit it.
- For comparison, `viktor/app-template`, public, on GitHub's 4 vCPU runner (last 3 runs): install 2 s, unit tests 11-16 s, e2e 22-23 s, about 45-55 s of fixed cost per job (service containers 13-17 s, Forgejo package check 5-17 s, Playwright install 15-18 s).
- Not measured: cold Go builds and `terraform init`, where a warm cache saves real work. Go's build cache and the shared provider cache are the case where the devvm's warmth counts.

## 5. Options

| Option | What it buys | What it costs | Numbers behind it |
|---|---|---|---|
| A. Keep on devvm, give it VM 300's RAM | fewer re-reads: 69% of devvm page-ins were re-reads of evicted pages (memory 23556) | a stop and start of the devvm; host can spare 4-8 GB (memory 23570) | already step 10 of `docs/plans/2026-12-26-vm300-to-server-2025.md` |
| B. Keep on devvm, raise the gate to 4-5 slots | shorter bursts of waiting (51 h in 36 h) | each job runs slower in a burst; the 40% stall floor still holds 25% of waiters | median 1.17-1.55x at stall over 30% |
| C. Cluster Job with a warm cache PVC | nothing on disk or CPU | pod start, checkout sync, a new runner to keep | same `sdc` and threads; node memory requests 88-97% |
| D. GitHub-hosted, public repos | own SSD and CPU, free; also takes kind clusters off `sdc` (6-24 write ops/s, `docs/research/2026-12-27-devvm-disk/writes.md` cut 3) | push and wait for a remote run, about 50 s of fixed cost per job | cold install 2-13 s |
| E. GitHub-hosted, private repos | the same | money past 2,000 minutes a month | agents held gate slots about 30 h a day, roughly 1,800 minutes a day; October used the whole allowance and November 1,700 by the 26th |

Recommendation: A now, then D for infra's kind-cluster suites (`tests/cloud-calico`, `cloud-access`, `kured-gate-admission`), then a separate look at polling. Leave the gate at 3 slots until A has landed and section 1 is measured again. C and E are not worth building.

What would change this: if, after A, the median ratio at stall over 30% stays above 1.15, or a cold Go build or `terraform init` measured on a GitHub runner beats the warm devvm, D widens to more public repos.

## Appendix: method

- Durations: `claude.blocks`, Bash `tool_use` joined to the first `tool_result` with the same `tool_use_id`; `run_in_background` calls and commands containing `sleep`, `until`, `tail -f`, `journalctl`, `grep -` or `wait` excluded; durations 2 s to 1 h; keys with at least 8 runs. 2,557 of 2,818 runs had all metrics at their midpoint.
- Metrics: `homelab metrics query` subqueries at 10 minutes over 30 days: `node_pressure_io_stalled_seconds_total`, `node_cpu_seconds_total` (steal, busy), `node_disk_read_time_seconds_total` over `node_disk_reads_completed_total` for the devvm `sda`, `node_disk_io_time_seconds_total` for host `sdb`, `sdc`, `sdd`.
- Gate: admit, wait and release events by pid; waiting is the `wait_s` on admit; holders at a wait counted from admits minus releases, gone and signalled.
- The 406 h polling and other agent wall-time figures come from the plan's 10-day study, not this one.
- Timed runs: `/usr/bin/time` around each step, in `/var/tmp`, warm first then cold, never in parallel. Scratch data in `/tmp/bcr` was not kept.
