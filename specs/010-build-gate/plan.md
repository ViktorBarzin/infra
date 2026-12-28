# Implementation Plan: devvm build gate

**Branch**: `wizard/build-gate` | **Date**: 2026-12-27 | **Spec**: [spec.md](spec.md)

## Summary

One root daemon, `build-gate`, loads two BPF programs and owns 3 slots. The kernel stops a candidate in an agent's process tree with SIGSTOP before its first instruction; the daemon classifies it from its full argv and either resumes it at once (light or nested), admits it to a slot (job mark, 4 CPUs, then SIGCONT), or queues it with a notice on its stderr. A kernel task mark, inherited at fork, marks agent trees and slot holders' trees, so terminals pass and nested work never waits. One agent tool call (one process group) is one job. A Claude Code PreToolUse hook moves a heavy Bash call to the background only when the daemon says no usable slot is free.

```text
exec ─► tp_btf/sched_process_exec (BPF, never blocks)
         ├─ comm is tmux ─► clear marks, pass
         ├─ agent root ─► set agent mark, pass
         ├─ no agent mark ─► pass                         (terminals, cron, services, containers)
         ├─ job mark ─► pass                              (nested, Gradle daemon, setsid)
         ├─ comm not in candidate map ─► pass
         ├─ dead-man stamp older than 5 s ─► pass
         └─ reserve ringbuf, insert held map, SIGSTOP     (any failure: pass, count a drop)
                └─► daemon: classify full argv
                       light ─► SIGCONT
                       same pgid as a holder, or a holder is an ancestor ─► job mark, holder's CPUs, SIGCONT
                       heavy ─► no holders, or a slot usable and PSI full avg10 < 40% ?
                                  job mark, 4 CPUs, SIGCONT : queue + notice
```

## Technical Context

