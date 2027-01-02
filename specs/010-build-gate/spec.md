# Feature Specification: devvm build gate

**Feature Branch**: `wizard/build-gate`

**Created**: 2026-12-27

**Status**: Draft

**Input**: Grilling session in the "Devvm agent stall SEV" thread, 2026-12-27. Every decision below was settled there. Research: `docs/plans/2026-12-27-devvm-build-gate-research.md` (harness options, fanotify) and `docs/plans/2026-12-27-build-gate-bpf-research.md` (the BPF design this spec follows).

## Why

On 2026-12-27 about 10 AI agents each ran local builds and tests on the devvm at the same time: docker buildx, gradle, bun install, vitest, pytest, and go build with 14 workers. The devvm's disk is a 7200 rpm spindle shared with the Kubernetes cluster. IO full stall reached 80%, read latency 150-226 ms (normal about 10 ms) and load 116. Every agent and every person on the box stalled until the agents were paused. Nothing limited how much heavy work ran at once, and each stalled agent stayed alive longer while new ones arrived, so the load only grew.

iocost went live the same day (`docs/architecture/devvm-io-guard.md`, "iocost"). In an A/B with ten heavy jobs it cut a light reader's p95 from 597 ms to 219 ms, but the box's IO full stall stayed at 72-77%: weights decide who waits, not how much heavy work runs. This gate limits the count.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Agents' heavy work queues instead of piling up (Priority: P1)

Many agents start builds and tests at once. Only a few run at the same time; the rest wait their turn, so the disk stays responsive and every job finishes.

**Why this priority**: This is the SEV. Without it the box stalls again the next time agents fan out.

**Independent Test**: Start 6 heavy commands from agents of 2 users at once and watch at most 3 run, with the rest starting as slots free.

**Acceptance Scenarios**:

1. **Given** 3 heavy agent commands are running, **When** an agent starts a 4th, **Then** it waits and starts only when one of the 3 ends.
2. **Given** user A's agents run 2 heavy commands and 1 slot is free, **When** user A's agent starts a 3rd and user B's agent starts 1, **Then** user B's command runs and user A's 3rd waits.
3. **Given** user A's agents run 2 heavy commands and no other user is waiting, **When** user A's agent starts a 3rd, **Then** it runs in the 3rd slot.
4. **Given** 1 heavy command runs and devvm IO full stall is above 40%, **When** an agent starts a heavy command, **Then** it waits until the stall drops under 40% or the running one ends.
5. **Given** no heavy command runs and devvm IO full stall is above 40%, **When** an agent starts a heavy command, **Then** it runs at once.
6. **Given** a heavy command holds a slot, **When** it is killed with `kill -9`, **Then** its slot is free within 5 seconds.
7. **Given** a heavy command holds a slot, **When** it starts another heavy command (npm test running vitest, `./gradlew test` running `npm install`, a `setsid` child), **Then** the inner command runs at once in the parent's slot and the count does not rise.
8. **Given** a Gradle daemon was started by an earlier gated `./gradlew`, **When** a later `./gradlew` from another agent command uses it, **Then** the later `./gradlew` takes its own slot and the work inside the daemon does not wait.
9. **Given** one agent tool call runs `go test ./... | vitest run` or starts several heavy commands with `&`, **When** the first of them holds a slot, **Then** the others run in that slot and the count does not rise.

---

### User Story 2 - A waiting agent knows why (Priority: P1)

An agent whose command waits sees who holds the slots and what they run, and gets a clear failure if the wait is too long.

**Why this priority**: A silent wait looks like a hang. Agents then kill and retry, which loses their place and adds load.

**Independent Test**: Fill the slots, have an agent start a 4th command, and read its stderr.

**Acceptance Scenarios**:

1. **Given** all usable slots are full, **When** an agent starts a heavy command, **Then** the command's stderr gets one line that names each holder's user and command, then it waits.
2. **Given** an agent's command has waited 2 hours, **When** no slot has freed, **Then** it ends with a non-zero status and a stderr message that names the holders and says the gate stopped it.

---

### User Story 3 - Claude Code agents wait off the foreground (Priority: P1)

