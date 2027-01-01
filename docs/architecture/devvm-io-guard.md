# Devvm disk guard

The devvm's disk is a slice of the Proxmox host's one spinning drive, `sdc`, which also holds etcd for the Kubernetes cluster. Read load from the devvm reaches etcd's write-ahead log directly. These pieces keep agent disk work from stalling it:

- `devvm-io-guard`, a root daemon that watches IO pressure and throttles, then stops, read-only scans while the disk is saturated. As a last step it stops the T3 thread that reads most of the disk.
- `scan-guard.py`, a hook that runs before each shell command of Claude Code and Pi and blocks the known whole-disk, whole-transcript and whole-T3-log scan shapes before they run, and a test Postgres that would keep its data on the disk.
- `devpg`, the helper that hook points to: a throwaway Postgres with its data in RAM.
- `idle-container-reaper` and `orphan-reaper`, hourly root timers that stop containers idle for 12 hours and leftover dev servers and Terraform providers, so their memory goes back to the page cache: [Leftover reapers](#leftover-reapers).
- `tests/lib/apiserver.sh` in infra, a bare Kubernetes API server for the tests that used kind clusters.
- iocost, the kernel's IO cost controller, switched on by `devvm-iocost.service` on 2026-12-27, so cgroup IO weights decide who gets the disk when it is saturated.
- The build gate, which runs at most 3 heavy builds and tests from agents at once: [devvm-build-gate.md](devvm-build-gate.md).
- Two 1 GiB RAM disks that hold the Go builds of agent-evals runs, added on 2026-12-26: [devvm-agent-evals-scratch.md](devvm-agent-evals-scratch.md).

Both were added on 2026-10-11. The guard logged without acting until 2026-10-12, when it was switched to enforcing after about 5 hours of log-only data instead of the three days first planned. Setting `devvm_io_guard_dry_run: 1` in `playbooks/devvm.yml` puts it back in log-only mode.

## Background

On 2026-10-11 etcd WAL fsync p99 reached 8.2 s twice, at 07:12–07:32 and 14:25–17:45 UTC. Both times the devvm read 200–500 IOPS from `sdc`. In the morning a subagent ran `xargs grep` six times over all 7.6 GB of `~/.claude/projects` transcripts. In the afternoon about 80 parallel sessions were running docker builds, `npm ci`, test suites, `tg plan`, `find /` and `du`. kube-state-metrics restarted 56 times, and each restart fired about 9 false critical alerts.

The existing limits did not engage for this load:

| Limit | Why it did not engage |
|---|---|
| QEMU read cap on VM 102, 400 IOPS | The spindle sustains about 227 read IOPS, so the cap is above what the disk can deliver |
| `devvm-io-fairshare`, `io.max` per user | Caps only when two or more users are active and devvm reads averaged over 15 ms in the last interval. Shares divide 400 riops. A lone user is uncapped |
| `io.latency` | Not compiled into the guest or the Proxmox kernel |

Since 2026-12-17 T3's databases sit on their own HDD volume (`docs/runbooks/devvm-t3-data.md`). Every root LV read waits on `sdc`: the SSD read cache that ran from 2026-12-17 to 2026-12-19 was removed on 2026-12-21.

```mermaid
flowchart LR
  P["/proc/pressure/io<br/>full avg10"] -->|"> 0.5 for 20 s"| T["Stage 1: clamp<br/>login slices<br/>to 100 riops total"]
  T -->|"still > 0.5 after 30 s"| K["Stage 2: stop the top read-only scanner"]
  K --> M["note appended to the command's output<br/>+ journald line"]
  T -->|"reads <= 15 ms for 60 s,<br/>or avg60 < 0.2 for 60 s"| R["release; fairshare re-applies its own caps"]
  F["devvm-io-fairshare (2 min timer)"] -.reads /run/devvm-io-guard/clamp.-> T
  H["scan-guard.py PreToolUse hook"] -->|"before the command runs"| X["blocks transcript and T3 log scans,<br/>du/find/grep -r on /, ~ or a home,<br/>also through loops and scripts,<br/>NAS walks of /volume1 over ssh,<br/>docker run postgres"]
```

## iocost

Source: `playbooks/files/devvm/devvm-iocost`, unit `devvm-iocost.service` (oneshot, `RemainAfterExit`). At start it finds the whole disk under `/` (dm-0, then sda3, then sda, `8:0`) and writes two root cgroup files:

```
io.cost.model  8:0 ctrl=auto
io.cost.qos    8:0 enable=1 ctrl=user rpct=95.00 rlat=100000 wpct=95.00 wlat=200000 min=50.00 max=100.00
```

The kernel's auto model for this disk is `rrandiops=370 wrandiops=378`. With the target set, the kernel slows the whole disk to as low as 50% of the model's rate while the 95th percentile read takes over 100 ms or write over 200 ms, and divides what is left by `io.weight`. It works with the `none` scheduler; BFQ, the other path that reads weights, was 2.5x worse on reads here.

| cgroup | IOWeight | set by |
|---|---|---|
| `system.slice` | 200 | `50-devvm-priority.conf` |
| a person's tmux pane, other user processes | 100 | systemd default |
| an agent's conversation scope (`claude-<session>.scope`, `pi-<session>.scope`) | 50 | `agent-scope`, which `claude-command-scope` and `agent-shell` call (`-p IOWeight=50`) |
| `docker.slice` | 50 | `docker.slice.j2` |
| `devvm-cleanup.service`, `t3-provision-users.service`, inside `system.slice` | 10 | their unit files |

Weights compare siblings at one level. The two jobs at 10 yield to other busy units in `system.slice`, but against the user slices they get what `system.slice` gets.

iocost is work-conserving: a cgroup alone on the disk gets all of it, so a lone build is not slowed. `devvm-io-fairshare` and `devvm-io-guard` keep their `io.max` caps; those apply on top of the weights. While the guard clamps a user's slice, every cgroup in that slice waits in the cap's one queue, so weights inside the slice stop deciding who goes first: in a replay with all jobs in wizard's slice and the guard clamping it to 50-100 read IOPS, the light reader's p95 was 1,680 ms with iocost on and off alike.

An A/B on 2026-12-27 used ten heavy fio jobs and one light reader in separate cgroups, with `rlat=50ms min=25`. The light reader's p95 went from 597 ms to 219 ms and its max from 1,780 ms to 376 ms, and the heavy jobs fell from 426 to 44 IOPS. The box's IO full stall stayed at 72-77%: iocost decides who waits, but cannot cut the total wait when too much heavy work runs at once. The build gate ([devvm-build-gate.md](devvm-build-gate.md)) limits how many heavy jobs run.

A replay with the shipped settings on 2026-12-28, host disk quiet, ten heavy fio jobs at weight 50 and one light reader at weight 100 in a system-level slice the guard does not clamp, ran on, off, on, off, on:

| iocost | light p50 | light p95 | light max | heavy IOPS |
|---|---|---|---|---|
| on | 26 ms | 436 ms | 937 ms | 344 |
| off | 430 ms | 1,220 ms | 4,950 ms | 348 |
| on | 47 ms | 256 ms | 1,530 ms | 218 |
| off | 247 ms | 745 ms | 1,850 ms | 669 |
| on | 22 ms | 319 ms | 883 ms | 288 |

With iocost off, the devvm alone drove the host's `sdc` to 91-95% busy; with it on, 36-47%.

iocost acts on the devvm's own queue. When other VMs saturate the host's `sdc`, requests wait in the host's queue, which guest weights do not reach, and iocost's latency target is never met, so it holds the devvm at its 50% floor. Measured the same evening with the host busy: the light reader's p95 was 910 ms off and 719 ms and 1,800 ms on.

Rollback: `sudo systemctl stop devvm-iocost` writes `enable=0`. Tests: `bash playbooks/files/devvm/devvm-iocost-test.sh` (against a fake sysfs).

## No weekly fstrim

Ubuntu's `fstrim.timer` is disabled on the devvm (`playbooks/devvm.yml`, tag `fstrim`), as on k8s-master (`docs/agents/nodes.md`). QEMU charges discards to the disk's `mbps_wr=60` cap, so the weekly trim of the root disk's free space kept the devvm stalled 74-86% for 25 minutes on 2026-12-21 while the host disk was idle. The host HDDs cannot discard (`discard_max_bytes=0`); a trim only returns thin-pool space, and the devvm's share is at most about 67 GB of a pool with 2 TiB free. A one-off `sudo fstrim -v /` in a quiet hour returns that space when the pool needs it.

The Proxmox host's own weekly fstrim runs on Sunday at 05:30 UTC (`playbooks/pve-host.yml`, tag `fstrim`; `docs/runbooks/proxmox-host.md`), out of the devvm's busy hours.

## Fewer disk operations from settings and timers

Added on 2026-12-28 from `docs/research/2026-12-27-devvm-disk/`. Each line is in `playbooks/devvm.yml` under its tag; the reasons are in the files.

| Setting | Tag | Effect |
|---|---|---|
| Alloy positions in RAM (`--storage.path=/run/alloy`, `scripts/alloy-host.service`; promtail `positions.sync_period: 60s` before 2027-01-01) | `alloy` | The shipper's fsync of its positions file (Alloy: every 10 s, hard-coded) forced an ext4 journal commit every 10 s, so the root mount's `commit=60` never applied. Check: the "requested" share of transactions in `/proc/fs/jbd2/dm-0-8/info` |
| zswap on: zstd, zsmalloc, pool up to 20% of RAM (`devvm-zswap.service`) | `zswap` | Swapped pages stay compressed in RAM; the swap file on the HDD gets only what the pool cannot hold. Check: `grep . /sys/module/zswap/parameters/*`, `sudo grep . /sys/kernel/debug/zswap/*` |
| `MemorySwapMax=0` on `systemd-journald.service` (`journald-noswap.conf`) | `journald-noswap` | The RAM journal's pages are charged to journald's cgroup, so they stay in RAM (at most 512M) instead of going to the HDD swap file |
| `/tmp` entries age out after 12 hours (`tmpfiles-tmp.conf`) | `tmp-age` | Frees RAM for the page cache. Listening sockets, flock()ed files and the tmux, X11 and PrivateTmp trees are kept |
| `/tmp` swept hourly by `tmpfiles-clean-tmp.timer`; the stock `systemd-tmpfiles-clean.timer` daily | `tmpfiles-hourly` | The hourly sweep no longer walks `/var/tmp/claude-*` on disk; dead session folders there live 24-48 h. After each sweep `devvm-tmp-usage` records every entry of 100 MB or more, `DevvmTmpEntryLarge` fires on one over 500 MB for 2h, and `DevvmTmpFull` on /tmp under 10% free for 15m (`docs/architecture/monitoring.md`, devvm) |
| plocate at 05:00 UTC, skipping `node_modules`, `.cache`, `.npm`, `.bun`, `.venv` and `~/go/pkg/mod` | `plocate` | A shorter nightly walk, in the quietest hour |
| `IOWeight=10` on `devvm-cleanup` and `t3-provision-users` | `io-weight` | See the iocost table above |

## devvm-io-guard

Source: `playbooks/files/devvm/devvm-io-guard` (its docstring is the full contract). Unit: `devvm-io-guard.service`, `Type=simple`, as root with the same sandboxing as `playwright-reaper`. Settings: `/etc/default/devvm-io-guard`, rendered from the `devvm_io_guard_*` vars in `playbooks/devvm.yml`.

### Whose work it watches

Each user's work is one cgroup, their login slice, and both guards cap only that:

| Cgroup | What runs there |
|---|---|
| `user.slice/user-<uid>.slice`, the login slice | tmux, ssh, agents started in a terminal and their Bash scopes, and the user's T3 |
| `user-<uid>.slice/user@<uid>.service/app.slice/t3code.service`, the T3 user service (`docs/architecture/t3-user-service.md`) | The T3 server in `<unit>/server`, and every T3 agent with the commands it runs in `<unit>/agents` |

T3's reads count in the login slice's `io.stat`, so the slice is clamped once for the user's terminal and T3 work together. On 2026-12-11, T3 agents made 57% of the devvm's disk reads, which is why T3 must be inside what the guards cap.

The T3 unit sets `Delegate=yes` and `DelegateSubgroup=server` (`playbooks/files/devvm/t3code-devvm.conf.j2`), so systemd starts the server in `<unit>/server`. On every 2-second sweep, devvm-io-guard enables `io` in the unit's `cgroup.subtree_control`, creates `<unit>/agents`, and moves each process in `server` whose environment, or an ancestor's, has `T3CODE_THREAD_ID`. The ancestry check is needed because Chrome started by Playwright drops the environment. Each move counts in `devvm_io_guard_decisions_total{action="t3-agent-moved"}`. The server's own git calls have no marker and stay with the server. On 2026-12-16 one flat cgroup let agent builds starve the server's own database and git reads: the T3 UI stalled, and `t3 thread list` failed after 10 s. Delegation hands the unit's cgroup to its user, so an agent could move itself back to `server`; nothing does that today.

### What triggers it

Every 2 s it reads the `full` line of `/proc/pressure/io`: the share of time every runnable task on the devvm was stalled on IO. Over 14 h on 2026-10-11, `full` above 0.5 (50%) matched 25 of 29 etcd fsync stalls over 1 s, with 4 false alarms and 4 misses. The misses lined up with load from other VMs on the same host, which a guard inside the devvm cannot address.

| Stage | Condition | Action |
|---|---|---|
| Clamp | `full avg10` > 0.5 for 20 s, the devvm's own disk completing at least 150 reads/s over the last 10 s, and its reads taking more than 15 ms on average over the last 20 s | Every login slice gets `io.max riops` = 100 divided by the number of those slices that read in the last 10 s, so the devvm as a whole stays under 100. A lone user is clamped too. When more slices start reading, the value drops (`clamp-adjust`); it does not rise again until release, so it doesn't swing each time the reader count changes. The per-cgroup value goes in `/run/devvm-io-guard/clamp`. The `readers=` field names them by user: `wizard`. If the devvm is reading less than 150 reads/s, the pressure is coming from elsewhere on the host and the clamp is skipped, logged once per episode as `skip-clamp reason=host`. If reads take 15 ms or less, the pressure is waits in throttles rather than on the disk, and the clamp is skipped as `skip-clamp reason=fast`. Without this, on 2026-12-16 every latency release was followed 20 s later by a new clamp while reads took 9-13 ms, and users spent 60 s of every 80 at 33 reads/s with the disk 13% busy |
| Kill | Clamped for 30 s and `full avg10` still > 0.5 | Stop the eligible process with the highest score, if it read at least 20 MB, or its scope made at least 1,000 disk reads, in the last 10 s, or it has waited 120 s on block IO in total since it started. At most one decision every 20 s |
| Stop a session | Clamped for 60 s, `full avg10` still > 0.5, and one T3 thread's processes read at least half of the devvm's disk reads, and at least 60 MB, in the last 60 s | Stop that thread through T3, the same as its stop button. At most one stop every 10 minutes. See "Stopping a T3 thread" |
| Release | Clamped for 60 s and the devvm disk answering reads in 15 ms or less on average over the last 60 s, with at least 60 reads in that time (`reason=latency`, with `read_await_ms`); or `full avg60` < 0.2 for 60 s (`reason=quiet`); or 5 minutes after the clamp started (`reason=max`) | Remove the clamp file and run `devvm-io-fairshare.service` once to restore its own caps. After a `latency` or `max` release, a new clamp needs another 20 s of pressure with the devvm reading at least 150 reads/s. PSI alone cannot end a clamp: tasks waiting in the clamp's own `blk-throttle` count as stalled. On 2026-12-16 PSI stayed at 0.6-0.87 under the clamp while reads took 9-10 ms, so every clamp ran its full 5 minutes. Those waits are not in `/proc/diskstats`, so read latency shows when the disk is fine. Over the 7 days before, devvm read latency was p50 10.5 ms and p90 28 ms, and 64% of clamped minutes were under 15 ms |

The 150 reads/s line comes from the first enforcing hours on 2026-10-12. The real scans ran with the devvm at 202 to 552 reads/s. During the host-driven pressure, which held a clamp on every user for 2 h 40 min and still saw etcd reach 8.2 s, the devvm read 77 to 137 reads/s.

`devvm-io-fairshare.sh` reads the clamp file on every run and uses the lower of its own share and the clamp, including for a lone user. Without that, its 2-minute timer would lift the clamp.

`devvm-io-fairshare.sh` counts a user as active when they have a tmux client attached, or when their login slice, T3 included, moved more than 68 kB/s since the last run. An active user's slice takes one share; every other slice is left uncapped. Over the 7 days to 2026-12-11, emo's T3 crossed 68 kB/s in 0.2% of 10-minute windows, so a user alone with emo's T3 open still has the whole disk.

The shares apply only while the disk is slow: devvm reads averaged more than 15 ms over the last interval, with at least 60 reads in it. Otherwise every cgroup is uncapped, as for a lone user, and the log reads `reads took N ms, no caps (disk not slow)`. The first run after a reboot has no earlier disk sample and applies the shares. A share is a fixed number, so without this rule it throttled users while the disk had room. On 2026-12-16 three users counted as active, one only through an attached terminal, and wizard's T3 read 60 reads/s against a 66 cap while the disk was 28% busy at 7 ms a read. The rule does not flap under contention: the shares add up to 400 riops, above the about 227 the spindle sustains, so a fast disk under caps means a cap was the limit. Settings: `DEVVM_IO_FAIRSHARE_SLOW_AWAIT_MS` (15) and `DEVVM_IO_FAIRSHARE_MIN_READS` (60). Metric: `devvm_io_fairshare_read_await_ms`.

### What it stops, and what it never stops

Only read-only scanners are eligible: a process in `user.slice`, which holds each user's T3, whose argv0 is `ugrep`, `grep`, `egrep`, `fgrep`, `rg`, `bfs`, `find`, `du`, `tree`, `locate`, or `ls` with `-R`. An agent's `grep`, `find` and `rg` in the Bash tool are shell-snapshot functions that run the claude binary with argv0 `ugrep`, `bfs` or `rg`, and its comm is a version string, so the match is on argv0.

Builds, test runs, Python, git, docker and the claude process itself are never stopped. They get the clamp. A scan can be repeated or narrowed at no cost; an interrupted build loses work, and 17% of Bash calls run longer than 10 s as normal work.

What is stopped: the scanner, plus its `xargs` parent if it has one in the same cgroup, so an `xargs` cannot start its next batch. A cgroup is never stopped whole. An agent's Bash commands share one scope per conversation (`agent-scope`; `multi-tenancy.md`, "Conversation scopes") with that conversation's other commands, a pane scope holds claude and tmux, and a T3 unit holds the T3 server and all of that user's agents.

SIGTERM first, then SIGKILL 2 s later, per pid, after checking the pid has not been reused.

### Stopping a T3 thread

Added on 2026-12-12. That day the guard clamped 6 times and logged `no-victim` 82 times, because builds, tests and agents are never scanners, so the clamp was all it had. In a 20 s sample that afternoon one T3 session read 65.5 of the devvm's 116.6 MB.

| Part | What it does |
|---|---|
| Attribution | T3 sets `T3CODE_THREAD_ID` and `T3_PORT` in each agent's environment, and every command the agent runs inherits them. While sampling, the guard adds each T3-unit process's `read_bytes` growth to its thread. It compares the thread's total over 60 s with the devvm's own bytes read from `/proc/diskstats`. Work in a login slice, such as a Claude session in tmux, is never attributed or stopped |
| Request | The guard's sandbox has no network and no home directories. It writes `/run/devvm-io-guard/stop-<user>.json` (request id, thread id, port, reason) and starts `devvm-session-stop@<user>.service` |
| Stop | `/usr/local/bin/devvm-session-stop` runs as the thread's owner. It issues a T3 bearer token for 2 minutes with only `orchestration:read` and `orchestration:operate`, sends `thread.stop` through `orchestration.dispatchCommand` on T3's `/ws`, then revokes the token. It writes the title, link or error to `/run/devvm-session-stop-<user>/result.json` |
| Locked database | The `t3` CLI opens `~/.t3/userdata/statev2.sqlite` itself with a fixed 5 s busy timeout. In a disk stall `t3 serve` holds that database longer: on 2026-12-16, while the clamp throttled T3, every `thread show` and `auth session issue` failed with `database is locked` for over 40 minutes, and both CLI calls worked again as soon as the clamp was gone. So the title lookup is optional (the notice then has no title or link) and a locked token issue is retried for 45 s. Killing the thread's processes is not a fallback: T3 0.1.16 restarts a killed agent at once and the agent resumes its work |
| Notice | The guard logs `stop-session` and keeps the stop in `devvm_io_guard_session_stop{user,thread_id,title,link}` for an hour. `DevvmSessionStoppedForDisk` (severity info, event lane) posts it once with the link |
| Resume | By hand: send the thread a message. The guard never resumes anything |

T3 0.1.15 offers no supported way for a program outside T3 to stop a thread. The `t3` CLI has no stop verb, and `/mcp` accepts only the credential T3 gives its own agents. The stop uses the command T3's web UI sends. A T3 upgrade can change that protocol; the stop then fails, the guard logs `stop-session-failed`, and the thread keeps running. Checked against T3 0.1.15 on 2026-12-12: the thread went to `interrupted`, its agent process and the agent's background `sleep` exited, and the thread took new messages. Checked again against 0.1.16 on 2026-12-16: the thread went to `completed` and all 9 of its processes exited within 4 s.

Settings in `playbooks/devvm.yml`: `devvm_io_guard_session_stop` (0 turns it off), `_session_after_secs`, `_session_min_share`, `_session_min_mb`, `_session_cooldown`. With `devvm_io_guard_dry_run: 1` it logs `would-stop-session` and starts nothing.

### How it ranks

Score = seconds of block-IO wait over the last 10 s, plus MB read over the last 10 s divided by 4. Bytes alone would miss the `du`/`find` shape: `du -s ~/code/infra` on a cold cache read 7 MB but made about 6,100 IOs over 38 s. The wait figure is field 42 of `/proc/<pid>/stat`, which needs `kernel.task_delayacct = 1` (`/etc/sysctl.d/60-devvm-delayacct.conf`). A scanner also needs to have read at least 20 MB, or its cgroup to have made at least 1,000 disk reads (counted from the scope's `io.stat`), inside the same 10 s. Waiting alone does not qualify it: while other VMs keep the host disk busy, a small grep waits too, and on 2026-10-12 five repo greps that had read 0.0 to 2.3 MB each were stopped for that reason. The read count keeps the `du`/`find` shape eligible; the measured `du` above made about 160 reads/s, 1,600 in 10 s. The transcript grep stopped at 06:39 that day had read 29 MB. The read count cannot pass during a clamp, though: a clamped cgroup makes at most 100 reads/s divided by the reading cgroups, 25-50 on 2026-12-26, and in a T3 unit the scope is every agent's work, not one command. That evening an agent's `du -sxm` over each child of every home ran from T3 for 1h45m; each `du` read 0.0-0.4 MB per 10 s, and the guard logged `no-victim` with `top_wait_s=8-9` while one of them walked `~/.local` for 14 minutes. So a scanner also qualifies once it has waited 120 s on block IO since it started (`KILL_MIN_WAIT_SECS`, `top_total_wait_s` in the log). The repo greps above waited seconds; a 2-minute scanner is no longer a quick look. A loop that starts a new `du` per directory resets the count, which is why scan-guard blocks those loops before they start. A score under 1.0 is not a victim either, and the guard logs `no-victim` with the heaviest reader of any kind, which shows when the load is builds rather than scans.

### What the agent sees

Before the signal, the guard appends a note to the command's output: for a Bash tool scope, the output of the scope's top-level shell (the stream Claude reads, even when the scanner's own stderr went to `/dev/null`); otherwise the scanner's own stderr. Terminals and `/dev/null` are skipped. The note says what was read, for how long, and what to use instead: a narrower path, `git grep`, `homelab claude-sessions sql` for past agent sessions, `homelab logs query` for logs, or `homelab how "find what fills the devvm disk"`, whose answer is the Prometheus queries for free space and per-cgroup writes.

### Reading its log

Every decision is one journald line from `devvm-io-guard.service`, as `key=value` pairs. The lines do not contain the service name, so filter on Loki's `unit` label rather than with `|=`:

```
action=kill dry_run=0 psi_full10=0.62 psi_full60=0.55 user=wizard pid=123 target=pids:123 read_mb=812.3 rios=4210 wait_s=7.9 window_s=10.0 cmd="ugrep -r foo /home"
```

`action` is one of `start`, `clamp`/`would-clamp`, `skip-clamp`, `clamp-adjust`, `kill`/`would-kill`, `no-victim`, `stop-session-requested`/`would-stop-session`, `stop-session`, `stop-session-failed` (with `err=timeout` when the stopper wrote nothing in 120 s), `no-session`, `release`/`would-release` (with `reason=latency`, `reason=quiet` or `reason=max`), `stale-clamp-cleared` and `error`. The stopper logs as `devvm-session-stop`. Across the cluster:

```sh
homelab logs query '{job="devvm-journal", unit="devvm-io-guard.service"}' --since 3d
```

Metrics go to `/var/lib/node_exporter/textfile/devvm_io_guard.prom`: `devvm_io_guard_clamp`, `devvm_io_guard_clamp_riops_per_slice`, `devvm_io_guard_dry_run`, `devvm_io_guard_decisions_total{action}`, `devvm_io_guard_pressure_full_avg10`, `devvm_io_guard_own_read_iops`, `devvm_io_guard_last_write_timestamp_seconds` and `devvm_io_guard_session_stop`.

### Failure behaviour

An exception in one sweep is logged as `action=error` and the next sweep starts fresh. On stop, the guard removes its clamp file and runs fairshare. systemd removes `/run/devvm-io-guard` when the service stops, so a dead guard leaves no clamp past the next fairshare run (at most 2 minutes). A clamp file found at start is treated as left by a crash and cleared.

The guard asks for fairshare with `systemctl restart`, not `start`. In a stall one fairshare run can take minutes, and a `start` while a run is in flight joins it: that run read the clamp file before the guard removed it and goes on to apply the clamp. The unit runs with `Restart=always`, because the guard exits 0 on SIGTERM and `on-failure` would leave it down, and with `OOMScoreAdjust=-1000`, because its comm is `python3`, which earlyoom's `--prefer` list targets. On 2026-12-18 all three combined: earlyoom stopped the guard 45 s into a clamp, a fairshare run already in flight applied 20 riops to every user for 9 minutes with no guard left to lift it, and Terminal Lobby's tmux-api, which calls into each user's tmux, took up to 508 s to answer `/metrics` (`TerminalLobbyDown`).

### Tests

```sh
python3 playbooks/files/devvm/devvm-io-guard-test.py     # victim choice, eligibility, stage transitions, against a fake /proc
python3 playbooks/files/devvm/devvm-session-stop-test.py # the T3 stop, against a fake t3 CLI and websocket
bash playbooks/files/devvm/devvm-io-fairshare-test.sh    # includes the clamp cases
```

## scan-guard.py

Source: `scripts/workstation/agent-hooks/scan-guard.py`, installed machine-wide to `/usr/local/libexec/agent-hooks/` by `playbooks/devvm.yml`, at each apply. `agent-hooks/hooks.json` runs it before every shell command of Claude Code, as a managed `PreToolUse` hook with `matcher: Bash`, and of Pi, through `agent-shell`, Pi's `shellPath`, which also covers `fabric_exec` commands through the bash tool `pi-extension.js` registers. Codex runs it as a native `PreToolUse` hook from `/etc/codex/hooks.json` since 2026-12-19; there a block is a `permissionDecision: deny` on stdout, since the rendered command sends stderr to `/dev/null`. The hook command asks `homelab hook scan-guard` first, a Go pre-filter that lets through only commands that cannot match any rule here and runs this script for everything else. See `docs/architecture/multi-tenancy.md`, "Agent hooks".

It blocks, with exit code 2 and a message naming the alternative:

- `grep`, `rg`, `ugrep`, `jq`, `cat`, `find` or `xargs grep` across `~/.claude/projects` (or `/home/*/.claude/projects`), whether by glob, directory, recursion, or a `cd` into it first. For the readers this includes `~/.claude` itself, which contains the projects directory; `find` there only lists names and follows the `-maxdepth` rule. One named file is allowed, because some skills read their own transcript. `find` with `-maxdepth 2` or less and no `-exec` is allowed.
- `du` or `find` rooted at `/`, `~`, `$HOME`, `/home` or any user's home (`/home/<user>`), or at all the children of one (`~/*`, `/home/emo/.[!.]*`). `find` with `-maxdepth 2` or less is allowed. `du` is not, because `--max-depth` only limits what it prints.
- One command that walks three or more of the big system trees (`/usr`, `/var/lib`, `/var/log`, `/opt`, `/root`, `/srv` and the others in `BIG_TREES`), such as `du -sh /usr /opt /srv`. One or two at a time is allowed, as is anything below them, such as `sudo du -sh /var/lib/docker/*`.
- Recursive `grep`/`rg`, or `ls -R`, rooted at the same places.
- On the Synology NAS, a command sent with `ssh` to `192.168.1.13` or `nas.viktorbarzin.lan`: `du`, `ncdu`, a recursive `grep`/`rg`, `ls -R`, or `find` deeper than `-maxdepth 2`, over `/volume1`, `/` or a relative path after a `cd` into `/volume1`. The NAS is a different disk from the devvm's, but the same kind of walk: on 2026-12-14 an agent's `find /volume1 -maxdepth 7 -iname ...` kept its two spinning disks busy for minutes. The remote command is checked as the NAS's shell sees it, through an ssh command or a literal path held in a variable, and inside `bash -c`. A script sent on stdin (`ssh ... 'sudo bash -s' < x.sh`) is not visible to the hook. The message names the runbook's non-walking sources (`docs/runbooks/synology-storage.md`).
- `grep`, `rg`, `ugrep`, `jq`, `cat`, `find` or `xargs grep` across T3's logs, `~/.t3/userdata/logs` (612 MB on 2026-12-26), by glob, directory, recursion, or after a `cd` into it. That evening an agent read them all for a Codex timeout that Loki already held. The message names `homelab logs query '{job="devvm-t3"}'` for T3 server output (each user's `boot-service.log`) and `homelab claude-sessions sql` for what an agent did. One named file is allowed.
- `docker run`, `docker container run` or `podman run` of a Postgres server image: `postgres`, `postgis`, `pgvector`, `timescaledb` or cloudnative-pg's `postgresql`. A client run from the image (a command such as `psql` or `pg_dump` after the image, or `--entrypoint`) is allowed. The message names `devpg`.

It follows a path through shell variables. A variable set from tmux's `@claude_transcript`, or to a path under `~/.claude/projects`, stands for that file; `dirname` of it stands for the whole project directory; and a `for` loop over a glob there stands for every file it matches. On 2026-10-12 a session ran `D=$(dirname "$T"); grep -rl ... "$D"` with `T` from `@claude_transcript`, which the first version did not see; `devvm-io-guard` stopped it after 29 MB.

It follows a walk's path through `for` loops, nested or not, and plain `X=value` assignments: it fills in every value a variable can hold and checks each path that results. On 2026-12-26 an agent wrote `/tmp/devvm-disk/scan.sh`, which ran `sudo du -sxm "$c"` for every child of 14 roots, six of them homes; 55 minutes in it was still under the first home. The hook had allowed both the loop pasted as a command and the script run by path. A loop over values computed at run time (`for d in $(ls /)`) is not followed.

It reads a script a command runs and checks its text the same way, up to three levels deep: `bash x.sh`, `sh -c '...'`, `source x.sh`, `bash < x.sh`, or `./x.sh` when the file has no `#!` line or a shell's. It reads only a regular file of at most 64 KiB that the user owns, so a FIFO, a device, another user's file or a binary is never opened or parsed. It follows a symlink, then checks that the file it opened is the one it checked. The block message names the script and the kind of scan, never the script's own text. Commands that only read a script, such as `cat x.sh`, are not affected. Before this change a `#` comment line also hid every later line of a multi-line command from the hook.

It works on shell tokens, so the same words inside a quoted pattern, a commit message or a heredoc body do not trigger it. There is no override: the guard daemon already leaves scans alone while the disk is quiet, and a transcript question has an indexed source (`homelab claude-sessions sql`, ClickHouse). Every message names the indexed source for its question: ClickHouse for agent sessions, Loki for logs, Prometheus for disk use. Replayed against 2,854 real Bash commands from 14 recent sessions, it blocked 14 (0.5%): 8 `find /` or `find ~` searches for a screenshot, 5 walks or greps of `~/.claude/projects`, and 1 `find` of the home directory at depth 4. With the variable and `~/.claude` rules, a replay of 3,431 commands from the same sessions blocks the same 14. With the loop, home, breadth and script rules, a replay of 20,000 Bash commands from the 7 days to 2026-12-26 (`homelab claude-sessions`) blocks 28 instead of 26: the run of `scan.sh` and a `sudo du` over 9 system trees. None of the repo's 334 `*.sh` files is blocked when run. With the T3 log rule, a replay of another 20,000 commands from the 7 days to 2026-12-26 blocks 65 instead of 59: two greps over the T3 logs, and four `docker run` or `podman run` of a Postgres server that the hook had missed. It had read `2>&1` as a stray argument `1`, which after an image name looked like a client command and inside a `cd`'d folder looked like a path; every redirection's target is now dropped.

A `find /` usually hunts one file by a known name: 265 of 526 blocks in the 30 days to 2026-12-27, 70 of them subagents looking for `promtool`. So the whole-disk message first names `plocate NAME` and `command -v NAME`. plocate's index is rebuilt once a night at 05:00 UTC, the devvm's quietest hour, by `plocate-updatedb.service` with the devvm drop-in: idle IO class, at most 100 reads/s, skipping container storage, `/var/tmp`, T3's data, each home's `~/.claude/projects`, `~/.t3/userdata` and `~/go/pkg/mod`, every `node_modules`, `.cache`, `.npm`, `.bun` and `.venv` directory, and network filesystems. A file inside those is not in the index (`playbooks/files/devvm/updatedb.conf`, `devvm-updatedb`).

Tests: `python3 -m pytest -q scripts/workstation/agent-hooks/test_scan_guard.py`.

## devpg

Source: `playbooks/files/devvm/devpg`, installed to `/usr/local/bin` by `playbooks/devvm.yml`. Tests: `bash playbooks/files/devvm/devpg-test.sh`.

A test Postgres started with a plain `docker run postgres` keeps its data in an anonymous Docker volume on the devvm's disk. One initdb there costs about 2,000 fsyncs. In an hour traced on 2026-12-11, throwaway test databases made 45% of the devvm's fsyncs, and agents had started more than 220 of them in the week before. A tmpfs on the wrong path does not help: `postgres:18` declares its VOLUME at `/var/lib/postgresql` and keeps PGDATA at `/var/lib/postgresql/18/docker`, so `--tmpfs /var/lib/postgresql/data` leaves the data on disk.

`devpg start [NAME] [--image IMG] [--db DB] [--size 1g] [-- postgres args]` reads the image's VOLUME paths and PGDATA, puts a tmpfs on each, and starts the server with `fsync`, `synchronous_commit` and `full_page_writes` off, bound to a free port on 127.0.0.1. It prints only the URL on stdout, so `export DATABASE_URL=$(devpg start)` works. NAME defaults to the checkout's directory name, so each worktree gets its own database. The container is `devpg-<user>-<name>`, with `--rm`. A second `start` reuses a running container of the same name and image and never replaces it, because another agent may be using it. `devpg url`, `devpg stop` and `devpg list` do the rest. Measured on 2026-12-11: ready in 7 to 8 s, and 4 KB written to the disk for an initdb and 100,000 inserted rows.

The data lives in RAM, so a database nobody uses still holds memory the page cache could use. `devpg start` and `devpg url`, run from an agent conversation's scope (`claude-<id>.scope` or `pi-<id>.scope`, from `agent-scope`), add that scope's cgroup path to `/run/user/<uid>/devpg/<container>.owners`. `devpg-reaper`, a root timer every 5 minutes, removes a container once none of its listed cgroups exists. A conversation's scope ends when the agent and its last command have exited, so a dev server left running in the background keeps its database. A database started from a person's pane has no owners file and stays until `devpg stop`. On 2026-12-28 23 containers held about 3.5 GB, some of them 31 hours after their agent ended. Source: `playbooks/files/devvm/devpg-reaper` with its `.service` and `.timer`. Tests: `python3 playbooks/files/devvm/devpg-reaper-test.py`.

The image must use the official image's entrypoint (`POSTGRES_PASSWORD`, `POSTGRES_DB`). postgis, pgvector and timescaledb do. The cloudnative-pg images do not initialise a data directory by themselves, so a repo that tests against one keeps its own tmpfs `docker run` in a script, as realestate-crawler does.

## Leftover reapers

When the devvm's memory is full, the page cache thrashes and every miss is a read from the shared disk. On 2026-12-29 the devvm sat at 96% IO pressure, and the leftovers found by hand were three idle test Postgres containers (no client for days, 177 disk reads a second between them as they re-read their own binaries), a dev server 4 hours old whose worktree had been removed, and a `terraform-provider-vault` whose tofu had exited. Agents are told to clean up in the wrap-up skill; these are the mechanical backstop.

`idle-container-reaper` (root, hourly) looks at every running container. It skips one with the label `devvm.keep=true` and one started less than 12 hours ago. Any other counts as active for the hour when its network namespace has an established TCP connection (`/proc/<container pid>/net/tcp` and `tcp6`, which see clients on published ports and from other containers) or its cgroup CPU time (`cpu.stat` `usage_usec` under `docker.slice/docker-<id>.scope`) grew by more than 30 s since the last run. After 12 idle hours in a row it runs `docker stop`, not `rm`: a `--rm` container then goes by itself, and any other can be started again. The tv repo's `tv-apk-builder-*` containers are fine to stop: `android/scripts/build-apk.sh` replaces a stopped builder on the next build. State is one JSON file per container id in `/run/idle-container-reaper`. A run under 50 minutes after the last changes nothing, so a manual start does not count an extra hour. To keep a long-lived idle container, start it with `--label devvm.keep=true`.

`orphan-reaper` (root, hourly) stops a process older than an hour that either holds a listening TCP socket while its cwd is a deleted directory below `/home/<user>/code/<something>`, or is a `terraform-provider-*` whose parent is pid 1 or a `systemd --user` manager. It touches nothing else. Each stop is SIGTERM, then SIGKILL after 10 s, logged with user, pid, age, cwd and command. `ORPHAN_REAPER_MIN_AGE` (seconds) overrides the hour for a test run.

`homelab work clean <topic>` stops the caller's processes whose cwd is inside the worktree before it removes it, so the first kind seldom reaches the timer.

Read what they did with `journalctl -u idle-container-reaper -u orphan-reaper`. Source: `playbooks/files/devvm/idle-container-reaper` and `orphan-reaper`, each with a `.service` and `.timer`, installed by `playbooks/devvm.yml`. Tests: `python3 playbooks/files/devvm/idle-container-reaper-test.py` and `python3 playbooks/files/devvm/orphan-reaper-test.py`.

## A bare API server for infra's tests

Source: `tests/lib/apiserver.sh`, sourced by `tests/kured-gate-admission.test.sh` and `tests/cloud-access.test.sh`.

These tests check RBAC, admission policies and the objects Terraform and Cloud write, so they need an API server and no running pods. The helper runs etcd, kube-apiserver and kube-controller-manager as plain processes on 127.0.0.1, at the version the cluster runs, with etcd's data in `/dev/shm` and fsync off. There is no node, scheduler, kubelet or container runtime: a Pod is stored and stays Pending. The binaries are downloaded once into `~/.cache/infra-tests` and checked against pinned sha256 sums. The kured test takes 12 seconds.

Until 2026-12-29 these tests used kind. A kind node copies its image's `/var` into a Docker volume and boots a containerd that pulls every image again: 1.07 GB written for a kured run and 2.75 GB for a Calico cluster on a new cluster, and 21 to 464 MB a run on a reused one (measured 2026-12-28). In the week to 2026-12-27 they made 147 clusters and 246 GB of writes (`docs/research/2026-12-27-devvm-disk/writes.md`, section 5.2). Checks that need running pods, a Calico dataplane, calico-apiserver or the Kyverno controller were dropped with kind; `docs/agents/security.md` lists them.

## Open questions

- The thresholds (0.5 trigger, 100 riops, 30 s before a kill, 150 reads/s of the devvm's own, 20 MB, 1,000 reads or 120 s of total wait for a kill) come from about a day and a half of data. The `skip-clamp`, `clamp` and `kill` lines from the next days are the data to check them against.
- 4 of the 29 etcd stalls on 2026-10-11 had no matching devvm pressure. Those came from elsewhere on the host, and this guard does not address them.
- Python loops and builds that read heavily are clamped but never stopped on their own. Since 2026-12-12, a T3 thread that holds half the devvm's reads is stopped whole instead. Builds in a login slice still have only the clamp.
