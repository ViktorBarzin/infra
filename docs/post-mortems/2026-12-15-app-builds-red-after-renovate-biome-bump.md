# App builds red for two weeks after Renovate's Biome bumps

- Date: 2026-12-15 to 2026-12-29
- Status: fixed 2026-12-29 07:45 UTC (last repo, alexa-assistant `81501e6`)
- Severity: SEV2
- Issue: infra#362
- Affected: four first-party apps on the default stack: tasks, datenight, trip-reel (reels) and alexa-assistant. No app went down: each kept running its last good image, and nothing new deployed. tasks stayed on `3705f984` (built 2026-12-11) for 18 days.

## Summary

The renovate-apps job lands dependency updates straight on each app's
master (`automergeType: branch`, `ignoreTests: true`, ADR-0001 "Delivery").
On 2026-12-15 it landed Biome 2.6.11 in all four apps. That release formats
short union types on one line, so `bun run check` found formatting errors in
code that had not changed, and the GitHub build stopped at its
`lint-and-test` job. The `build` and `deploy` jobs were skipped on every
later push. The 2026-12-26 bump to Biome 2.6.12 added more formatting
errors, and fast-check 5 (2026-12-20) broke the type check in tasks and
alexa-assistant. Nobody saw that second break, because the job stopped at
`bun run check` before the type check ran.

Each failed run posted to Slack through the workflow's `notify-failure`
job, and nothing else. No alert covers an app whose master build stays red.
Viktor filed infra#362 on 2026-12-28.

## Timeline (UTC)

| time | event |
|---|---|
| 12-11 18:49 | last green tasks build, `3705f984`; it stays live until 12-29 |
| 12-15 18:48-18:51 | Renovate lands `@biomejs/biome` 2.6.11 in tasks (`86c1a6c`), alexa-assistant, datenight and trip-reel |
| 12-15 18:49 | tasks run fails at `bun run check`; every later master build of the four apps fails at the same step |
| 12-20 06:48 | Renovate lands fast-check 5 in tasks (`3fd3679`) and alexa-assistant (`2c09f42`); it has no default export, so the type check would fail too, but the job never gets that far |
| 12-26 12:49-12:52 | Renovate lands Biome 2.6.12 in all four repos; more formatting errors |
| 12-28 10:07 | infra#362 filed for tasks; 10:51 the same failure is found in datenight, alexa-assistant and trip-reel |
| 12-28 12:11 | the issue fixer finds the one hidden error behind `Diagnostics not shown: 37` (a reformatted union in `src/test/fake-nextcloud.server.ts`) and escalates: the fix is in the app repos, which it may not push to |
| 12-28 18:56 | tasks `ee3c2e3`: fast-check 5 imports and Biome formatting fixed |
| 12-28 23:32 | datenight `3193f3a`: Biome 2.6.12 formatting and two `useOptionalChain` fixes |
| 12-29 00:27-01:43 | trip-reel `6f570dc`, datenight `b330558` and tasks `ecb7591` land with the shared component library move; all three build and deploy green |
| 12-29 07:43-07:45 | alexa-assistant `b6f54e7` (Biome format and `biome migrate`) and `81501e6` (fast-check as a namespace import); GitHub run 52475576885 green. The app had been retired on 12-28, so nothing deploys |

## Root cause

Renovate lands app updates on master without waiting for the app's own
check (`ignoreTests: true` in `stacks/renovate/files/config-apps.js`). This
is the ADR-0001 policy: the app's CI runs after the landing and before the
deploy, so a breaking bump stops at CI and the running version stays up.
That part worked: no broken build reached production.

The gap is what happens next. A formatter or linter release can fail the
check without any code change, and a red master blocks every later deploy
of the app, its own changes included. Nothing repairs master or brings the
break to a person except one Slack message per failed run, and those came
from four repos for two weeks without anyone acting on them. A second break
(fast-check 5) then hid behind the first.

## Fix

- tasks `ee3c2e3` and `ecb7591`, datenight `3193f3a` and `b330558`,
  trip-reel `6f570dc`, alexa-assistant `b6f54e7` and `81501e6`: Biome
  2.6.12 formatting, `biome migrate`, `useOptionalChain` fixes and
  fast-check 5 namespace imports.
- The tasks repo's Forgejo default branch is now `master` (it was a stale
  `main`).
- infra `fd164d629` removes the retired alexa-assistant from ci-route's
  `repos.txt`.

## Decision on prevention

Renovate keeps landing straight on master (ADR-0001 unchanged, Viktor,
2026-12-29). Occasional breaks from automerged bumps are accepted and fixed
forward.

The alternative considered was to have Renovate wait for each app's check
and open a pull request when it fails. Here that needs three things:
ci-route would have to build `renovate/*` branches and post the result to
Forgejo as a commit status, because Renovate reads statuses from Forgejo
and these repos post none; about 37 app workflows would need master-only
guards on their tag, image and deploy jobs, because some of them (datenight,
wealth) deploy from any branch they are dispatched on; and each bump would
build twice on GitHub's free minutes. Viktor judged the cost higher than
the occasional break.

What this incident does show is a detection gap: a red master went unseen
for two weeks. The plan below closes it.

## Prevention Plan

| Priority | Action | Type | Details | Status |
|----------|--------|------|---------|--------|
| P0 | Fix the four apps' checks | Code | Commits listed under Fix | Done |
| P1 | Alert when a listed repo's default-branch build has been red for 24 h | Alert | ci-route's backstop pass (`ci/route/service.py`, `backstop_once`, every 20 min) already lists each listed repo's GitHub runs. Have it also export a gauge `ci_route_default_branch_failing{repo, workflow}`: 1 when the newest completed run of the workflow on the repo's default branch has conclusion `failure`, else 0, set for every rule that matches the default branch. Add a unit test in `ci/route/test_service.py` with a fake GitHub that returns a failed and a successful newest run. In `stacks/monitoring/modules/monitoring/alert_rules/ci-route.yaml` add `CIRouteDefaultBranchFailing`: `max by (repo, workflow) (ci_route_default_branch_failing) > 0` for 24h, severity warning, description naming infra#362, that the app keeps running its last good image and deploys nothing until master builds, and that the first thing to check is the failed job's log for a dependency bump by Renovate Bot. | TODO |

## Lessons

- A check that fails before later steps hides those steps' failures. After
  fixing the first error, run the whole job (check, typecheck, tests) before
  calling the build fixed.
- Biome's summary line can count an error that the diagnostics list leaves
  out (`Diagnostics not shown: 37`). Run `bun run check` locally, or raise
  `--max-diagnostics`, to see every error.
- A Slack message per failed run is not detection when several repos fail
  at once for days. A state that blocks deploys needs an alert with a
  duration.