A Claude Code agent whose heavy Bash call would have to wait does not burn its tool timeout. The call moves to the background and the harness wakes the agent when it ends.

**Why this priority**: Claude cuts a foreground command at 2 minutes by default and 10 at most, so a queued build would be killed, retried, and lose its place.

**Independent Test**: Fill the slots, have a Claude session run `npm test`, and check that the call runs in the background and the session is woken when it finishes.

**Acceptance Scenarios**:

1. **Given** a usable slot is free, **When** a Claude agent runs a heavy Bash call, **Then** the call runs in the foreground unchanged.
2. **Given** no usable slot is free, **When** a Claude agent runs a heavy Bash call, **Then** the call runs in the background with a 2-hour timeout, and the agent is told it is queued.
3. **Given** the session runs inside T3 Code, **When** the call is moved to the background, **Then** the note also tells the agent to call `t3_background_wait`.

---

### User Story 4 - Every way an agent starts heavy work is covered; people are not (Priority: P2)

The gate holds an agent's heavy work no matter how it starts: Claude Code, Pi, Codex, T3 Code, the claude-agent services, a script or Makefile the agent runs, or a project-local runner such as `./gradlew` or `.venv/bin/pytest`. A person's own terminal is never held.

**Why this priority**: Much of the SEV load ran nested inside scripts and verify commands, where a check on the agent's command string alone sees nothing. People at a terminal are few and see their own load.

**Independent Test**: Run each agent entry path from `gate.covers-agent-trees` with the slots full and confirm each one waits; run `docker build .` in a tmux pane and confirm it runs.

**Acceptance Scenarios**:

1. **Given** the slots are full, **When** a Codex agent runs `bun install`, **Then** it waits.
2. **Given** the slots are full, **When** an agent runs a script that runs `/home/u/repo/.venv/bin/pytest` or `./gradlew build` by path, **Then** it waits.
3. **Given** the slots are full, **When** a person types `docker build .` in a tmux pane or a T3 terminal, **Then** it runs at once and takes no slot, also when an agent started that tmux server.
4. **Given** the slots are full, **When** BuildKit runs `RUN npm install` inside an agent's `docker build`, **Then** only the agent's `docker` client holds a slot and nothing inside the build waits.

---

### User Story 5 - The gate never takes the box down (Priority: P1)

If the gate's daemon crashes, hangs or dumps core, commands still run. A gate bug may let too much through; it may never block the box.

**Why this priority**: The gate sees every program start on the box. A fault that held ordinary programs would freeze every agent.

**Independent Test**: Kill the daemon with 5 commands waiting, then freeze it, then make it dump core, and confirm commands run each time.

**Acceptance Scenarios**:

1. **Given** 5 commands wait at the gate, **When** the daemon is killed with `kill -9`, **Then** all 5 run, and new heavy commands run without waiting.
2. **Given** the daemon is frozen with `SIGSTOP`, **When** 5 seconds pass, **Then** new heavy commands run without waiting; **When** the watchdog interval passes, **Then** systemd restarts it and the commands it held run.
3. **Given** the daemon dumps core, **When** any program starts anywhere on the box during the dump, **Then** that program starts normally.
4. **Given** a held command, **When** it gets SIGTERM or SIGKILL, **Then** it ends.

### Edge Cases

