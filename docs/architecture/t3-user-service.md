# T3 as the per-user service

Each devvm user's T3 Code server runs as upstream's per-user service: `t3code.service` in the user's own systemd (`user@<uid>.service`), started by T3's `__service-launcher`. The launcher owns updates: it records an update, copies the database, trial-starts the new release, and restores the copy and the old release when the trial fails. Upstream gives that path only to its own service, so the devvm runs T3 the way upstream ships it and adds its settings through drop-ins.

Before this, T3 ran as the system unit `t3-serve@<user>` from the shared `/usr/bin/t3`, and our updater (`t3-autoupdate`, `t3-migrate-idle`) restarted it. Its forced restart after 24 h stopped running agents (105 "T3 server restarted" notices for wizard in 30 days). The decision record is memory #23119; the move is `docs/runbooks/t3-user-service.md`.

## Shape

```
systemd (system)
 ├─ user-<uid>.slice                      MemoryMax 24G (wizard 28G)
 │   └─ user@<uid>.service                user's manager; drop-in zz-devvm-t3.conf
 │       └─ app.slice
 │           └─ t3code.service            upstream unit + 40-devvm.conf + 50-devvm-port.conf
 │               ├─ server                T3 server (DelegateSubgroup=server)
 │               └─ agents                agents, moved here by devvm-io-guard
 ├─ t3-dispatch.service                   unchanged: host -> port, auto-pair through t3-mint
 └─ t3-update.timer (15 min)              t3-update: `t3 update --yes` per user, one at a time
```

## Pieces

| Piece | What it does | Source |
|---|---|---|
| `~/.config/systemd/user/t3code.service` | upstream's unit, written by `t3 service install`; never edited here | T3 |
| `/etc/systemd/user/t3code.service.d/40-devvm.conf` | settings every user shares: `T3CODE_HOST=0.0.0.0`, PATH with `~/.local/bin`, the claude OAuth env file, otel, trace level, `MemoryMax=20G`, `MemorySwapMax=0`, `OOMPolicy=continue`, `OOMScoreAdjust=0`, the server/agents split, `AssertPathIsMountPoint=%h/.t3/userdata` | `playbooks/files/devvm/t3code-devvm.conf.j2` |
| `~/.config/systemd/user/t3code.service.d/50-devvm-port.conf` | `T3CODE_PORT` and `T3_PORT` from roster.yaml `t3_port` | `t3u_write_dropin` in `scripts/t3-user-service.sh` |
| `/etc/systemd/user/app.slice.d/50-devvm-t3.conf` | passes T3's memory floor down | playbook |
| `/etc/systemd/system/user@<uid>.service.d/zz-devvm-t3.conf` (zz-: drop-ins apply in name order across directories, and Ubuntu's `timeout.conf` sets 5 s) | `RequiresMountsFor` the T3 data binds, `TimeoutStopSec=120`, `OOMScoreAdjust=0`, `Delegate=cpu io memory pids`, the user's floor (`devvm_t3_memory_low`) | `playbooks/files/devvm/user-t3-manager.conf.j2` |
| `~/.local/bin/t3` | the user's own CLI, written by `t3 install` and repointed by `t3 update`; agents, `t3-mint`, `t3-update` use it | T3 |
| `~/.t3/runtime` | staged releases and the launcher's pre-update database copy, a bind of `/srv/t3-data/<user>/runtime` on the T3 data volume, beside the database | playbook (`t3-data` tag) |
| `t3-update` | every 15 min, per user in turn: current, pending (launcher mid-update), deferred (a running turn, or a pending approval or question on a live run), or `t3 update --yes --channel stable`; a deferral is forced after 24 h. One decision line per user with `behind=<n>` | `scripts/t3-update.sh` |
| `t3-watchdog` | probes each user's port; restarts a wedged `t3code.service` through the user's manager; skips while the launcher has an update pending | `scripts/t3-watchdog.sh` |
| `t3-cutover-user-service` | moves users from `t3-serve@` and back (`--rollback`) | `scripts/t3-cutover-user-service.sh` |
| guard on `t3-serve@` | `ConditionPathExists=!~/.config/systemd/user/t3code.service`, so nothing starts both for one user | `playbooks/files/devvm/t3-serve-user-service-guard.conf` |

Which way a user runs: an installed `t3code.service` means the user service, an enabled `t3-serve@<user>` means the system unit, and anyone else gets `devvm_t3_service` (`/etc/t3-serve/service-mode`). `t3-provision-users` follows that rule (`t3_mode`), so the daily reconcile never starts the other one.

## Why it is built this way

- **Drop-ins, not service.env.** The launcher reads `~/.t3/service.env` last and lets it override the unit's environment, and `t3 service install` writes `T3CODE_LAN=false` there. Our settings stay in systemd drop-ins; an explicit `T3CODE_HOST` wins over `T3CODE_LAN`, and the 0.0.0.0 host keeps the plain `t3_session` cookie name t3-dispatch expects.
- **Memory.** T3 now shares the user slice with that user's tmux work. Its own cap (20G) sits below the slice cap, so a runaway agent still dies inside T3's cgroup and the server stays up (`OOMPolicy=continue`). Wizard's slice is 28G (`devvm_user_memory_max_by_user`). Protection reaches the server only when every ancestor grants it, so `user@<uid>` and `app.slice` carry the floor too.
- **IO.** The user slice is counted and capped once by `devvm-io-fairshare` and `devvm-io-guard`; the guard still moves agents into `t3code.service/agents`.
- **Mounts.** A user manager cannot order on system mounts, so `AssertPathIsMountPoint` refuses a start on an empty `~/.t3/userdata` and the unit shows as failed, and the manager itself waits for the binds (`RequiresMountsFor`). Unmounting `~/.t3/userdata` by hand stops that user's manager and every session in it.
- **OOM score.** systemd applies a manager's `OOMScoreAdjust` only when the manager starts, and a manager at Ubuntu's 100 cannot start T3 below 100. The cutover and the provisioner write the configured 0 into the running manager's `/proc/<pid>/oom_score_adj` first (`t3u_manager_oom`), as `t3 service protect` does, so T3 runs at 0 as `t3-serve@` did.
- **Restarts.** A restart loses a pending approval and makes an agent repeat its tool call, so `t3-update` waits while a user is busy and forces only after 24 h. T3 continues interrupted threads after an update ("Continue threads after restarts", on by default).

## Logs and alerts

The unit appends the launcher's and the server's output to `~/.t3/userdata/logs/boot-service.log`, not the journal. Promtail ships it as `{job="devvm-t3", user="<user>"}`; `t3-update` logs to the journal (`identifier="t3-update"`).

| Alert | Fires when |
|---|---|
| `T3LauncherRolledBack` | a launcher logged `[service-launcher] Update failed` |
| `T3ServerBehind` | `t3-update` saw a user more than one stable release behind for 24 h |
| `T3WatchdogRestarted`, `T3WatchdogExhausted` | as before, for either kind of unit |
