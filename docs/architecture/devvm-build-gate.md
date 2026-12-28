# Devvm build gate

The devvm's disk is one slow spindle shared with the Kubernetes cluster. On 2026-12-27 about 10 agents ran builds and tests at once and stalled it for everyone ([post-mortem](../post-mortems/2026-12-27-devvm-agent-io-stall.md)). The build gate runs at most 3 heavy builds and tests from agents' process trees at once and queues the rest. Spec: `specs/010-build-gate/spec.md`; design and contracts: `specs/010-build-gate/`.

**Status: off since 2026-12-28** (`devvm_build_gate_enabled: false` in `playbooks/devvm.yml`, infra#359). Agent shells run with job control on: Claude Code's bash snapshot sets `set -o monitor`. Under job control, bash's wait reports the gate's SIGSTOP as a stopped job, so a command like `python3 edit.py && next` printed `Stopped` and went on without the held step, 10 times out of 10. The gate comes back once it holds a command in a way the parent shell's wait does not see.

```text
exec in an agent's tree ─► BPF (sched_process_exec) ─► SIGSTOP before the first instruction
                                                          │
                     build-gate daemon classifies the full argv
                       light ─► resume
                       nested (same process group as a holder, or below one) ─► resume in the holder's slot
                       heavy ─► slot free ? job mark, 4 CPUs, resume : queue, notice on stderr
```

## What it gates

- **Whose work**: processes below an agent root: `claude`, `codex`, `pi`, and Claude Code or Pi started through `node`. A kernel mark set at the root's exec is copied at every fork. People's terminals (tmux, T3 terminals, ssh), cron, system services and containers carry no mark and are never held. An exec of `tmux` clears the mark, so a tmux server an agent starts does not mark a person's panes.
- **What is heavy**: image builds, dependency installs, test suites and compilers; the table is `specs/010-build-gate/contracts/classification.md`, implemented in `scripts/build-gate/classify.go`.
- **One agent tool call is one job**: commands in the same process group as a holder, and every process below a holder (`setsid`, Gradle daemons included), share its slot.

## Admission

- 3 slots on the box.
- With no holder, the next job starts whatever the IO pressure. With at least one, another starts only while `/proc/pressure/io` `full avg10` is under 40%, checked every second. Other VMs alone can keep the stall over 40%, and without this floor no agent build would start.
- A user who holds 2 slots waits while another user waits; alone, one user may use all 3.
- An admitted job is pinned to its slot's 4 CPUs (slot 0: 20-23, 1: 24-27, 2: 28-31). Go, the JVM, vitest and jest size their worker pools from the CPUs they may use, so this caps their parallelism at 4.
- A job waits at most 2 hours, then gets a message on stderr and is ended.

## What an agent sees

- Waiting: one stderr line, `build-gate: waiting, 3 of 3 build slots in use. Holders: <user> <command> (<time>), .... It starts when one ends; after 2h0m0s waiting it stops.`
- Claude Code: a PreToolUse hook (`scripts/workstation/agent-hooks/build-gate-hook.py`) asks the daemon before a heavy Bash call. When no usable slot is free it moves the call to the background with a 2-hour timeout and tells the agent it is queued; in T3 Code it also tells it to call `t3_background_wait`. Heavy work nested in a script is held in the foreground; Claude Code moves a foreground command that reaches its timeout to the background, where it keeps waiting.
- Codex and Pi need no hook: their commands are held like any other.

## Operating it

```sh
build-gate status | jq .            # holders, waiters, PSI, light results counted
journalctl -t build-gate -f         # admit, wait, nested, release, timeout, resumed-by-other, signalled, fail-open
sudo systemctl stop build-gate      # rollback: every held command resumes at once
```

`kill -CONT <pid>` on a waiting command lets it run; the gate logs `resumed-by-other` and counts it as a holder.

## Failure behaviour

| Failure | Effect |
|---|---|
| Daemon killed or stopped | `ExecStopPost=build-gate release-all` resumes every held command and zeroes the dead-man stamp; the kernel holds nothing new |
| Daemon hung | It stops writing the dead-man stamp; 5 s later the kernel holds nothing new; at 10 s the watchdog kills it (SIGKILL, no core) and systemd restarts it |
| Daemon restarted | Links and maps are pinned in `/sys/fs/bpf/build-gate/`, so marks survive; held heavy commands are resumed and counted as holders, so the count can exceed 3 for a while |
| SIGTERM or SIGINT to a held command | The kernel does not deliver them to a stopped task (`complete_signal`, v6.8); the daemon sees the pending signal on its next tick, resumes the command, and the signal ends it before its first instruction |
| Kernel struct change after an upgrade | The program fails to load, the unit fails, and nothing is gated |

Cost, measured on 2026-12-27 with `kernel.bpf_stats_enabled`: 1.6-1.7 µs per exec outside agent trees, 2.2 µs inside, 0.6-2.6 µs per fork, about 21 µs per candidate exec. Every `node` and `python` exec in an agent tree is stopped and resumed once for classification, about 1 ms.

## Scope

Known ways heavy work leaves an agent's tree before it runs: `ssh localhost`, `systemd-run --user` without `--scope`, a tmux session the agent starts, and `docker run` of a test inside a container. Docker builds hold a slot through the `docker` client; the work itself runs in dockerd under `docker.slice`.

## Related

- iocost and the IO weights that decide who waits for the disk: [devvm-io-guard.md](devvm-io-guard.md), "iocost".
- Install: `playbooks/devvm.yml`, tasks tagged `build-gate`. Tests: `cd scripts/build-gate && GOTOOLCHAIN=local go test ./...`; `python3 -m pytest -q scripts/workstation/agent-hooks/test_build_gate_hook.py`. CI: `.github/workflows/build-gate.yml` also regenerates the BPF object and fails on a diff.
