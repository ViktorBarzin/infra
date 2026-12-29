# Data model: devvm build gate

## Kernel side (BPF maps)

| Map | Type | Key → value | Pinned | Purpose |
|---|---|---|---|---|
| `marks` | task storage | task → `{agent u8, job u32}` | yes | agent trees, nesting (`gate.covers-agent-trees`, `slots.nested-reuse`) |
| `held` | hash, 64 | pid → `{start_time u64, job u32}` | yes | what `release-all` resumes (`safety.fail-open`) |
| `holders` | hash, 8 | pid → `{start_time u64, uid u32, pgid u32, slot u8}` | yes | slot table survives a daemon restart |
| `candidates` | hash | comm → 1 | yes | which comms stop for classification (classification.md) |
| `roots` | hash | comm → argv needle | yes | agent roots; `tmux` → clear |
| `alive` | array, 1 | 0 → ktime ns | yes | dead-man (`safety.dead-man`) |
| `events` | ring buffer, 4 MiB | candidate records | yes | to the daemon |
| `drops` | per-CPU array | 0 → count | yes | task storage, reserve or insert failures, exported as a metric |

## Daemon side

### Holder
| Field | Meaning |
|---|---|
| pid, pidfd, start_time | admitted process; slot ends when the pidfd is readable |
| uid, user | from `/proc/<pid>/status` |
| argv | full cmdline, cut to 120 characters in notices |
| slot | 0-2, picks the CPU set |
| how | `admitted` or `resumed-by-other` |
| since | for logs and status |

### Waiter
| Field | Meaning |
|---|---|
| pid, pidfd, start_time, uid, user, argv | as for Holder |
| since | 2 h later it times out (`wait.agent-timeout`) |

## State transitions

```text
exec candidate ─► held (reported by the kernel, still running)
held ─► classify light ─► no record
held ─► same pgid as a holder or holder ancestor ─► nested: job mark, holder's CPUs
held ─► heavy, no holders ─► Holder
held ─► heavy, slot usable, PSI < 40 ─► Holder (job mark, affinity; thaw if it waited)
held ─► heavy, otherwise ─► Waiter (frozen in build-gate-hold-<pid>, notice)
Waiter ─► Holder              each event and 1 s tick: no holders, or first in FIFO under the user cap and PSI < 40
Waiter ─► Holder (resumed-by-other)   no longer in a frozen hold
Waiter ─► timed-out           2 h: message, SIGTERM
Waiter ─► gone                pidfd readable
Holder ─► released            pidfd readable
daemon death ─► release-all   every build-gate-hold-* cgroup is thawed
daemon start ─► running held entries become Holders (resumed-by-other)
```

Rules: at most 3 Holders with how=`admitted` (`slots.box-limit`); `resumed-by-other` Holders count toward the 3 for admission of others (`slots.cont-counted`); while a Waiter of another user exists, a user with 2 Holders is skipped (`slots.user-limit`).
