# Research: BPF exec tracing plus cgroups as the build gate's way in

Status: research note, 2026-12-27. Not a plan and not approved. It answers the owner's question "maybe we should pivot towards bpf and systemd slicers?" for the gate settled in `specs/010-build-gate/spec.md`: 3 slots on the box, a new job starts only while IO `full` avg10 is under 40%, per-user cap 2 while another user waits, running jobs never paused, nested heavy calls reuse the slot, slot freed on exit including `kill -9`.

It replaces two parts of `specs/010-build-gate/plan.md`: way in C (fanotify `FAN_OPEN_EXEC_PERM`) and way in B (PATH shims). The reviewers' findings it answers: a perm listener can freeze every exec on the box (core dump, fd exhaustion), docker RUN steps fire it through overlayfs, nesting by parent chain misses Gradle daemons and `setsid`, and the Claude Code shell snapshot re-exports `PATH` over the shims.

Sources: Linux v6.8 source at the tag (links below give file and line), `include/uapi/linux/bpf.h` v6.8 (the source of bpf-helpers(7)), `Documentation/admin-guide/cgroup-v2.rst` v6.8, systemd 255 man pages, systemd.io/CGROUP_DELEGATION, cilium/ebpf docs (context7), bcc v0.29.1, the bpftrace 0.20.2 man page installed here. Short form `exec.c:1847` means `fs/exec.c` line 1847 at v6.8.

## Verdicts

| Part | Verdict |
|---|---|
| 1. Observe execs with BPF | **Viable.** No reboot, no LSM. Argv is readable at the hook; the resolved path needs care. |
| 2. Pause a just-exec'd process | **Viable with caveats.** `bpf_send_signal(SIGSTOP)` from the exec tracepoint holds with no race, but a job-control shell sees the stop. Terminal jobs need a different rule. |
| 3. Account slots and nesting by cgroup | **Viable with caveats.** Cgroup alone is not enough (tmux panes share one scope; a Gradle daemon lives in the cgroup of the command that first started it). A BPF task mark inherited at fork covers `setsid` and daemons started inside the job. |
| 4. systemd slices | **No role as the gate.** Small roles around it. Correction: `io.weight` is enforceable here through iocost, which is built in but not enabled. |
| 5. Failure modes | **Viable.** A tracing program cannot block exec. Damage from a dead, hung or dumping daemon is bounded to the candidate processes it holds, and can be made to fail open in the kernel. |
| 6. Tooling | **Viable.** cilium/ebpf (Go) or libbpf (C). bpftrace is enough to prototype observation, not the hold. |
| 7. Overall | **Viable with caveats.** One root daemon with one BPF program becomes the only enforcement point; PATH shims and the fanotify listener go. The Claude PreToolUse hook stays as advice (move to background), not enforcement. |

## Facts checked on the devvm (2026-12-27, no root)

| Fact | Value | How |
|---|---|---|
| Kernel | 6.8.0-155-generic | `uname -r` |
| BTF | `CONFIG_DEBUG_INFO_BTF=y`, `CONFIG_DEBUG_INFO_BTF_MODULES=y`; `/sys/kernel/btf/vmlinux` is 6,119,440 bytes | `/boot/config-*`, `ls` |
| BPF | `CONFIG_BPF_SYSCALL=y`, `CONFIG_BPF_JIT=y`, `CONFIG_BPF_EVENTS=y`, `CONFIG_FPROBE=y`, `CONFIG_DYNAMIC_FTRACE_WITH_DIRECT_CALLS=y`, `CONFIG_CGROUP_BPF=y`; `unprivileged_bpf_disabled=2` | config, `/proc/sys/kernel` |
| LSM | `CONFIG_BPF_LSM=y` but active list `lockdown,capability,landlock,yama,apparmor`: no `bpf` | `/sys/kernel/security/lsm` |
| Lockdown | `[none]`, so kernel memory reads from BPF are not restricted | `/sys/kernel/security/lockdown` |
| cgroup | v2 only, mounted `nsdelegate,memory_recursiveprot`; no `favordynmods`; `CONFIG_CGROUP_FAVOR_DYNMODS` not set; root controllers `cpuset cpu io memory hugetlb pids rdma misc` | `/proc/mounts`, `cgroup.controllers` |
| IO controllers | `CONFIG_BLK_CGROUP_IOCOST=y`, `CONFIG_BLK_CGROUP_IOPRIO=y`, `CONFIG_BLK_CGROUP_IOLATENCY` not set, `CONFIG_IOSCHED_BFQ=m`; `io.cost.qos` and `io.cost.model` are **empty** (iocost enabled on no device) | config, `/sys/fs/cgroup` |
| Disks | `sda` (root, via LVM `dm-0`) and `sdb`, scheduler `none`, `rotational=1` | `/sys/block/*/queue` |
| systemd | 255.4-1ubuntu8.18, `-BPF_FRAMEWORK` | `systemctl --version` |
| This Claude tool shell | cgroup `user@1000.service/app.slice/run-r….scope`; zsh option `monitor` **off** | `/proc/self/cgroup`, `[[ -o monitor ]]` |
| Per-pane cap | `/etc/systemd/user/scope.d/50-devvm-pane-cap.conf`: every user scope gets `MemoryMax=6G`, `OOMPolicy=continue`; `claude-command-scope` runs `systemd-run --user --scope --collect` | file read |
| IO pressure at sample | `full avg10=18.27 avg60=19.91` | `/proc/pressure/io` |
| Packages | installed: `bpftrace` 0.20.2, `bpfcc-tools` 0.29.1, `libbpf1` 1.3.0, `/usr/sbin/bpftool` (from `linux-tools-common`). Available: `libbpf-dev` 1.3.0, `libbpf-tools` 0.29.1, `clang` 18, `golang-github-cilium-ebpf-dev` 0.11.0 | `apt-cache policy` |