- A long-running holder that is not a build (a dev server matched by name): it keeps its slot until it exits; the wait notice names it, and the per-user cap keeps one user from holding all 3 while another waits.
- A build that starts a background daemon (Gradle daemon, BuildKit): the slot belongs to the admitted command and is freed when that command exits, not when the daemon exits.
- `docker build`: the disk work happens in dockerd under `system.slice`, not in the client; the client holds the slot for the whole build.
- The daemon restarts while commands hold slots or wait: the kernel keeps the marks; the waiters are resumed when the old daemon stops and the new one counts them as holders, so for a short time the count may exceed 3.
- A Gradle daemon keeps the CPUs of the slot whose `./gradlew` started it, so a later `./gradlew` in another slot runs its work on the first slot's CPUs.
- Known ways out of the gate, all outside an agent's tree by the time the work runs: `ssh localhost`, `systemd-run --user` without `--scope`, a tmux session an agent starts, and `docker run` of a test inside a container.
- A held job thawed on purpose (`0` written to its hold's `cgroup.freeze`): it runs, the daemon logs it and counts it as a holder.
- A person's terminal job is not held and not counted, so the box can briefly run more than 3 heavy jobs; the pressure rule then holds new agent jobs back.

## Requirements *(mandatory)*

### Functional Requirements

- **slots.box-limit**: The gate MUST allow at most 3 heavy agent commands to run at once on the devvm, across all users.
- **slots.user-limit**: While another user has a command waiting, the gate MUST NOT admit a new heavy command for a user who already runs 2; the next free slot goes to the waiting user. While no other user waits, one user MAY use all 3 slots.
- **slots.no-bypass**: The gate MUST offer no bypass, override variable or priority lane.
- **slots.cont-counted**: A held command resumed by something other than the gate (a thaw of its hold) MUST be logged with its user and command and counted as a holder until it exits.
- **slots.pressure-admit-floor**: When no heavy command runs, the gate MUST admit the next one whatever the IO stall. When at least one runs, it MUST admit another only while devvm IO full stall over the last 10 seconds is under 40%, checked at least every second. Running heavy commands are never paused or slowed by this rule.
- **slots.worker-caps**: The gate MUST cap per-job parallelism for tools that fan out: go at 4 packages at once, vitest and jest at 4 workers, gradle at 4 workers.
- **slots.free-on-exit**: A slot MUST be freed when its holder exits for any reason, including `kill -9`, within 5 seconds, even if a daemon it started lives on.
- **slots.nested-reuse**: A heavy command started anywhere below a slot holder, including through `setsid`, a double fork or a build daemon the holder started, MUST run without waiting and without raising the count.
- **slots.one-call-one-job**: Heavy commands in the same process group as a slot holder (one agent tool call: a pipeline, a list, `&` children) MUST run in the holder's slot, on its CPUs, without waiting and without raising the count.
- **slots.single-owner**: One root daemon MUST hold the slot state; no client decides admission on its own.
- **heavy.image-builds**: `docker build`, `docker buildx build` and `docker compose build` MUST count as heavy.
- **heavy.installs**: `bun install`, `npm install`, `npm ci`, `pnpm install`, `yarn install`, and `pip install` or `uv sync` into a virtual environment MUST count as heavy.
- **heavy.tests**: `vitest`, `jest`, `bun test`, `pytest`, `go test` and `playwright test` MUST count as heavy, including when started through `npm test`, `npx`, `bunx`, `pnpm exec`, `uv run` or `python -m pytest`.
- **heavy.compilers**: `go build`, `gradle`, `gradlew`, `cargo build` and `tsc -b` MUST count as heavy.
- **heavy.light-passes**: Other subcommands of the same tools (`docker ps`, `go version`, `npm view`, `bun run dev`) MUST NOT wait.
- **wait.notice**: A command that must wait MUST get one stderr line naming each holder's user and command before it waits. For a user the daemon's `--offload-users` lists (those who may use the Precision, ADR-0071), the line MUST also suggest running the work there; it never moves the work itself.
- **wait.agent-timeout**: A command that has waited 2 hours MUST end with a non-zero status and a stderr message that names the holders.
- **gate.covers-agent-trees**: The gate MUST hold heavy commands started anywhere in the process tree of Claude Code, Pi, Codex, T3 Code and the claude-agent services, including scripts, Makefiles and project-local runners started by path (`./gradlew`, `.venv/bin/pytest`, `node_modules/.bin/vitest`, `jest`, `playwright`, `tsc`).
- **gate.terminals-ungated**: A command a person starts in a terminal (a tmux pane, a T3 terminal, an ssh session), and every cron job and system service, MUST NOT be held or counted. A tmux server MUST NOT carry an agent's mark, even when an agent started it.
- **gate.containers-skipped**: Processes inside Docker containers and BuildKit build steps MUST NOT be held or counted.
- **gate.codex-no-hook**: Codex MUST be covered without a Codex hook, so no Codex approval prompt is skipped.
- **claude.background-when-full**: When no slot usable by the user is free, a heavy Claude Code Bash call MUST be moved to the background with a 2-hour timeout, and the agent MUST be told it is queued.
- **claude.foreground-when-free**: When a usable slot is free, a heavy Claude Code Bash call MUST run unchanged.
- **claude.t3-wait-note**: Inside T3 Code, the queued note MUST tell the agent to call `t3_background_wait`.
- **safety.fail-open**: If the daemon dies, every command it holds MUST be resumed, and new commands MUST run without waiting.
- **safety.dead-man**: If the daemon stops answering, new commands MUST stop being held within 5 seconds, and systemd MUST restart it within 30 seconds and resume what it held.
- **safety.never-blocks-exec**: The gate MUST never hold a program that is not a heavy candidate in an agent's tree, and MUST never hold any program while the daemon dumps core.
- **safety.job-control**: A held command MUST NOT be seen as stopped by its parent shell, including a shell with job control on: the next step of a command line runs only after the held one ends (infra#359).
- **safety.signals-work**: A held command MUST end on SIGTERM and SIGKILL within 2 seconds, and on SIGINT unless its parent set SIGINT to be ignored (as a non-interactive shell does for `&` children).
- **safety.no-disk-stall**: The daemon MUST not stall on disk reads while commands wait on it.
- **ops.declared**: Every file and unit of the gate MUST be installed by `playbooks/devvm.yml`.
- **ops.observable**: The gate MUST log each admit, wait, release, timeout, resume by others and fail-open event with user, command and wait time, where the box's existing log shipping picks it up.

### Key Entities

- **Slot**: permission for one heavy command to run; 3 exist box-wide; held by one process and everything below it.
- **Holder**: the admitted process, its user, its command line and its start time.
- **Waiter**: a held heavy command that has not got a slot; has a start time for the 2-hour limit.
- **Job mark**: a kernel-side tag on every process below a holder; a process with a mark never waits. Programs cannot set or copy it.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.sev-replay-light-p95**: Replaying the SEV shape (10 agents starting mixed builds and tests at once) in a quiet host window, where the light reader's p95 without the replay is under 150 ms, keeps its p95 read latency at or under 250 ms, with at most 3 heavy jobs running at any moment. The baseline is recorded next to the result.
- **outcome.no-lost-slots**: Over 7 days of normal use, no slot stays held by a process that no longer exists.
- **outcome.never-blocks-box**: In the fail-open, dead-man and core-dump tests, every held command runs within 30 seconds of the daemon dying or freezing, and no program outside the gate's candidates is held.
- **outcome.light-commands-unaffected**: A light command (`git status`, `docker ps`, `go version`) run by an agent starts no more than 5 ms slower with the gate on than off, measured over 1,000 runs.

## Assumptions

- All users on the devvm are friends or family and consent; the gate does not defend against a user who sets out to hold slots on purpose, and a thaw by hand is logged rather than prevented.
- The SEV's load shape is representative: heavy commands are the disk load that matters; agents' own startup reads are left to the existing devvm IO guard.
- iocost, the devvm IO guard and IO fair-share stay as they are; the gate adds admission in front of them and does not replace their emergency actions.
- 3 slots, the 40% admission threshold and the worker caps of 4 are starting values; each lives in one config value so it can be tuned from measurements. The pressure rule exists because two reviewers showed a fixed count alone cannot hold the stall down when other VMs load the shared host disk; the floor of one job exists because those VMs alone kept the stall at 61% on 2026-12-27 with no agent load, which would have held every agent build.
- In Agent SDK sessions, such as T3's, Claude Code may end a background command 2 hours after it went to the background, wait included, and a command a foreground subagent started ends when that subagent returns (code.claude.com tools reference, 2026-12-27). The queued note tells the agent to wait for the command before it ends its turn.
- People at terminals are few and see their own load, so leaving them ungated is the owner's choice over a gate that would stop a person's job at the prompt.
- Claude Code's documented PreToolUse `updatedInput` can set `run_in_background` and `timeout` on a Bash call (checked against code.claude.com on 2026-12-27).
- The devvm kernel (6.8, BTF on, lockdown none) runs tracing BPF programs without a reboot (checked 2026-12-27, research doc table).
