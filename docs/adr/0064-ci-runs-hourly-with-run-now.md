# ADR-0064: CI runs hourly, and a push starts nothing unless someone asks for a run now

- Status: accepted, not yet built
- Date: 2026-12-27
- Related: ADR-0002 (builds on GitHub Actions; its 2026-11-26 amendment allowed in-cluster builds while minutes are out), `docs/architecture/ci-cd.md`

## Context

Every push started CI. Measured from 2026-12-13 to 2026-12-27:

- Infra had 53 push pipelines a day. The next push killed 20% of them, 99 while they were applying, and the stacks of a killed pipeline were never applied while CI showed green. 35% of pipelines applied nothing.
- On 12-26, 20 infra pipelines ran in 47 minutes, and node2 wrote 21 GB in that hour.
- Private GitHub minutes ran out on 12-23 (2,021 of the free 2,000). After that, private builds ran on node4 as in-cluster builds, 10 to 24 a day. One tripit build wrote 23.5 GB in an hour.
- Across the 13 days before 12-26, the daily pipeline count did not correlate with node disk writes (r≈0). Most runs are small. The two writers above are the exception.

The goal is less disk IO on the CI nodes and on the shared HDD pool behind them.

## Decision

- A **Scheduled run** each hour applies every **Pending stack**, and builds and deploys every app whose master has moved since its last build. A stack stays pending until one of its applies succeeds, so a failed or interrupted run loses nothing.
- The infra jobs that ran only on push (the PVE scripts sync, the NFS exports sync, the registry config sync, the post-mortem TODO dispatch) join the hourly run. Each one runs when its own files have changed since its last success.
- A push starts nothing. Anyone who can push to a repo, including the fixer agents, may ask for a **Run now** for that repo. `homelab work land` starts one only with `--now`.
- An **In-cluster build** is allowed only for a Run now while the month's free minutes are used up. A scheduled build waits for the monthly reset.
- infra's and cloud-builder's own GitHub workflows keep their push triggers, as ADR-0002 set out, so the images that repair the cluster never wait for the cluster's scheduler.
- Agents with apply access can still apply a stack with `homelab tf apply`, and the next scheduled run then has nothing to do for it.

## Considered options

- **Push-triggered CI with a debounce.** This keeps the per-push model and waits for a quiet gap. Agents land throughout the day, so the gaps are short and the run count barely falls. It also cannot keep private builds inside the free minutes. Rejected.
- **Nightly runs.** Fewest runs, but nearly every change someone wants to see would need a Run now, and that gives the savings back. Rejected for hourly.
- **Agents build releases on the devvm.** The devvm stalls on IO 46% of the time at p95, and it shares the same HDD pool. Rejected: a Run now keeps builds on GitHub.
- **Keep in-cluster builds for every private build while minutes are out.** That load is the biggest CI writer on node4. Rejected, except for a Run now.

## Consequences

- A change reaches production up to an hour after it lands unless someone asks for a Run now. `homelab deploy wait` and the fixer flows have to start a Run now, or wait for the hour.
- `homelab work land` no longer watches a pipeline by default. `ci watch`, `ci status` and the InfraCIRed alert must follow scheduled runs instead of push pipelines.
- drift-detection must leave out Pending stacks, or it reports every change that is waiting for the hour.