## 1. Observe

**Where.** `trace_sched_process_exec(current, old_pid, bprm)` runs at the end of `exec_binprm()`, after the binfmt loop has finished and the new image is loaded ([exec.c:1808-1850](https://github.com/torvalds/linux/blob/v6.8/fs/exec.c#L1808-L1850)). The classic tracepoint records only `filename` (`bprm->filename`), `pid` and `old_pid` ([sched.h:400-421](https://github.com/torvalds/linux/blob/v6.8/include/trace/events/sched.h#L400-L421)). A BTF tracepoint (`tp_btf/sched_process_exec`) or raw tracepoint gets the `struct linux_binprm *` itself, so it can read `bprm->filename`, `bprm->interp` and `bprm->file`.

**What each field holds at that point.**
- `bprm->filename`: the path as the caller passed it, relative paths included (`./gradlew`, `node_modules/.bin/vitest`). The task's `comm` is already `kbasename(bprm->filename)` ([exec.c:1380](https://github.com/torvalds/linux/blob/v6.8/fs/exec.c#L1380)), so for `./gradlew` comm is `gradlew`, not `sh`.
- `bprm->file`: the final binary after the loop swaps in the interpreter ([exec.c:1828-1833](https://github.com/torvalds/linux/blob/v6.8/fs/exec.c#L1828-L1833)), so for a script it is `/bin/sh` or `node`, not the script.
- Argv: the ELF loader has already set `mm->arg_start`/`mm->arg_end` on the new stack ([binfmt_elf.c:316-331](https://github.com/torvalds/linux/blob/v6.8/fs/binfmt_elf.c#L316-L331), called at line 1242 after `begin_new_exec()` at 996). The block is NUL-separated and contiguous, and the kernel just wrote it, so `bpf_probe_read_user()` of `[arg_start, arg_end)` from the tracepoint reads it without a page fault in practice. For a script, argv already has the interpreter rewrite (`/usr/bin/env node ./node_modules/.bin/vitest run`).

**Resolved path.** `bpf_d_path()` is not allowed here: on 6.8 it works only in iterators, sleepable LSM hooks and fentry on an allowlist (`security_file_open`, `vfs_getattr`, `filp_close` and a few others) ([bpf_trace.c:937-964](https://github.com/torvalds/linux/blob/v6.8/kernel/trace/bpf_trace.c#L937-L964)). Three ways round it: match on `bprm->filename` plus argv, which is enough for every entry on the runner list (`*/gradlew`, `*/node_modules/.bin/vitest`, `*/.venv/bin/pytest`); walk `dentry->d_parent` with CO-RE in a bounded loop, as Tetragon and Falco do; or, while the process is held (part 2), read `/proc/<pid>/exe`, `/proc/<pid>/cwd` and `/proc/<pid>/cmdline` from userspace. I recommend the first plus the third.

**Argv limits.** The kernel allows up to `MAX_ARG_STRINGS` strings of up to `MAX_ARG_STRLEN` (32 pages, 128 KiB on x86-64) each, with the total capped at a quarter of the stack rlimit ([exec.c:300, 469, 490-491](https://github.com/torvalds/linux/blob/v6.8/fs/exec.c#L490-L491)). BPF limits are the program's choice: the BPF stack is 512 bytes, so argv goes into a ring buffer reservation. bcc's libbpf `execsnoop` reads 20 args by default, at most 60, 128 bytes each ([execsnoop.h](https://github.com/iovisor/bcc/blob/v0.29.1/libbpf-tools/execsnoop.h)). For this gate, reading the first 512 bytes of the block in BPF is enough to classify (`docker build`, `go test`, `node …/vitest.mjs`); userspace reads the full `/proc/<pid>/cmdline` of a held process when it needs more.

**Containers.** The tracepoint is in the generic exec path with no namespace check, so it fires for every exec on the box, Docker and BuildKit RUN steps included. Tell host from container by cgroup: `bpf_get_current_ancestor_cgroup_id(level)` ([bpf.h helper doc](https://github.com/torvalds/linux/blob/v6.8/include/uapi/linux/bpf.h)) compared with the ids of `/user.slice` and the agent services' cgroups (`t3-serve@*.service`, `agent-pool-fallback@*`), which the loader writes into a map at start. Docker's containers and BuildKit's RUN steps live under `system.slice`, so they are skipped without looking at namespaces. The pid and mount namespace inums (`task->nsproxy->mnt_ns->ns.inum`, via CO-RE) are a second check if rootless Docker or Podman under `user.slice` ever appears; I found neither in use.

**No reboot.** `tp_btf`, raw tracepoints and fentry are tracing programs; they need BTF (present) and root, not `lsm=bpf`. Lockdown is `none`.

## 2. Pause

What the kernel does with each kind of hold, checked in v6.8 `kernel/signal.c`:
- A fatal signal on a stopped or frozen task: `complete_signal()` turns any signal whose default action terminates (SIGKILL, and SIGTERM/SIGINT/SIGHUP with no handler) into a group exit and wakes every thread ([signal.c:1034-1057](https://github.com/torvalds/linux/blob/v6.8/kernel/signal.c#L1034-L1057)); `get_signal()` checks for group exit before any stop or freezer trap ([signal.c:2728-2736](https://github.com/torvalds/linux/blob/v6.8/kernel/signal.c#L2728-L2736)). A just-exec'd process has run no code, so it has no handlers: SIGTERM from a harness timeout kills it. A signal the parent set to `SIG_IGN` stays ignored across exec (`nohup` and SIGHUP).
- SIGSTOP "always works", even in an orphaned process group ([signal.c:2823-2834](https://github.com/torvalds/linux/blob/v6.8/kernel/signal.c#L2823-L2834)), and the stop notifies the parent with `CLD_STOPPED`.
- A cgroup-frozen task sleeps in `do_freezer_trap()` with `TIF_SIGPENDING` cleared, so non-fatal signals wait and fatal ones still kill ([signal.c:2566-2591](https://github.com/torvalds/linux/blob/v6.8/kernel/signal.c#L2566-L2591)). No job-control notification goes to the parent. cgroup-v2.rst: "Processes in the frozen cgroup can be killed by a fatal signal… If a process is moved to a frozen cgroup, it stops" ([cgroup-v2.rst:977-1001](https://github.com/torvalds/linux/blob/v6.8/Documentation/admin-guide/cgroup-v2.rst?plain=1#L977-L1001)).

**Measured here** (my own `sleep`, stopped 0.3 s in and continued 1 s later, script in `/tmp/bgr-test/t.sh`): a non-interactive `bash -c` parent returned after **2.52 s**, normal, child rc 0. An interactive `bash -i` parent returned after **0.45 s** with child rc **147** (128+SIGSTOP), printed `[1]+ Stopped`, and the job was gone by the time SIGCONT came. libuv (Node's child_process) waits with `WNOHANG`, not `WUNTRACED` ([libuv process.c:162-166](https://github.com/libuv/libuv/blob/v1.x/src/unix/process.c#L155-L170)), so Node parents do not see stops.

| Hold | Race window | Seen by the parent | systemd and Delegate | SIGKILL, timeouts | If the daemon dies |
|---|---|---|---|---|---|
| (a) `bpf_send_signal(SIGSTOP)` in the exec tracepoint | **None.** Sent to `current` in process context through `group_send_sig_info()` ([bpf_trace.c:842-882](https://github.com/torvalds/linux/blob/v6.8/kernel/trace/bpf_trace.c#L842-L882)); handled on return to user, before the first instruction of the new image | Job-control shells: yes, the job is reported stopped and the prompt returns (measured). `bash -c`, `zsh -c` with `monitor` off (Claude's tool shell, measured), Codex's shell (not checked which flags it passes), Node, Python, Go, make: no | Touches no cgroup | Fatal signals kill it; Claude's Bash timeout and Ctrl-C still work | It stays stopped until something sends SIGCONT. Needs the in-kernel dead-man and `ExecStopPost` below |
| (b) userspace SIGSTOP after a ring buffer event | Wake-up plus daemon latency; the process runs its own code and can fork children that are not stopped | Same as (a) | None | Same as (a) | Same as (a), plus lost events | 
| (c) root daemon moves the pid into a frozen cgroup | Same as (b), plus migration cost: each move takes `cgroup_threadgroup_rwsem` for write ([cgroup.c:2415](https://github.com/torvalds/linux/blob/v6.8/kernel/cgroup/cgroup.c#L2415)) and without `favordynmods` that waits for an RCU grace period, so milliseconds; cgroup-v2.rst calls migration "relatively expensive" and "discouraged" as a control tool ([:595-604](https://github.com/torvalds/linux/blob/v6.8/Documentation/admin-guide/cgroup-v2.rst?plain=1#L595-L604)) | No, invisible to job control, and the user cannot undo it (moving back needs write access to the common ancestor, [:547-583](https://github.com/torvalds/linux/blob/v6.8/Documentation/admin-guide/cgroup-v2.rst?plain=1#L547-L583)) | The target must be a cgroup the daemon owns: a `Delegate=yes` service ("Never create your own cgroups below arbitrary cgroups systemd manages", systemd.io/CGROUP_DELEGATION). The held process leaves its pane's `MemoryMax=6G` scope; stopping the gate service with the default `KillMode=control-group` would kill held jobs | Fatal signals kill it | Stays frozen until `ExecStopPost` thaws the cgroup |
| (d) freeze the process's existing scope | Same as (b); no migration | No | Use the manager's own `Freeze()` (`systemctl --user freeze`, systemd 246+; "automatically thawed just before we execute a job against the unit, e.g. before the unit is stopped", systemctl(1) v255). Writing `cgroup.freeze` directly breaks "Never write to any of the attributes of a cgroup systemd created for you" | Fatal signals kill it | Stays frozen until thawed |

(d) fits Claude's per-command `run-*.scope`, which holds only the command. It does not fit a tmux pane: the pane's scope holds the person's shell and their claude, so freezing it freezes the terminal.

**Recommendation: (a), with four guards in the BPF program.**
1. Hold only outside job control. A job-control shell puts each job in its own process group and makes it the terminal's foreground group; a non-interactive shell does not. In BPF: skip the stop when the task leads its process group and has a controlling tty (`task->signal->tty`, pgid via CO-RE). Those terminal jobs are handled by the rule in part 7.
2. Reserve the ring buffer record first and send SIGSTOP only if the reservation succeeded, so a full buffer means "not held", never "held and unknown".
3. Record every held pid (with its start time) in a hash map pinned in bpffs, in the same program run before the signal. Cap it (for example 64 entries); a failed insert means no stop.
4. Dead-man: the daemon writes `bpf_ktime_get_ns()` into a map every second; the program holds nothing when that stamp is older than 5 s. A hung or dumping daemon then stops holding new execs within 5 s, without waiting for the watchdog.

On release, userspace sends SIGCONT through a pidfd (`pidfd_send_signal`), so a reused pid can never get it. `ExecStopPost=` (runs "after the service is stopped", including when it "exited unexpectedly", systemd.service(5) v255) runs `build-gate release-all`, which sends SIGCONT to every entry of the pinned map whose start time still matches.

Known gap: any process of the same user can `kill -CONT` a held job. That is a deliberate act, not an accident; the daemon sees it (the held process's next exec, or `signal:signal_generate`) and logs it. Freezer holds (c, d) have no such gap.

## 3. Account

**Cgroup facts.** A child "is born into the cgroup that the forking process belongs to" ([cgroup-v2.rst:267](https://github.com/torvalds/linux/blob/v6.8/Documentation/admin-guide/cgroup-v2.rst?plain=1#L267)), so `setsid`, double fork and reparenting to a subreaper keep it in the holder's cgroup. `cgroup.events` `populated` goes to 0 when no process is left in the sub-tree, with poll and inotify events ([:404-420](https://github.com/torvalds/linux/blob/v6.8/Documentation/admin-guide/cgroup-v2.rst?plain=1#L404-L420)).

**Why cgroup alone is not the key.**
- A tmux pane is one scope for the shell, its claude and everything they start. Keying nesting on that cgroup lets a second heavy command in the same pane run free.
- A Gradle daemon is born in the cgroup of the command that first started it. A later `./gradlew` from another command talks to it over a socket, and any heavy exec inside the daemon has neither the new holder's cgroup nor its parent chain.
- `populated=0` waits for every descendant. The Gradle daemon stops itself only after 3 hours idle by default (`org.gradle.daemon.idletimeout=10800000`, [Gradle build environment docs](https://docs.gradle.org/current/userguide/build_environment.html)), so a slot keyed on it would stay taken that long.

**Recommended key: a kernel-side job mark.**
- A `BPF_MAP_TYPE_TASK_STORAGE` map holds a job id per task (`bpf_task_storage_get` is allowed in tracing programs, [bpf_trace.c:1611](https://github.com/torvalds/linux/blob/v6.8/kernel/trace/bpf_trace.c#L1611)).
- The exec program marks a held candidate with its own job id. A `tp_btf/sched_process_fork` program copies the mark from parent to child. That tracepoint fires after `copy_process()` and before `wake_up_new_task()` ([fork.c:2902-2933](https://github.com/torvalds/linux/blob/v6.8/kernel/fork.c#L2902-L2933)), so the child carries the mark before it runs.
- Nested rule: an exec whose task carries any job mark passes without a slot. The mark survives `setsid`, daemonising and reparenting. Userspace cannot set or copy it: there is no environment token to forge.
- Work inside a Gradle daemon started by an earlier gated `./gradlew` also passes, because that daemon carries the earlier job's mark. That is the wanted result: the daemon only works for clients, and each client `./gradlew` takes its own slot.
- Release: a pidfd on the holder (the held process itself) becomes readable when it exits, `kill -9` included. The slot is freed then, even if a Gradle daemon it started lives on. Cgroup `populated` is not needed for release.

## 4. systemd slices

| Candidate role | Assessment |
|---|---|
| Job concurrency in systemd | None exists; [systemd#28075](https://github.com/systemd/systemd/issues/28075) is open. The slot table stays in the daemon. |
| A slice that holds queued jobs frozen | Not needed with hold (a). Needed only for hold (c), as a `Delegate=yes` service with `DelegateSubgroup=` (systemd 254+) and `KillMode=process`; see the costs in part 2. |
| `CPUWeight=` for agent command scopes | Works today (the `cpu` controller is enabled at the root). The SEV was IO-bound, so I expect a small effect. It can go in the existing `scope.d` drop-in if wanted. |
| `MemoryHigh=` | No. Reclaim under `MemoryHigh` refaults page cache, which adds reads on the slow disk, and `50-devvm-pane-cap.conf` already records why this box uses `MemoryMax` only. |
| `IOWeight=` | The brief says `io.weight` is inert without BFQ. More exactly: it is enforced by BFQ **or by iocost**. Here `CONFIG_BLK_CGROUP_IOCOST=y` and the root has `io.cost.qos`, but it is empty, so iocost is on for no device. cgroup-v2.rst: iocost "currently implements io.weight proportional control" and "is disabled by default and can be enabled by setting enable to 1", with optional read and write latency targets ([:1794-1840](https://github.com/torvalds/linux/blob/v6.8/Documentation/admin-guide/cgroup-v2.rst?plain=1#L1794-L1840)). Enabling it is a runtime write, no reboot, no scheduler change. Not tested: how its latency model behaves on a virtual disk whose real contention (etcd's VM) is on the host, and whether IO through `dm-0` is charged to the right cgroup. This is a separate experiment; it does not replace the admission gate. |
| `io.max` | A fixed cap; `devvm-io-guard` already uses it for emergencies. |

## 5. Failure modes and cost

| Failure | Effect on the box | What bounds it |
|---|---|---|
| Daemon crashes or is killed | Its link fds close and the kernel detaches the program (`bpf_link_release`, [syscall.c:2938](https://github.com/torvalds/linux/blob/v6.8/kernel/bpf/syscall.c#L2938); cilium/ebpf: `Close` "detaches the Program unless the Link is pinned"). New execs are not held. Already-held jobs stay stopped until `ExecStopPost` resumes them | Do not pin the link. Pin only the held-pids map. `ExecStopPost=build-gate release-all` |
| Daemon hangs with fds open | Execs are never blocked (a tracing program cannot sleep on userspace). Candidate execs are held until the dead-man stamp is 5 s old, then pass | Dead-man check in BPF; `WatchdogSec=` kills it; `ExecStopPost` resumes the held |
| Daemon core-dumps | Same as a hang while the dump is written: fds stay open until the dump ends. Unlike fanotify, the core-dump helper's own exec is not affected | Dead-man check; set `WatchdogSignal=SIGKILL` and `LimitCORE=0` so the watchdog does not start a dump on a slow disk (the default watchdog signal is SIGABRT, systemd.service(5)) |
| Ring buffer full | Reserve fails, nothing is held, the exec passes ungated | Size 1-4 MiB; count drops in a map and alert on them |
| Held-pids map full | The insert fails, nothing is held | Cap 64; log |
| BPF program bug | The verifier rejects unsafe programs at load. A logic error can only hold candidates or skip them, never block exec in general | Unit tests against `BPF_PROG_TEST_RUN` where supported; integration tests below |
| Kernel upgrade changes a struct | CO-RE relocations fail at load, so the daemon does not start and nothing is gated | Fail open; alert on the unit being down |

**Overhead.** Not measured; I had no root. The non-candidate path is a cgroup-ancestor check, a task-storage lookup and a hash lookup on `comm`; I expect well under 1 µs per exec, against an exec that costs hundreds of microseconds. At 37 forks/s that is under 0.01% of one CPU. A 1,000-exec burst costs about 1 ms of CPU in the program; only candidates write to the ring buffer. Candidate execs that turn out light pay a stop, a wake-up and a SIGCONT; to keep that rare, BPF classifies the common cases itself from a map the daemon loads from the same classification table the hook uses, and only ambiguous ones go to userspace. Measure with `kernel.bpf_stats_enabled=1` and `bpftool prog show` (`run_time_ns`/`run_cnt`) before going live.

## 6. Tooling

- **Go, cilium/ebpf** (recommended): pure Go loader, `bpf2go` generates bindings from the C program at build time, `link.AttachTracing` for `tp_btf`, `ringbuf.NewReader` with deadlines, `Link.Close` detaches unless pinned (cilium/ebpf docs, "Attaching programs"). Ubuntu ships 0.11.0 (`golang-github-cilium-ebpf-dev`); use the module from the Go proxy instead and pin the version in `go.mod`. A static Go binary avoids Python's start-up IO and GC pauses that the existing plan flagged.
- **C, libbpf**: `libbpf1` 1.3.0 is installed and `libbpf-dev` 1.3.0 is available; skeletons via `bpftool gen skeleton` (`/usr/sbin/bpftool` from `linux-tools-common`). bcc's `libbpf-tools/execsnoop.bpf.c` is a working starting point for the exec event.
- The BPF C needs `clang` (18 in noble) at build time only; build in GitHub Actions per ADR-0002 and ship the binary through the playbook.
- **bpftrace 0.20.2** (installed): enough to prototype part 1 as root (`tracepoint:sched:sched_process_exec`, `cgroup`, `comm`, `join(args.argv)` on `sys_enter_execve`). Not enough for the hold: `signal()` is listed for kprobes, uprobes, USDT and profile probes, needs `--unsafe`, and `str()` stops at `BPFTRACE_MAX_STRLEN`, default 64 bytes, "in practice… about 200" (`man bpftrace`). No task storage, no pinned maps from a script.

## 7. Recommended design under the pivot

```text
exec ─► tp_btf/sched_process_exec (BPF, never blocks)
         ├─ not under user.slice / agent services ─► pass   (Docker, BuildKit, system)
         ├─ task has a job mark ─► pass                     (nested, Gradle daemon, setsid)
         ├─ not a candidate (comm + argv map) ─► pass
         ├─ job-control foreground job ─► event only, no hold (terminal rule)
         └─ candidate: reserve event, record pid, mark job, SIGSTOP
                       └─► daemon: classify with full argv
                              light ─► SIGCONT now
                              heavy ─► slot free and PSI full < 40% ? SIGCONT : queue
                                       notice to /proc/<pid>/fd/2 (O_NONBLOCK)
```

What changes in `specs/010-build-gate/plan.md`:
- **Removed**: the fanotify listener (way in C) and the PATH shims with their profile, zshenv and T3 drop-ins (way in B). The shell-snapshot problem goes away with them.
- **Removed as enforcement**: slot acquisition in `claude-command-scope` and `agent-shell`. BPF sees every agent command's execs, so a second way in adds code and a second classification path for no new coverage.
- **Kept**: the daemon's slot table, FIFO, per-user cap, PSI admission check, 30-minute wait limit, journal log line.
- **Kept, as advice only: the Claude PreToolUse hook.** Without it a held foreground command sits until the Bash timeout (120,000 ms default) kills it and the agent retries. The hook asks the daemon whether a slot is free; if not, it returns `updatedInput` with `run_in_background: true` and `timeout: 7200000` plus the queue notice. It holds nothing; any error exits 0 with no output, and the BPF hold still applies. It must use the same classification table as the BPF map.
- **Codex** needs no hook rewrite: its commands run non-interactively and are held by BPF like any other.
- **Terminal jobs** (job-control foreground jobs in a tmux pane or T3 terminal): SIGSTOP would hand the prompt back with the job stopped (measured above), so they are not held. My recommendation is that they take a slot as observed holders, admitted over the cap, so agents queue behind them. This lets a person at a terminal start a heavy job while 3 are running, which differs from the spec's "no bypass"; the alternative that keeps it is hold (c) with its migration cost and the loss of the pane's memory cap while held. **This is the owner's decision.**

Failure modes of the design, in one line each: daemon death resumes the held and gates nothing (fail open); daemon hang gates nothing after 5 s and the watchdog resumes the held; nothing in this design can block an exec that is not a candidate; a user can bypass a hold on purpose with `kill -CONT`; a kernel struct change stops the daemon from loading (fail open, alerted).

### Tests that must pass before it goes live

1. Fail-open on death: hold 5 candidates, `kill -9` the daemon; all 5 run within `ExecStopPost`'s time, and new candidates are not held.
2. Fail-open on hang: `SIGSTOP` the daemon; new candidates pass within 5 s; the watchdog kills the daemon within `WatchdogSec` and the held resume.
3. Core dump: `kill -ABRT` the daemon with `LimitCORE` unset in a test unit; execs everywhere keep working during the dump.
4. No race: a heavy candidate that forks at once (`go test ./...`) is stopped before any child exists (`/proc/<pid>/task/*/children` empty while held).
5. Visibility: held commands under `bash -c`, `zsh -c` with the Claude snapshot, Codex shell commands, Node `child_process` and Python `subprocess` finish with the right exit code; an interactive `bash -i` job is never stopped.
6. Kill paths: SIGTERM, SIGINT and SIGKILL each end a held process; Claude's Bash timeout ends a held command.
7. Nesting: `./gradlew test` whose build runs `npm install`; a `setsid` child; a Gradle daemon reused by a second `./gradlew` from a later command; none waits on itself.
8. Containers: `docker build` with `RUN npm install` and `RUN pytest` takes one slot (the `docker` client) and nothing inside BuildKit is held.
9. Slot release on `kill -9` of the holder while its Gradle daemon lives on.
10. Classification parity: the hook and the BPF map agree on every row of `contracts/classification.md`, light rows included (`docker ps`, `go version`, `bun run dev`).
11. Pid reuse: `release-all` never signals a pid whose start time changed.
12. Overhead: `bpf_stats` `run_time_ns/run_cnt` at the 37/s background rate and over a 1,000-exec burst; exec latency with and without the program.
13. Load: replay the SEV (10 agents, mixed builds); at most 3 heavy jobs run, and `full avg10` stays under the admission threshold before each admission.

Confidence: high for the kernel, helper and systemd facts, which are cited to v6.8 source and systemd 255 docs, and for the two stop-visibility measurements. Medium for the design: nothing here has run as root on this box. Untested items: argv reads at the tracepoint for every runner, the job-control test in BPF, the overhead numbers, and iocost on this virtual disk.