**Language/Version**: Go 1.22 (Ubuntu 24.04 `golang-go`, the box's only Go) for the daemon and CLI; BPF C compiled by clang 18 through `bpf2go`; Python 3.12 for the Claude hook, as every other agent hook.

**Primary Dependencies**: `github.com/cilium/ebpf` v0.17.3, the newest release whose `go.mod` accepts Go 1.22 (v0.18.0 needs 1.23). `golang.org/x/sys/unix` for pidfd and `sched_setaffinity`.

**Storage**: none on disk. Slot state lives in the daemon and in two maps pinned under `/sys/fs/bpf/build-gate/` (memory), so a restarted daemon finds its holders and the held.

**Testing**: `go test` for classification, slot accounting, FIFO and the per-user rule, timeouts and kill -CONT detection, against a fake kernel interface. pytest for the hook. A root-only integration script runs the go-live tests on the devvm (quickstart.md). GitHub Actions runs `go vet`, `go test` and regenerates the `bpf2go` output, failing on any diff (ADR-0002).

**Target Platform**: the devvm, Ubuntu 24.04, kernel 6.8 with BTF, lockdown none, systemd 255, cgroup v2.

**Project Type**: system daemon plus a small CLI and one agent hook, installed by Ansible.

**Performance Goals**: an agent's light command at most 5 ms slower (`outcome.light-commands-unaffected`). Measured at build: 1.6-1.7 µs per exec outside agent trees, 2.2 µs inside, about 21 µs per candidate exec; a light candidate about 1 ms end to end.

**Constraints**: never hold an exec that is not a candidate (`safety.never-blocks-exec`); fail open on death, hang and core dump (`safety.*`); no disk reads in the event loop after start; no bypass beyond a logged `kill -CONT`.

**Scale/Scope**: 3 users with agents, about 40 agent sessions at peak, 3 slots, 32 CPUs.

## Constitution Check

| Principle | Status |
|---|---|
| I. Declared state only | Pass: binary built and installed by `playbooks/devvm.yml` from repo source, as `t3-dispatch` is; `--check --diff` before apply (`ops.declared`). |
| II. Public repo | Pass: no secrets. |
| III. Docs move with the system | Pass: new `docs/architecture/devvm-build-gate.md`; updates to `devvm-io-guard.md`, `multi-tenancy.md`, `AGENTS.md`; post-mortem `docs/post-mortems/2026-12-27-devvm-agent-io-stall.md`. |
| IV. Test first | Pass: each requirement ID gets a failing test before code; root-only tests in quickstart.md. |
| V. Budget outside calls | Not applicable. |

## Design

### BPF (`bpf/gate.bpf.c`)

- `tp_btf/sched_process_fork`: copy the parent's task storage (`agent`, `job`) to the child before it runs.
- `tp_btf/sched_process_exec`: apply the decision tree above. A candidate is a marked task whose comm is in the candidate map (classification.md): no argv test in the kernel, so leading flags and interpreter words cannot hide a heavy command. It gets a ring buffer record (pid, start time, uid, pgid, comm, first 512 bytes of argv), an entry in the pinned `held` map (cap 64), then `bpf_send_signal(SIGSTOP)`. A failed task storage read, reserve or insert holds nothing and counts a drop. The kernel never sets the job mark; the daemon does, at admission.
- No job-control test: terminals carry no agent mark, Claude's tool shell has job control off, and a PTY-spawned Codex command leads its own group with a tty, which such a test would have let through.
- Dead-man: the daemon writes `bpf_ktime_get_ns()` to `alive` every second; the exec program holds nothing when it is older than 5 s. The fork program keeps copying marks while the daemon is down.
- Links and every map are pinned under `/sys/fs/bpf/build-gate/`, so a daemon restart keeps the programs and the marks. `build-gate detach` unpins them for removal.
- A failed mark copy at fork (task storage creation can fail while the per-CPU lock is busy, `bpf_task_storage.c:38-48`) counts a drop; the daemon's ancestor and pgid checks catch a child that lost its job mark, so it never waits behind its own parent.

### Daemon (`build-gate run`, `build-gate.service`)

- `Type=notify`, `WatchdogSec=10`, `WatchdogSignal=SIGKILL`, `LimitCORE=0`, `Restart=always`, `ExecStopPost=/usr/local/bin/build-gate release-all`, `OOMScoreAdjust=-1000`.
- Start: load or reuse the pinned programs and maps; count every running `held` entry as a holder (`resumed-by-other`), so a restart never leaves the old daemon's waiters uncounted. On the first load only, walk `/proc` and mark the descendants of running agent roots through task storage updates keyed by pidfd; that marks thread-group leaders only (`bpf_task_storage.c:133-141`), so threads that already exist stay unmarked until their session restarts. The unit starts before `user@.service`, which runs each user's T3, so after a reboot every agent root is marked at exec.
- Memory: `mlockall(MCL_CURRENT|MCL_FUTURE)` after start (`LimitMEMLOCK=infinity`), so its pages are never read back from the slow disk.
- Event loop: ring buffer events, pidfd exits, a 1 s tick (dead-man stamp, PSI read, admission retry, waiter state check, timeouts), socket requests. Every `held` entry is deleted when it is resolved: light, nested, admitted, timed out or gone.
- Nested: a candidate whose pgid equals a holder's, or that has a holder among its ancestors (`/proc/<pid>/stat` ppid chain), gets the job mark and the holder's CPUs and is resumed without a slot (`slots.one-call-one-job`, `slots.nested-reuse`).
- Admit, on every event and every tick: with no holders, the first waiter at once; otherwise the first waiter in FIFO order whose user is under the cap (`slots.user-limit`), only while PSI `full avg10` < 40 (`slots.pressure-admit-floor`). Admission writes the job mark through a pidfd-keyed task storage update (the process is stopped and single-threaded, `exec.c:1278`), sets CPU affinity to the slot's 4 CPUs (slot 0: 20-23, 1: 24-27, 2: 28-31, away from the low CPUs most services start on), then sends SIGCONT through the pidfd.
- Notice: one line written to `/proc/<pid>/fd/2` from a separate goroutine with no wait, because Claude's fd 2 is a file on the slow disk and the write can block; the event loop never waits on it.
- Timeout: after 2 h a waiter gets a stderr message and SIGTERM, then SIGKILL 10 s later.
- Signals: the kernel does not deliver SIGTERM or SIGINT to a stopped task (`wants_signal()` in `complete_signal()`, v6.8; found at build). Every tick the daemon checks each waiter for a pending signal that would end it and is neither blocked nor ignored, resumes it, and the signal ends it before its first instruction (`event=signalled`). SIGKILL needs no help.
- kill -CONT: a waiter whose `/proc/<pid>/stat` state is no longer `T` becomes a holder and is logged `resumed-by-other`.
- Release: a readable pidfd means exit; the slot frees and the next waiter is admitted.
- Socket `/run/build-gate/sock` (mode 0666, `SO_PEERCRED`): `status` and `would-wait <command>` (contracts/protocol.md).
- Log: one journald line per event (`ops.observable`).

### `build-gate release-all`

Zeroes the dead-man stamp, sends SIGCONT through a pidfd to every `held` entry whose start time still matches, moves each heavy one into `holders` without a slot and with a job mark, so the next daemon counts it, and clears `held`. Runs from `ExecStopPost`, so a dead daemon leaves nothing stopped.

### Claude hook (`scripts/workstation/agent-hooks/build-gate-hook.py`)

A `PreToolUse` hook on `Bash`, listed in `hooks.json` for Claude only. It sends `would-wait <command>` to the socket with a 200 ms budget. On `yes` it returns `updatedInput` with the original command, `run_in_background: true`, `timeout: 7200000`, and `additionalContext` with the queue note: the command is queued, wait for it before ending the turn, and, when `T3CODE_THREAD_ID` is set, call `t3_background_wait`. Any error, timeout or `no`: exit 0 with no output. The daemon owns classification, so the hook has none of its own. A `no` for a heavy command reserves a slot for that user for 10 s, so ten hooks asking at once do not all hear `no`. The hook sees only the command text, so heavy work nested in `make test` or a script gets `no` and is held in the foreground; Claude Code moves a foreground command that reaches its timeout to the background, where it keeps waiting.

### Ansible

Tasks in `playbooks/devvm.yml`: `go build` into a temp dir as for `t3-dispatch` (the BPF objects are committed, so the box needs no clang), install `/usr/local/bin/build-gate` and the unit, enable and start, restart on a binary change. The hook ships through the existing agent-hooks install and `render.py`.

## Project Structure

### Documentation (this feature)

```text
specs/010-build-gate/
├── spec.md
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
└── contracts/
    ├── protocol.md
    └── classification.md
```

### Source Code (repository root)

```text
scripts/build-gate/
├── go.mod, go.sum
├── main.go                 # run, release-all, status, classify
├── bpf/gate.bpf.c          # the programs and maps
├── gate_bpfel.go, gate_bpfel.o   # bpf2go output, committed, CI-checked
├── classify.go             # contracts/classification.md
├── slots.go                # table, FIFO, user cap, PSI rule
├── kernel.go               # interface over BPF maps, pidfd, signals, /proc
└── *_test.go
scripts/workstation/agent-hooks/build-gate-hook.py, test_build_gate_hook.py
playbooks/files/devvm/build-gate.service
.github/workflows/build-gate.yml
docs/architecture/devvm-build-gate.md
docs/post-mortems/2026-12-27-devvm-agent-io-stall.md
```

**Structure Decision**: one Go binary for daemon and CLI, so classification has one implementation that both the kernel decisions and the hook's question use. The BPF candidate and root maps are generated from the same Go table at load time.

## Complexity Tracking

| Choice | Why needed | Simpler option rejected because |
|---|---|---|
| BPF exec tracing with a SIGSTOP hold | Sees every agent exec, nested and by path, with no race and no way to block a non-candidate | fanotify perm events could freeze every exec on the box; PATH shims are overwritten by Claude's shell snapshot (research docs) |
| Kernel task mark for agent trees and nesting | cgroups do not separate a person's tmux pane from the claude in it, and a Gradle daemon keeps the cgroup of its first client | Cgroup keys and parent chains miss `setsid`, daemons and panes (BPF research, part 3) |
| CPU affinity as the worker cap | One mechanism caps go, gradle, vitest and jest, which all size pools from available CPUs (checked 2026-12-27) | Per-tool env or flags need a wrapper per harness, and Codex has none |
