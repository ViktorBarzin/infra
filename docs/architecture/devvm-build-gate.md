# Devvm build gate

The devvm's disk is one slow spindle shared with the Kubernetes cluster. On 2026-12-27 about 10 agents ran builds and tests at once and stalled it for everyone ([post-mortem](../post-mortems/2026-12-27-devvm-agent-io-stall.md)). The build gate runs at most 3 heavy builds and tests from agents' process trees at once and queues the rest. Spec: `specs/010-build-gate/spec.md`; design and contracts: `specs/010-build-gate/`.

```text
exec in an agent's tree ─► BPF (sched_process_exec) ─► event to the daemon; the command keeps running
                                                          │
                     build-gate daemon classifies the full argv
                       light ─► nothing
                       nested (same process group as a holder, or below one) ─► runs in the holder's slot
                       heavy ─► slot free ? job mark, 4 CPUs : freeze, queue, notice on stderr; thaw on admission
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
- For a user in `--offload-users` (`wizard` in `build-gate.service`: the users who may use the Precision, ADR-0071), the line ends with a suggestion to run the work on the Precision instead: `homelab precision on`, the T3 environment "Precision", then `homelab precision off`. Nothing moves the work by itself.
- Claude Code: a PreToolUse hook (`scripts/workstation/agent-hooks/build-gate-hook.py`) asks the daemon before a heavy Bash call. The hook command runs `homelab hook build-gate`, a Go port that answers in a few milliseconds (`cli/hook.go`), and falls back to the script when that binary is missing or too old. When no usable slot is free it moves the call to the background with a 2-hour timeout and tells the agent it is queued; in T3 Code it also tells it to call `t3_background_wait`. Heavy work nested in a script is held in the foreground; Claude Code moves a foreground command that reaches its timeout to the background, where it keeps waiting.
- Codex and Pi need no hook: their commands are held like any other.

## Operating it

```sh
build-gate status | jq .            # holders, waiters, PSI, light results counted
journalctl -t build-gate -f         # admit, wait, nested, release, timeout, resumed-by-other, hold-failed, signalled, fail-open
sudo systemctl stop build-gate      # rollback: every held command is thawed at once
```

## How a command waits

The gate holds a waiting command with the cgroup v2 freezer, not a signal. It makes `build-gate-hold-<pid>`, a child of the command's own cgroup, freezes it, and moves the command and the processes it has started into it. On admission it moves them back to their own cgroup while the hold is still frozen, so none can fork into a hold that is no longer frozen, then removes it. A waiter that ends while frozen has its hold removed. Only a frozen hold counts as held: a process in a leftover thawed hold is held like any other. A child of the command's own cgroup keeps its scope's memory cap and IO weight.

Why not SIGSTOP, which the gate used until 2026-12-28: a stopped child is reported to its parent. Claude Code's shell snapshot turns job control on (`set -o monitor`), so bash saw a held build as a stopped job, ran the next step without it and killed it on exit (infra#359). A frozen task is not reported to its parent; the shell waits until the thaw. `scripts/build-gate/freezer_test.go` checks this on the box.

A command runs for the few milliseconds between its exec and the freeze. Light commands are never paused.

`echo 0 > /sys/fs/cgroup/<its cgroup>/cgroup.freeze` on a waiting command lets it run; the gate logs `resumed-by-other` and counts it as a holder. A command the gate cannot freeze runs, is logged `hold-failed`, and is counted the same way.

## Failure behaviour

| Failure | Effect |
|---|---|
| Daemon killed or stopped | `ExecStopPost=build-gate release-all` thaws every `build-gate-hold-*` cgroup and zeroes the dead-man stamp; the kernel reports nothing new |
| Daemon hung | It stops writing the dead-man stamp; 5 s later the kernel reports nothing new, so nothing new is held; at 10 s the watchdog kills it (SIGKILL, no core) and systemd restarts it |
| Daemon restarted | Links and maps are pinned in `/sys/fs/bpf/build-gate/`, so marks survive; held heavy commands are thawed and counted as holders, so the count can exceed 3 for a while |
| SIGTERM or SIGINT to a held command | A frozen task takes no signal but SIGKILL until it is thawed (`get_signal` traps it first, v6.8); the daemon sees the pending signal on its next tick, thaws the command, and the signal ends it |
| Kernel struct change after an upgrade | The program fails to load, the unit fails, and nothing is gated |

Cost, measured on 2026-12-27 with `kernel.bpf_stats_enabled`: 1.6-1.7 µs per exec outside agent trees, 2.2 µs inside, 0.6-2.6 µs per fork, about 21 µs per candidate exec.

## Scope

Known ways heavy work leaves an agent's tree before it runs: `ssh localhost`, `systemd-run --user` without `--scope`, a tmux session the agent starts, and `docker run` of a test inside a container. Docker builds hold a slot through the `docker` client; the work itself runs in dockerd under `docker.slice`.

## Related

- iocost and the IO weights that decide who waits for the disk: [devvm-io-guard.md](devvm-io-guard.md), "iocost".
- Install: `playbooks/devvm.yml`, tasks tagged `build-gate`. Tests: `cd scripts/build-gate && GOTOOLCHAIN=local go test ./...`; `python3 -m pytest -q scripts/workstation/agent-hooks/test_build_gate_hook.py`. CI: `.github/workflows/build-gate.yml` also regenerates the BPF object and fails on a diff.
