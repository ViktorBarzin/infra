# Devvm unusable: about 10 agents ran builds and tests at once on the shared disk

- Date: 2026-12-27
- Status: mitigated 17:32 UTC by pausing agents; fixed by iocost (`0875c2aad`) and the build gate (spec 010)
- Severity: SEV1
- Affected: every person and agent on the devvm, from about 16:00 to 17:32 UTC, and again for short spells at 17:52 and 18:30

## Summary

The devvm's disk is a thin LV on the Proxmox host's 7200 rpm RAID1 (`sdc`), shared with the Kubernetes nodes and etcd. From 15:47 one T3 thread, a "zero-open sweep", fanned out about 10 subagents, and each built and tested locally: buildkit Go builds, a gradle container, `bun install`, vitest, pytest and `go build` with 14 workers. The devvm's IO full stall reached 71-80%, read latency 150-226 ms against about 10 ms normally, and load 116 with 114 claude processes. Every agent and every person stalled. Each stalled agent stayed alive longer while new ones started, so the load only grew.

Nothing limited how much heavy work ran at once. The IO guard and fair-share act on scans and on users, not on the count of builds.

## Timeline (UTC)

| time | event |
|---|---|
| 15:47 | the sweep thread starts fanning out subagents that build and test locally |
| ~16:00 | devvm writes rise from 2-5/s to 98/s; host `sdc` at 75% busy |
| 17:19 | SEV declared; diagnosis: IO full stall 71-80%, load 116 |
| ~17:25 | 13 T3 threads interrupted; buildkit, gradle and redis containers stopped; Woodpecker queue paused, then resumed at 17:33 |
| 17:32 | recovered: stall 10%, load 3.1, `git status` 0.04 s |
| 17:35-18:10 | threads resumed one at a time while the stall stayed under 50% |
| 17:52 | spike: a resumed backup thread ran a Nextcloud backup verify rsync (810 reads/s on `sdc`); stopped and deferred |
| 18:22-18:28 | iocost A/B: a light reader's p95 597 ms off, 219 ms on, but the box stall stayed at 72-77% |
| ~18:30 | stall back to 78% from the resumed threads together; the 5 heaviest paused |
| 19:43 | iocost committed and later applied through the playbook (`devvm-iocost.service`) |
| evening | build gate built and rolled out (`build-gate.service`) |

## Root cause

No limit on concurrent heavy work on a box whose disk delivers about 200 random IOPS. Agents start builds and tests freely, subagents multiply that, and a stalled build holds its agent alive while more arrive.

## Why detection failed

The stall was visible in `/proc/pressure/io` and in the IO guard's log, which recorded `skip-clamp reason=host` while the host disk was busy. No alert fires on sustained devvm IO stall. People noticed first.

## Fix

- **iocost** (`devvm-iocost.service`): turns on the kernel's IO cost controller for the root disk, so IO weights decide who waits: system services 200, a person's pane 100, an agent's command 50, Docker 50. It helps when the devvm itself is the load; when other VMs saturate the host disk, the queue is on the host and weights do not reach it (measured the same evening: light p95 910 ms off, 719-1800 ms on). [devvm-io-guard.md](../architecture/devvm-io-guard.md), "iocost".
- **Build gate** (`build-gate.service`): a BPF exec hook holds heavy builds and tests from agents' process trees, and a daemon runs at most 3 at once, with a pressure rule for the 2nd and 3rd and 4-CPU worker caps. People's terminals are not gated. [devvm-build-gate.md](../architecture/devvm-build-gate.md).

## Prevention Plan

| item | status |
|---|---|
| Limit concurrent heavy agent builds and tests (build gate, spec 010) | done |
| Agents' commands yield the disk to people (iocost, IOWeight=50 on agent command scopes) | done |
| Judge iocost and the gate together in a quiet host window with the 10-agent replay (`specs/010-build-gate/quickstart.md`, test 15) | done for iocost, 2026-12-28, quiet host: light reader p95 256-436 ms on vs 745-1,220 ms off, p50 22-47 ms vs 247-430 ms; iocost stays on ([devvm-io-guard.md](../architecture/devvm-io-guard.md), "iocost"). The gate was not judged: it is switched off since 2026-12-28 (infra#359, its SIGSTOP holds broke job-control agent shells) |

## Lessons

- A count of concurrent heavy jobs is the control that matters on a 200-IOPS disk; weights only decide who waits.
- Pausing agents restored the box in minutes. Resuming them one at a time while watching the stall kept it usable; resuming several together brought it back to 78%.
- Host-level load from other VMs can keep the devvm's stall over 60% with no devvm load at all, so a pure pressure rule would starve agents; the gate admits one job whatever the pressure.
