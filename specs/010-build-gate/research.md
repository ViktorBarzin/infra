# Research: devvm build gate

Full sources: `docs/plans/2026-12-27-devvm-build-gate-research.md` (harness options, fanotify) and `docs/plans/2026-12-27-build-gate-bpf-research.md` (BPF, kernel citations). This file records the decisions.

## Way in: BPF exec tracepoint, hold with the cgroup freezer
- **Decision** (revised 2026-12-28): `tp_btf/sched_process_exec` reports the candidate; the daemon freezes a waiter in a child cgroup of its own. The first build used `bpf_send_signal(SIGSTOP)`; a job-control parent shell reports a stopped child and moves on (exit 147), which broke agents' commands (infra#359). A frozen child is not reported; checked on the devvm, kernel 6.8 (`freezer_test.go`).
- **Rationale**: a tracing program cannot block exec; the stop lands before the new image's first instruction; fatal signals still kill a held process; no reboot (BTF present, lockdown none).
- **Alternatives**: fanotify `FAN_OPEN_EXEC_PERM` (a dead or dumping listener can deny every exec on the box); BPF LSM (needs `lsm=bpf` and a reboot, and can only deny); PATH shims (Claude's shell snapshot re-exports `PATH` after the wrapper, verified 2026-12-27); cgroup freezer holds (migration cost, loses the pane memory cap).

## Agent trees by task mark
- **Decision**: the exec program sets an `agent` mark when an agent root starts (classification.md); the fork program copies it. Pre-existing processes are marked once at daemon start through task storage updates keyed by pidfd (`bpf_pid_task_storage_update_elem`, `kernel/bpf/bpf_task_storage.c`).
- **Rationale**: a person's tmux pane and the claude inside it share one scope, so cgroups cannot tell them apart; T3's terminals are children of the T3 server, which is not an agent root, so they stay unmarked (`gate.terminals-ungated`).
- **Alternatives**: cgroup ancestry (cannot separate a pane from its claude, and Codex has no per-command scope).

## Nesting by job mark
- **Decision**: the daemon writes a job id into the task storage of a process it admits, inherited at fork; any exec with a job id passes. A candidate in the same process group as a holder, or below one, shares the holder's slot (owner's decision 2026-12-27: one agent tool call is one job).
- **Rationale**: survives `setsid`, double fork, reparenting and Gradle daemons; programs cannot set or copy it, so it is no bypass. Setting it only at admission means a light command that matched a candidate comm never lets its children through. The pgid rule prevents a pipeline of two heavy commands from deadlocking on its own pipe.

## Worker caps by CPU affinity
- **Decision**: on admission, `sched_setaffinity` of every thread in the admitted command's tree to its slot's 4 CPUs; children inherit it.
- **Rationale**: measured 2026-12-27 under `taskset -c 0-3`: Go `runtime.NumCPU` 4, JVM `availableProcessors` 4, Node `os.availableParallelism()` 4. Current jest-config and vitest size their pools with `availableParallelism()` (read from the npm tarballs). Go's default `-p` is GOMAXPROCS; Gradle's default workers is the processor count.
- **Alternatives**: env vars or flags per tool (needs every harness to set them; Codex has no wrapper; jest has no env var).

## Library and build
- **Decision**: Go 1.22 with cilium/ebpf v0.17.3; `bpf2go` output committed; the playbook builds with `go build` on the box as for `t3-dispatch`; GitHub Actions regenerates and diffs.
- **Rationale**: the box's Go is 1.22.2; cilium/ebpf v0.18.0 and later need 1.23 (their `go.mod`, Go proxy, 2026-12-27). Committed objects mean no clang on the box.
- **Alternatives**: libbpf C daemon (more code for the socket and slot logic); bpftrace (cannot hold, no task storage).

## Classification owner
- **Decision**: the daemon classifies; the BPF program stops every marked exec whose comm is in a candidate map the daemon loads from the same table, with no argv test in the kernel; the Claude hook asks the daemon.
- **Rationale**: one table, so the kernel decision and the hook's advice cannot disagree (BPF research test 10).

## Pressure rule source
- **Decision**: `/proc/pressure/io` `full avg10`, read each second.
- **Rationale**: procfs is in memory; it is the signal the SEV was measured with and the guard already uses.
- **Floor**: with no holder, the next job is admitted whatever the stall (owner's decision 2026-12-27). Other VMs alone held the devvm's stall at 61% that evening, with reads at 120-140 ms and the IO guard logging `reason=host`; a strict 40% rule would have admitted nothing.

## Timeout action
- **Decision**: after 2 h, a stderr message and SIGTERM.
- **Rationale**: the held process has run no code, so SIGTERM ends it with status 143 and the agent sees a non-zero exit with the reason.
