# Research: a box-wide gate for heavy builds and tests on the devvm

Status: research note, 2026-12-27. Not a plan and not approved. Input to the build-gate design that followed the 2026-12-27 SEV (about 10 parallel agents, IO `full` stall 80%, read latency 150-226 ms, load 116).

Settled design this note works within: 3 slots on the box, at most 2 per Unix user, one stderr notice naming the holders, a 30-minute wait limit then failure, no bypass, and a nested gated call reuses its parent's slot.

The open problem: PATH shims do not see project-local runners (`./gradlew`, `.venv/bin/pytest`, `node_modules/.bin/vitest`) or binaries that scripts and other tools start by absolute path.

## Facts checked on the devvm (2026-12-27)

| Fact | Value | How checked |
|---|---|---|
| Kernel | 6.8.0-155-generic | `uname` |
| Active LSMs | `lockdown,capability,landlock,yama,apparmor`. **`bpf` is not in the list** | `/sys/kernel/security/lsm` |
| Kernel config | `CONFIG_BPF_LSM=y`, `CONFIG_FANOTIFY_ACCESS_PERMISSIONS=y`, `CONFIG_SECCOMP_FILTER=y`, `CONFIG_BINFMT_MISC=m`, `CONFIG_DEBUG_INFO_BTF=y` | `/boot/config-6.8.0-155-generic` |
| systemd | 255.4-1ubuntu8.18 | `systemctl --version` |
| Root filesystem | ext4 on `ubuntu--vg-ubuntu--lv`; `/tmp` is tmpfs | `findmnt` |
| Fork rate at sample time | 37/s over 10 s (all forks, an upper bound for execs) | `/proc/stat processes` |
| IO pressure at sample time | `full avg10=60.21 avg60=43.35` | `/proc/pressure/io` |
| Installed tools | `flock` (util-linux), `bpftrace`. Not installed: GNU `sem`, `tsp`, `nq`. `/usr/bin/ts` is moreutils' timestamper, not task-spooler | `which` |
| Claude Code, Codex | 2.1.358, codex-cli 0.180.0 | `--version` |

Existing pieces this builds on: `claude-command-scope` already wraps every Claude Bash tool call in its own `systemd-run --user --scope` (`playbooks/files/devvm/claude-command-scope`). Pi runs commands through `agent-shell`. Codex has managed PreToolUse hooks only (`scripts/workstation/agent-hooks/hooks.json`). `devvm-io-guard` clamps and stops read-only scanners but never stops builds (`docs/architecture/devvm-io-guard.md`).

## 1. Exec-level interception

| Mechanism | Sees every exec regardless of PATH? | Can make the exec wait? | Available here | Main failure mode | Verdict |
|---|---|---|---|---|---|
| fanotify `FAN_OPEN_EXEC_PERM` | Yes, every open-for-exec on a marked filesystem, including shebang scripts and their interpreters | **Yes**: the exec blocks until the listener answers. No timeout | Yes, now, no reboot | A hung listener blocks every exec on the marked filesystem | **Best fit, with care** |
| BPF LSM `bprm_check_security` | Yes | No. It can deny with an errno, not wait for userspace | Compiled in, **not active**: needs `lsm=...,bpf` on the kernel command line and a reboot | Deny-only; a wrong program breaks exec box-wide | Reject for waiting |
| seccomp user notification | Only for descendants of a process that installed the filter | Yes | Yes | Supervisor gone: every filtered syscall fails with `ENOSYS`. Needs `no_new_privs`, which stops `sudo` | Reject |
| `LD_PRELOAD` / `/etc/ld.so.preload` | Only dynamically linked callers that exec through libc | Yes | Yes | Go binaries (the `go` tool itself, test binaries) and static binaries skip it; a bug crashes every process | Reject |
| `binfmt_misc` | Only formats it registers | Yes, the handler is a program | Module present | Catching all ELF needs the handler to exec ELF itself, which matches again | Reject |

### fanotify `FAN_OPEN_EXEC_PERM` (primary sources: fanotify(7), Linux v6.8 source)

