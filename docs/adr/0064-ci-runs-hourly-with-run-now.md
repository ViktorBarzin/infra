# ADR-0064: Infra applies run hourly, and an infra push starts nothing unless someone asks for a run now

- Status: accepted, built 2026-12-27
- Date: 2026-12-27
- Related: ADR-0002 (builds on GitHub Actions, in-cluster builds while minutes are out), `docs/architecture/ci-cd.md`, `docs/plans/2026-12-27-hourly-ci.md`

## Context

Every push started CI. Measured from 2026-12-13 to 2026-12-27:

- Infra had 53 push pipelines a day. The next push killed 20% of them, 99 while they were applying, and the stacks of a killed pipeline were never applied while CI showed green. 35% of pipelines applied nothing.
- On 12-26, 20 infra pipelines ran in 47 minutes, and node2 wrote 21 GB in that hour.
- In-cluster app builds wrote 284 GB in 14 days, 4 to 13 GB per build. realestate-crawler wrote 140 GB of that, because it was forced in-cluster to spare the immovika org's minutes. immovika had used 43 of its 2,000 free minutes in December. One infra apply writes about 0.18 GB.
- App pushes already arrive close to hourly per repo: 438 pushes fell in 333 distinct hours. Hourly app builds would cut about a quarter of builds and about 9% of private minutes.

The goal is less disk IO on the CI nodes and on the shared HDD pool behind them.

## Decision

- A **Scheduled run** each hour applies every **Pending stack**. A stack stays pending until one of its applies succeeds, so a failed or interrupted run loses nothing.
- The infra jobs that ran only on push (the PVE scripts sync, the NFS exports sync, the registry config sync, the post-mortem TODO dispatch) join the hourly run. Each one runs when its own files have changed since its last success.
- An infra push starts nothing. Viktor, agents with the Vault CI token, and the fixer agents may ask for a **Run now**. `homelab work land` starts one only with `--now`.
- App repos keep building on push, on GitHub's runners, and in the cluster while the month's private minutes are used up, as ADR-0002 sets out.
- realestate-crawler builds on the immovika org's own free GitHub minutes, not in the cluster.
- infra's and cloud-builder's own GitHub workflows keep their push triggers, as ADR-0002 set out, so the images that repair the cluster never wait for the cluster's scheduler.
- Agents with apply access can still apply a stack with `homelab tf apply`. That marks the stack applied only when it ran from a clean checkout of current master.

## Considered options

- **Hourly app builds as well.** About 2 to 3 GB a day less once the crawler moves, for a rewrite of about 60 app repos, a new `homelab deploy wait`, and a Run now path for contributors who have no CI account. Rejected.
- **Push-triggered infra CI with a debounce.** Agents land throughout the day, so the quiet gaps are short and the run count barely falls, and killed applies still lose stacks. Rejected.
- **Nightly runs.** Nearly every change someone wants to see would need a Run now. Rejected for hourly.
- **Agents build releases on the devvm.** The devvm stalls on IO 46% of the time at p95 and shares the same HDD pool. Rejected.

## Consequences

- An infra change reaches the cluster up to an hour after it lands unless someone asks for a Run now or applies it locally. The fixer flows and `homelab deploy tv` start a Run now.
- `homelab work land` in infra no longer watches a pipeline by default. `ci watch`, `ci status` and the InfraCIRed alert follow scheduled runs instead of push pipelines.
- drift-detection leaves out Pending stacks, or it would report every change that is waiting for the hour.