- What it is: "An application wants to open a file for execution"; the listener "must write a response" of `FAN_ALLOW` or `FAN_DENY`, and a denied call gets `EPERM`. ([fanotify(7)](https://man7.org/linux/man-pages/man7/fanotify.7.html)) Custom errnos through `FAN_DENY_ERRNO` arrive only in 6.13, for `FAN_CLASS_PRE_CONTENT`, so on 6.8 a timed-out exec fails as `Permission denied`.
- It waits: the requesting task sleeps in `wait_event_killable()` (`fs/notify/fanotify/fanotify.c:231`, v6.8). The man page gives no timeout and the source has none. A fatal signal ends the wait, so Ctrl-C on a default-handled process and `kill` both work.
- Crash behaviour: "Upon close(2), outstanding permission events will be set to allowed" (fanotify(7)); v6.8 `fanotify_release()` replies `FAN_ALLOW` to every pending event. **A crashed or killed listener fails open.** A listener that is alive but stuck fails closed for every exec on the marked filesystem, including the admin's `sudo` and `systemctl`.
- Escape hatch for a stuck listener: `kill -9 <pid>` from a shell that is already open. `kill` is a shell builtin and needs no exec.
- Hung-task detector: v6.8 `kernel/hung_task.c:206-211` skips `TASK_KILLABLE` tasks, so 30-minute waits do not trigger hung-task warnings. Not verified here: whether killable waits add to the load average. I expect they do, as `D`-state tasks, which would make `uptime` read high while agents wait.
- Exec order on 6.8: `alloc_bprm()` opens the executable (`fs/exec.c:1541`) before `bprm_execve()` takes `cred_guard_mutex` (`fs/exec.c:1857`). For a shebang script, `binfmt_script` opens the interpreter with `open_exec()` after copying argv (`fs/binfmt_script.c:109-132`), so a script produces two events: the script, then the interpreter.
- What the listener knows at event time: the pid, and an fd for the file. The new argv is not yet in `/proc/<pid>/cmdline`. The file path alone identifies `gradlew`, `.venv/bin/pytest`, `node_modules/vitest/vitest.mjs` (the target of `node_modules/.bin/vitest`), jest, playwright and `tsc`. It does not separate `bun test` from `bun run dev`, `go test` from `go version`, or `python -m pytest` from other Python.
- Reading argv anyway (untested idea): while the task is blocked inside `execve`, `/proc/<pid>/syscall` holds the syscall's argument registers and `/proc/<pid>/mem` the old address space they point to. On 6.8, `lock_trace()` takes `exec_update_lock` (`fs/proc/base.c:410`), which exec takes later in `begin_new_exec()`, so I found no lock the listener and the blocked task would both need. This must be prototyped and re-checked on every kernel upgrade; a deadlock here blocks every exec.
- Privileges: permission events need `CAP_SYS_ADMIN` (fanotify_init(2)); the listener is a root daemon.
- Scope: `FAN_MARK_FILESYSTEM` on `/` (ext4) and `/tmp` (tmpfs). Container execs on overlayfs are not marked, which is what we want.
- Maintenance cost: one root daemon in C, Go or Rust (Python's GC and import IO are a risk on the fast path). It must answer non-matching events at once, never touch disk on the fast path (`mlockall`, no logging to disk in the loop), and run under systemd with `WatchdogSec=` and `Restart=` so a stuck loop is killed and the kernel allows everything pending.

### BPF LSM

- Kernel 6.8 lists `bpf_lsm_bprm_check_security` among the sleepable LSM hooks (`kernel/bpf/bpf_lsm.c:266`). Sleepable means the program may fault in user memory; I found no helper that lets a BPF program wait for a userspace decision, so it can only allow or deny. ([kernel docs, LSM BPF programs](https://docs.kernel.org/bpf/prog_lsm.html): programs return a negative errno to deny.)
- Here it is compiled in but inactive. Enabling it changes the kernel command line, which goes through the playbook and needs a reboot of a VM that shares a disk with etcd.
- A deny-then-retry design (`EAGAIN` on exec) breaks every tool that does not retry exec, which is all of them.

### seccomp user notification

- The target "is temporarily blocked inside the kernel" until the supervisor answers, so it can wait. If there is no supervisor, or "the descriptor was closed", "the filter returns ENOSYS". ([seccomp_unotify(2)](https://man7.org/linux/man-pages/man2/seccomp_unotify.2.html), [seccomp(2)](https://man7.org/linux/man-pages/man2/seccomp.2.html)) A supervisor crash makes every exec in every covered tree fail until those trees exit: fail closed.
- Installing it needs `CAP_SYS_ADMIN` or `no_new_privs`; filters are inherited across fork and execve and cannot be removed (seccomp(2)). With `no_new_privs`, `sudo` refuses to run in that tree.
- It only covers trees started below the wrapper, the same coverage as the harness wrappers we already have, so it buys argv visibility for nested execs at a high cost.

### LD_PRELOAD and binfmt_misc

- LD_PRELOAD (inference from how Go links, not a cited test): the `go` tool and Go test binaries make raw syscalls and are usually static, so a preload library never sees `go build` start `compile` or `go test` start `x.test`. That is one of the heavy families in scope.
- binfmt_misc: a rule matching the ELF magic would also match the handler, which is itself ELF. I did not test it; it is a hack on the exec path with no gain over fanotify.

## 2. Harness level

### Claude Code (docs at code.claude.com, read 2026-12-27)

- Hook timeout: command hooks default to **600 s**; no maximum is documented. ([hooks](https://code.claude.com/docs/en/hooks), "Timeouts")
- A hook that times out on PreToolUse "doesn't block the tool call" unless the hook sets `onFailure: "block"` (v2.1.295+). The docs say: "don't count on a stalled hook to act as a gate."
- **A waiting hook cannot hold a slot for the command**: the hook process exits before the command starts, so a hook that waits for a slot and then exits leaves a gap in which another caller can take it. A hook can only reject or rewrite.
- Rewrite: `updatedInput` "Replaces the entire input object", so it can rewrite `tool_input.command`. With no `permissionDecision`, auto mode "can deny the changed call"; pairing it with `"allow"` auto-approves the call, which skips the user's own permission rules for that call.
- Subagents: PreToolUse fires in subagents with `agent_id` and `agent_type`.
- Monitor: a hook with a `Bash` matcher runs for Monitor commands but "its `allow` and `updatedInput` have no effect on them". Whether `CLAUDE_CODE_SHELL_PREFIX` wraps Monitor commands is not documented in the parts I read; it must be tested.
- Background: `run_in_background` is a field of the Bash input, so the prefix and hooks see background commands like any other.
- **Bash tool timeout limits the wait.** Foreground commands default to 120 000 ms (`BASH_DEFAULT_TIMEOUT_MS`) and the model may ask for up to 600 000 ms (`BASH_MAX_TIMEOUT_MS`). ([env vars](https://code.claude.com/docs/en/env-vars)) A gate that waits 30 minutes inside a foreground command is killed or moved to the background at 2 minutes by default. Either `BASH_MAX_TIMEOUT_MS` goes to at least 2 400 000 in managed settings, or the notice tells the agent to re-run the command with `run_in_background`.
- Conclusion: for Claude, the existing `CLAUDE_CODE_SHELL_PREFIX` wrapper is a better entry point than a hook. It already sees every Bash tool call, background and subagent calls included, has no hook timeout, and holds the slot for the life of the command.

### Codex ([learn.chatgpt.com/docs/hooks](https://learn.chatgpt.com/docs/hooks), redirected from developers.openai.com/codex/hooks)

- Default hook timeout 600 s; no maximum given for PreToolUse.
- Rewrite: "Return `updatedInput` only with `permissionDecision: "allow"`"; for Bash it must be a string `command`. **So a Codex rewrite also approves the call**, skipping Codex's own approval prompt for every gated command.
- Coverage: shell commands and unified exec (`exec_command`, matched as `Bash`) run PreToolUse; `write_stdin` does not re-run it. "Subagent hooks use the parent session id."
- Failure: "A `PreToolUse` error, timeout, or malformed response can let the tool run", and the docs call hooks "a useful guardrail, not a complete enforcement boundary."
- Codex has no shell-prefix setting that I found, so a hook rewrite is its only harness-level entry point. The exec-level gate catches its commands either way.

### Pi and terminals

- Pi: `agent-shell` sees each command string, like Claude's prefix.
- People in tmux: no harness. PATH shims, or exec-level interception.

## 3. Counting semaphores across users

| Tool | Cross-user | N slots | Release when holder dies | Fit |
|---|---|---|---|---|
| `flock` on N root-made slot files | Yes: `flock(2)` works on a read-only fd, so root makes `slot-0..2` mode 0444 | Yes, by trying each file | **Yes**: "a lock is automatically dropped when the file is closed" ([flock(1)](https://man7.org/linux/man-pages/man1/flock.1.html)), and the kernel closes fds on death | No FIFO order: waiters poll with `-n` and sleep, so a waiter can starve. Children inherit the fd unless `-o` is used: a forked Gradle daemon would keep the slot forever. Holders are visible in `/proc/locks` |
| GNU `sem` (parallel) | No: state is in `~/.parallel/semaphores/` | `-j N` | Not documented | `--st` with a positive value "take it anyway" is a bypass ([sem](https://www.gnu.org/software/parallel/sem.html)). Not installed |
| task-spooler, nq | Per-user server or per-directory queue | Spooler | Job runs detached from the caller | Runs the job outside the caller's terminal, scope and environment. Not a semaphore |
| systemd | n/a | **No primitive** | n/a | Open request [systemd#28075](https://github.com/systemd/systemd/issues/28075) asks to limit concurrent instances of a template; `Conflicts=` stops the other unit rather than queueing |
| make jobserver | Possible with the fifo style (`--jobserver-auth=fifo:PATH`, GNU make 4.4+) | Tokens in a pipe | **No**: a client must "write back the tokens it read, even under error conditions" ([GNU make manual](https://www.gnu.org/software/make/manual/html_node/POSIX-Jobserver.html)); a SIGKILLed holder loses its token for good | Limits jobs inside a build, not admission of builds. Honoured by cargo/rustc ([Cargo docs](https://doc.rust-lang.org/cargo/reference/build-scripts.html)) and by ninja 1.13+ in fifo style only ([ninja v1.13.0](https://github.com/ninja-build/ninja/releases/tag/v1.13.0)). Not by Go ([golang/go#36868](https://github.com/golang/go/issues/36868) is still open). Gradle: I found no support |
| Small root daemon on a Unix socket | Yes, `SO_PEERCRED` gives the caller's uid and pid | Any policy, per-user caps included | **Yes**, if a slot is tied to the client's open connection or a pidfd of the holder | FIFO, holder names for the notice, one place for the fanotify path too. Needs a reconnect rule after a daemon restart |

## 4. Gating by behaviour (cgroup IO) instead of by name

What the kernel gives: `io.stat` per cgroup (`rbytes`, `wbytes`, `rios`, `wios`), per-cgroup `io.pressure`, and `cgroup.freeze`, which stops every process in the cgroup and its descendants; "Processes in the frozen cgroup can be killed by a fatal signal". Writeback IO is charged to the cgroup that owns the inode on ext4 ([cgroup v2 docs](https://docs.kernel.org/admin-guide/cgroup-v2.html)).

| For | Against |
|---|---|
| Catches anything that does IO, by any name or path | **Docker builds do their IO in `dockerd`/BuildKit's cgroups**, not in the caller's scope, so the costliest family in the SEV would not show up |
| No list of command names to keep current | It reacts after the damage: a `bun install` burst has saturated the disk before the 10 s sample sees it |
| | Freezing a running build breaks wall-clock timeouts: vitest and jest test timeouts, Gradle daemon health checks, registry and HTTP connections. Thawed tests fail for reasons unrelated to the code |
| | A frozen scope cannot print its own notice; the waiting agent sees a silent hang |
| | Only works where each command has its own scope (Claude today). A tmux pane is one scope for the whole shell, so freezing it freezes the person's terminal |
| | Page-cache hits cost nothing, so IO per scope swings with cache state, not with how heavy the command is |

Conclusion: behaviour is the right signal for **emergency action**, which `devvm-io-guard` already does with `io.max` clamps and scan kills. It is the wrong signal for **admission**. Name and path matching decides before the command starts, prints a notice, and never pauses work that is half done.

## 5. Recommendation

Ranked:

1. **One root gate daemon, three ways in.** Recommended.
2. Harness wrappers and PATH shims only, with no exec-level path. Simpler, but leaves the gap this note is about: `npm test`, `make test`, scripts, and anything started by absolute path.
3. Behaviour-based freezing. Reject as the gate; keep the existing `devvm-io-guard` for emergencies.
4. seccomp, LD_PRELOAD, binfmt_misc, BPF LSM. Reject for the reasons in section 1.

### The recommended design

- **`devvm-gated`**, a root systemd service, owns the semaphore: 3 slots, 2 per uid, FIFO queue. A slot belongs to a holder pid and lasts until that pid exits (pidfd), or until its client connection closes. It knows each holder's user, command and start time, so the notice can name them.
- **Way in A, command string.** `claude-command-scope`, `agent-shell` and a Codex PreToolUse rewrite run each agent command through `devvm-gate`, which classifies the command string and, if heavy, takes a slot over the socket before it execs. This covers `./gradlew test` and `.venv/bin/pytest` typed by an agent, background commands and subagents.
- **Way in B, PATH shims** for people in terminals: `go`, `docker`, `bun`, `npm`, `pnpm`, `yarn`, `pip`, `uv`, `cargo`, `pytest` and the rest of the list, each calling `devvm-gate`.
- **Way in C, exec-level**: the same daemon listens for `FAN_OPEN_EXEC_PERM` on `/` and `/tmp`. Fast path, answered at once: uid 0, `system.slice`, a pid whose ancestor already holds a slot (the nested rule), and any file not on the path list. Path list: `*/gradlew`, `*/.venv/bin/{pytest,py.test}`, the real files behind `node_modules/.bin/{vitest,jest,playwright,tsc}`, and Go test binaries. For a match it withholds the answer until a slot frees, writes the notice to the task's stderr through `/proc/<pid>/fd/2`, and answers `FAN_DENY` after 30 minutes. This catches what shims miss: `npm test` running vitest, `make test`, CI scripts, absolute paths.
- **Later, only if measurement shows the gap matters**: read argv at event time (section 1) to gate `go`, `bun test`, `python -m pytest` and `docker build` started by absolute path.

### Failure modes and what limits them

| Failure | Effect | Limit |
|---|---|---|
| Daemon crashes or is killed | Kernel allows every pending exec (verified in 6.8 source). Clients holding slots see EOF | Clients reconnect and re-register as holders; the daemon accepts them over the cap until they finish |
| Daemon loop stuck | Every exec on `/` and `/tmp` waits, admin shells included | systemd `WatchdogSec=` kills it, which fails open; `kill -9` from an open shell needs no exec; `mlockall` so a page fault on a slow disk cannot stall the loop |
| Holder never exits (a forgotten dev server matched by name) | Its slot is gone until it exits | The notice names the holder; per-user cap 2 keeps one user from taking all 3 |
| Forked daemon inherits the slot (Gradle daemon, BuildKit) | Slot held forever | Tie the slot to the holder pid, not to an inherited fd; never pass the lock fd to children |
| Docker build | IO happens in `dockerd`, outside the caller | The slot is held by the `docker` client, which waits for the build; that is correct |
| Claude Bash tool timeout | A 30-minute wait is cut at 2 or 10 minutes | Raise `BASH_MAX_TIMEOUT_MS`, and the notice tells the agent to use `run_in_background` |
| Codex rewrite auto-approves | Gated commands skip Codex's approval prompt | Accept and document, or rely on way in C for Codex instead of a rewrite |
| A waiting exec fails after 30 min | `Permission denied` from the exec, not a clear error | The stderr notice written before the deny explains it |

### What must be tested before it goes live

1. Fail-open: `kill -9` the daemon with 5 execs waiting; all 5 run.
2. Watchdog: freeze the daemon (`SIGSTOP`) and confirm systemd kills it within `WatchdogSec` and execs resume.
3. Nesting: `go test ./...` and `npm test` inside a held slot never wait on their own children.
4. Per-user cap: 3 gated commands from one user, 1 from another; the third from the first user waits, the other user's runs.
5. Path list: `npm test` → vitest, `make test` → pytest, `/abs/path/.venv/bin/pytest`, `npx vitest`, `bunx vitest`, `pnpm exec vitest` (pnpm and bun may load the runner without an exec; each must be checked).
6. Monitor commands and Pi background commands go through way in A or C.
7. Codex: a gated command under Codex's Linux sandbox can reach the daemon's socket.
8. Load: replay the SEV shape (10 agents, mixed builds) and confirm `full avg10` stays under 0.5 with at most 3 heavy commands running.
9. Overhead: exec latency with the listener on, against the 37 forks/s measured here and a burst of 1 000 execs.

Confidence: high for the kernel and documentation facts cited above, which I checked against the man pages, the v6.8 source and the vendor docs on 2026-12-27. Medium for the design: no part of it has been prototyped, and the argv-reading idea and the bun and pnpm runner paths are unverified.
