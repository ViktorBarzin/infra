# CI waste and disk operations on the Sofia R730 (2026-12-27)

Read-only investigation. Nothing was changed: no commits, no config, no pipeline triggers, no kubectl writes. Scope is wasted work and disk operations, not run time.

## Summary

- From 2026-12-20 to 12-27 CI started about **253 workflows and 1,065 pods a day** (2 of every workflow's pods are local-path helper pods for its workspace volume). That is about 19% of the cluster's pod creations, about **8% of etcd writes** and about **13 guest disk writes/s** on the CI nodes (19% of their writes), or 3-4% of the R730's normal ~550 IOPS.
- Each CI pod costs about **1,000 guest disk writes on its CI node** (all-in: clone, step, helpers, teardown) and **126 on k8s-master** (etcd, 49 etcd writes per pod). An infra clone alone is 3,500 write bios and 70 MB (about 1,000-1,300 device writes).
- The largest waste of the week, push-triggered infra pipelines, ended tonight: the other thread's `997c572f9` ("a push starts nothing") reached master at **19:10 UTC**. It removes about 400k guest writes a day if Run now stays rare.
- What is left is mostly **hourly work that usually does nothing**: router-provision (clones 70 MB of infra to run two SSH scripts that write about 20 bios), the Renovate redispatch cron (redundant with the Scheduled run's own hand-off step), realestate-crawler's hourly "is master built" cron (clones a 105 MB repo), plus 65 relay pipelines a day for app builds and 3-pod app deploys.
- Separate from disk on the nodes: the fallback GitHub runner sends about **9,400 log rows per job** to the shared Postgres, 91% of all Woodpecker log rows on 12-27, almost all of them runner debug lines.

## Method

| What | Source | Window |
|---|---|---|
| Runs, workflows, steps, states, durations, changed files | Woodpecker DB, read on the CNPG **replica** `pg-cluster-v18-2` (`pipelines`, `workflows`, `steps`) | 2026-12-20 19:10 to 12-27 19:10 UTC, 1,682 pipelines |
| Apply outcomes (stacks to apply, superseded, OK) | `log_entries` lines of the 476 apply steps of repos 1 and 82 | same |
| Log rows per step kind | `log_entries` joined on the step index | 24 h to 19:15 UTC |
| Per-pod writes | 2-s sampler of cgroup v2 `io.stat` (root disk `8:0`) for every pod cgroup, containerd, kubelet, plus `/proc/diskstats`, on k8s-node2, node4, node5 | 19:09:43 to 20:09:43 UTC |
| Pod to cgroup mapping | `kubectl get pods -A -w` | same |
| Disk writes per CI pod | hourly regression: guest `node_disk_writes_completed_total{device="sda"}` of node2+node4+node5 against CI pods started per hour (DB) | 138 h |
| etcd and master cost per pod | hourly regression: `etcd_mvcc_put_total + etcd_mvcc_delete_total`, and master's `sda` writes, against `apiserver_request_total{resource="pods",verb="POST",subresource=""}` | 137 h |
| Image pulls | containerd journal `stop pulling image ... bytes read` | since each node's boot (node2 30 h, node4 3.5 h, node5 6 h) |

"Disk ops" means guest disk write requests as the VM's diskstats counts them. The host LV counts 1.2-1.5 times more for small writes (`docs/research/2026-12-27-r730-iops/node-disk-writes.md`).

### Unit costs

| Unit | Value | How | Confidence |
|---|---|---|---|
| CI pod, all-in, on its CI node | **1,018 guest writes** (95% range 780-1,250) | slope of CI-node writes/h on CI pods/h, r 0.59, mean 46.5 CI pods/h | medium. Trivial pods sit below it, infra-clone workflows above. Clone count and pod count correlate 0.92, so the regression cannot split them |
| Any pod, on k8s-master | **126 guest writes** (+-26) and **49 etcd writes** | slopes on cluster pod creations/h, r 0.63 and 0.90; intercepts 78,654 writes/h and 15,026 etcd writes/h | medium-high |
| Infra clone (`plugin-git`, depth 1-2) | **3,499-3,586 write bios, 70.4-70.6 MB** in the clone pod's cgroup, 5 of 5 clones: node4 19:11 (Run now), node5 19:17 (router-provision), 19:35 (terminal-lobby-deploy), 19:47 (redispatch), node4 20:07 (Scheduled run) | io.stat | high for bios. The device saw about 700 requests in the same 2-s slice (bios merge 4-5 to 1), then metadata and journal writes: **about 1,000-1,300 device writes per clone** (est.) |
| realestate-crawler clone | 2,235 bios, 104.7 MB (node5 19:40) | io.stat | high, one sample |
| App clone | 325 bios / 7.3 MB (ha-fleet-manager) and 1,351 bios / 35.9 MB (another app deploy) | io.stat | two samples |
| Workflow end (pod teardown and the helper pod's `rm -rf` of the workspace) | 600-1,900 device writes within 10 s, 8 events on node5 | diskstats around each delete helper pod, baseline not subtracted per event | low-medium |
| Router-provision steps (`sofia`, `london`) | 7 and 10 bios | io.stat | high |

In the sampler hour, Woodpecker step pods wrote 21,323 of the 42,892 pod write bios on node4 (50%) and 13,704 of 28,533 on node5 (48%); node2 ran no CI pod in that hour.

The research doc's earlier figure, 300-500 writes per pod start (containerd `meta.db`, kubelet, snapshots), is the floor of the all-in figure above.

## What changed today (do not duplicate)

`git log --since=3.days forgejo/master -- .woodpecker stacks/woodpecker` plus the scripts they call:

| Commit (UTC) | Change | Effect on this report |
|---|---|---|
| `974289f5a` 00:10 | pve-scripts-sync uses one SSH connection per run | 2,418 PVE root logins on 12-26 become about 1 per run |
| `e9494bd0d`, `a61fb3c33`, `fa397846b` 01:16-03:03 | gha-runner scratch in memory; builder volumes back on local-path | runner build writes off the node disks |
| `0bf2a77cc` 14:54 | k8s-node5 becomes a CI node | images now unpack on three nodes |
| `95f59f8aa` 14:40 | hourly Scheduled run and Run now | +24 infra workflows a day |
| `109cbeb83` 14:59 | pushes queue instead of cancelling | no more killed applies |
| `bc486e21e` 16:41 | CI pods at `tier-4-aux` | none |
| **`997c572f9` 19:10** | **an infra push starts nothing**; default, the four jobs and router-provision lose their push triggers | removes the push-era waste below |

The repo-82 push pipeline #6415 (19:07:58) was the last one.

## Inventory

### Measured, 2026-12-20 to 12-27 (push era)

| Pipeline | Runs/7 d | Runs/day | Step pods/run | Pods/day with helpers | Clone | Median or mean s |
|---|---|---|---|---|---|---|
| infra apply on push (`default.yml`, repo 82) | 539 | 77.0 | 2.78 | 368 | infra | p50 67 |
| ci-route (repo 1, manual) | 245 | 35.0 | 1.01 | 105 | none | 39 |
| app `build.yml` relay (app push, runs `ci-route --request`) | 207 | 29.6 | 1.11 | 92 | none | 26 |
| router-provision cron (hourly :17) | 158 | 22.6 | 3.00 | 113 | infra | 71 |
| realestate-crawler `web-catchup` cron (hourly :40) | 158 | 22.6 | 1.99 | 90 | 105 MB repo | 52 |
| app deploy (manual, `deploy.yml`) | 146 | 20.9 | 2.99 | 104 | app | 106 |
| gha-runner (In-cluster build) | 101 | 14.4 | 2.01 incl. DinD service | 58 | none | 711 |
| router-provision on push, repo 82 / repo 1 | 51 / 18 | 9.9 | 2.9-3.0 | 49 | infra | 46-86 |
| pve-scripts-sync on push, repo 82 / repo 1 | 49 / 15 | 9.1 | 1.9-2.1 | 36 | infra | 115 |
| renovate-redispatch cron (hourly :47, since 12-26 22:31) | 26 | 3.7 (24 from now) | 2.00 | 15 (96) | infra | 83 |
| terminal-lobby-deploy | 18 | 2.6 | 2.00 | 10 | infra | 196 |
| postmortem-todos on push, 82 / 1 | 10 / 1 | 1.6 | 1.7-2.0 | 6 | infra | 56 |
| drift-detection (04:00, plus one manual 18:02 today) | 8 | 1.1 | 2.00 | 5 | infra | 3,090 |
| renovate-verify | 7 | 1.0 | 2.29 | 4 | infra, depth 100 | 607 |
| Scheduled run / Run now (since 14:40) | 5 / 4 | (24 from now) | 1.6-2.5 | | infra | |
| first-party-deploy, renew-tls, nfs-exports, registry sync | 8 | 1.1 | | 5 | infra | |
| **Total** | **1,771 workflows** | **253** | | **1,065** | ~130 infra clones/day | |

CI support CronJobs add 78 pods a day: `infra-ci-status` every 30 min (48), `woodpecker-pvc-reaper` hourly (24), `vault-woodpecker-sync` 6-hourly (4), log purge and pipeline health daily (2).

### From tonight (after `997c572f9`)

Disk ops use 1.0k per pod (node plus master, rounded) and 1.1k per infra clone, so the total matches the regression. Infra-clone kinds are therefore not double counted. Range about +-35%.

| Pipeline | Runs/day | Pods/run | Pods/day | Est. guest disk ops/day | etcd writes/day |
|---|---|---|---|---|---|
| router-provision (cron :17) | 24 | 5 | 120 | **~145k** | 5.9k |
| Scheduled run (cron :07) | 24 | 4 | 96 | ~120k | 4.7k |
| renovate-redispatch (cron :47) | 24 | 4 | 96 | ~120k | 4.7k |
| realestate-crawler web-catchup (cron :40) | 22.6 | 4 | 90 | ~105k | 4.4k |
| ci-route | 35 | 3 | 105 | ~105k | 5.1k |
| app deploy | 20.9 | 5 | 104 | ~105k | 5.1k |
| app build.yml relay | 29.6 | 3.1 | 92 | ~92k | 4.5k |
| gha-runner (only while GitHub minutes are out) | 14.4 (63 on 12-27) | 4 | 58 | ~58k, plus Postgres log rows | 2.8k |
| CI support CronJobs | 78 | 1 | 78 | ~41k (at 0.53k per short cronjob pod) | 3.8k |
| ci-jobs, terminal-lobby, first-party, renovate-verify | ~7 | 4 | ~30 | ~38k | 1.5k |
| drift-detection | 1 | 4 | 4 | ~10k | 0.2k |
| Run now | unknown | 4 | | ~5k per run | 0.2k per run |
| **Total** | | | **~870** | **~940k (10.9/s guest, 13-16/s host)** | **~43k** |

The push era ran about 1.2M a day. The difference is the push pipelines below, minus 24 Scheduled runs.

## Waste found

### Push era, fixed tonight by the other thread (measured, for the record)

Repo-82 push pipelines 2026-12-20 to 12-27 (539), classified from the apply logs:

| Outcome | Pipelines | Runner time | Note |
|---|---|---|---|
| applied stacks | 209 | 15.8 h | 7 more exited early or never started |
| applied **zero** stacks | 164 | 2.8 h | 137 of them changed no path under `stacks/`, `modules/`, `config.tfvars` or `terragrunt.hcl` (docs, cli, playbooks, scripts only) |
| **killed** by the next push | 143 | 8.6 h | 141 stack applies had finished before the kill and were done again later |
| superseded while waiting for the apply lock (after 14:59) | 16 | 2.8 h | each still cloned infra and held 3Gi |

- `notify-nonadmin-push` started a pod on every push; 441 of 481 exited at once (author viktor or renovate-bot).
- Path filters on merge commits: pve-scripts-sync ran 64 times for 17 commits that changed its files; router-provision ran 69 push runs for 21. Merge commits such as "Merge forgejo/master into wizard/..." list master's files again (pipeline 6413 lists `scripts/nightly-chain.sh`, `daily-backup.sh` and more).
- 34 push runs on repo 1 (GitHub mirror) duplicated a repo-82 run of the same commit, because the job files had no `repo:` filter.

`997c572f9` removes the push trigger from all of these. Worth checking tomorrow: the number of Run now pipelines, which replace pushes.

### Still present

1. **renovate-redispatch duplicates the Scheduled run.** `default.yml`'s hand-off step says "Older hand-offs with no verify pipeline running get one too (the hourly redispatch cron does the same)". The cron was added when push pipelines were the apply path. Now the :07 Scheduled run does it hourly, and the :47 cron clones infra (3,582 bios measured at 19:47 on node5) to run a 5-s script that usually finds nothing. 24 runs, 96 pods, 24 clones a day.
2. **router-provision clones the whole infra tree hourly for 17 bios of work.** Measured at 19:17 on node5: clone 3,499 bios / 70.4 MB, `sofia` 7 bios, `london` 10 bios. Five pods per run (clone, sofia, london, two helpers). The two router steps run in parallel pods, and the files it reads sit under the 10 paths its old push filter listed (3,558 files are cloned).
3. **realestate-crawler `web-catchup`** (Woodpecker cron on repo 7, `40 * * * *`) clones the 105 MB repo hourly to run `.woodpecker/web_catchup.py`, which printed "master 078a87df is built" at 19:41. ADR-0064 phase 5 moved the crawler's builds to immovika's own GitHub minutes, so this watchdog no longer needs the cluster.
4. **App release = up to four pipelines.** An app push runs the app's `build.yml` (one pod, `infra-ci` pulled, only to call `ci-route --request`), then infra's `ci-route` (one pod), then on GitHub the build, then `deploy.yml` (clone, `check-vars`, `deploy`: 3 pods). With helpers that is about 11 pods per release, for one `workflow_dispatch` and one `kubectl set image`. The deploy's clone is never read, and `check-vars` is a one-line test.
5. **Workspace volume per workflow.** Woodpecker's Kubernetes backend makes a local-path PVC for every workflow, even `skip_clone` one-step ones, and local-path runs a create and a delete helper pod for it: about 500 of the 1,065 daily CI pods. No Woodpecker 3.19 setting avoids it (`stacks/woodpecker/main.tf`, reaper comment). The lever is fewer workflows.
6. **gha-runner log volume in Postgres.** The base image `ghcr.io/actions/actions-runner` sets `ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=1`, and `images/gha-runner/gha_runner.py` echoes everything. Step 74176 logged 20,186 rows, 9,312 of them `ActionManifestManagerLegacy` dumps. In the 24 h to 19:15, `run-jobs` wrote 592,084 of 650k Woodpecker log rows (50.5 MB). `log_entries` took 306k inserts on the primary since its stats began about 19 h ago. One earlier window put Woodpecker at 13 of 58 kB/s statement WAL on the shared Postgres (memory 22729). Not converted to disk ops.
7. **CI support CronJobs**: 72 of the 78 pods a day are `infra-ci-status` (every 30 min, for an hourly run) and the hourly PVC reaper.
8. **Scheduled run clone path.** It clones the GitHub mirror, then `ci-run start` fetches and checks out Forgejo master. In a quiet hour (marker at master, nothing pending) the clone and the apply pod still run.
9. **infra-ci rebuilds for ci-route edits.** `ci/route/ci_route.py` is in `build-infra-ci.yml`'s paths: 2 of the 3 rebuilds in 7 days were ci-route changes, and each CI node then pulls 423 MB (node2 pulled 838 MB of infra-ci in 30 h). Every other `pull: true` of `infra-ci:latest` is a manifest check (141 pulls on node2, 0 bytes).
10. Small: 9 of 91 gha-runner pipelines ran no job (another runner took it, median 106 s each). 23 headless Services `wp-hsvc-*` leaked since March (no IO cost).

Not waste: the apply work itself (pipeline #6415 wrote 394 MB in 1,115 bios applying about 150 stacks), drift-detection (6,827 bios, 178 MB over 44 min, daily), image pulls of new versions.

## Fixes, ranked

Saving is guest disk ops a day on the CI nodes and master, est. +-35%.

| # | Fix | Saving | Risk | Where | Overlap |
|---|---|---|---|---|---|
| 1 | Retire the `renovate-rails-redispatch` cron; the Scheduled run's hand-off redispatches every hour | ~120k, 4.7k etcd writes, 24 clones | low: a lost verify restarts at :07 instead of :47 | `stacks/woodpecker/main.tf` `local.woodpecker_crons` (set `enabled = false`), `.woodpecker/renovate-redispatch.yml`, runbook `renovate.md` | rails are the other thread's; confirm with it |
| 2 | router-provision: one step for both routers, a sparse clone of its 10 paths, and a 6-hourly cron if an hour's repair delay is not needed | 50k as is, ~125k with 6-hourly | low; cadence is Viktor's call | `.woodpecker/router-provision.yml`, cron in `stacks/woodpecker/main.tf` | none (`997c572f9` removed only its push trigger) |
| 3 | Move realestate-crawler `web-catchup` to a GitHub `schedule` on immovika's minutes, or drop it | ~105k, 4.4k etcd | low | realestate-crawler repo, Woodpecker cron `web-catchup` on repo 7 | ADR-0064 phase 5 changed this repo's build.yml |
| 4 | App `deploy.yml` template: `skip_clone: true`, fold `check-vars` into `deploy` | ~42k, 2k etcd | low; about 60 repos to update as one tagged batch | `app-template/.woodpecker/deploy.yml`, `scripts/offinfra-templates/deploy.yml.tmpl` | none |
| 5 | gha-runner: echo only non-INFO runner lines (keep the job-assigned detection) | ~9,000 Postgres rows per runner job; 592k rows/day on 12-27 | none | `images/gha-runner/gha_runner.py` (`pump`) | none |
| 6 | Fold the PVC reaper into the Scheduled run; replace `infra-ci-status` polling with alerts on the timestamps the run pushes | ~38k, 3.5k etcd | low-medium: keep a missing-run alert that does not depend on the run | `stacks/woodpecker/main.tf`, `stacks/ci-pipeline-health` | `infra_ci_status.py` was rewired today (ADR-0064 phase 2) |
| 7 | Replace the app relay (app `build.yml` plus `ci-route` pipeline) with a Forgejo push webhook to a small ci-route service | ~200k, 9.7k etcd | medium: new always-on service holding the GitHub token; design decision | `ci/route`, `app-template/.woodpecker/build.yml`, ~60 repos | ci-route changed twice today (`29159d225`, `9eb53abf9`) |
| 8 | Scheduled run: check marker against Forgejo master before cloning (custom clone step), clone Forgejo directly, sparse-checkout away docs, cli, tests, specs (1,160 files, 14.6 MB; no stack reads them) | 15-40k | low-medium | `.woodpecker/default.yml`, `scripts/ci-run` | high: built today by the other thread; hand it over |
| 9 | Ship ci-route in its own small image, out of `infra-ci`'s build paths | 10-20k averaged, bursty | low | `.github/workflows/build-infra-ci.yml`, `ci/route` | ci-route work |

1-6 together: about 355k a day (430k with a 6-hourly router-provision), 38-46% of tonight's ~940k, with no design change. 7 is the largest single item and needs a decision.

## Gaps

- The sampler hour covered one Scheduled run start (20:07), one Run now, router-provision, redispatch, web-catchup, one terminal-lobby deploy, one app deploy, two gha-runner pipelines and two push applies. Pod-start overhead is charged to containerd, kubelet and the root cgroup, so per-kind numbers use the 7-day regression, not a per-pod trace.
- io.stat counts bios before merging; the device count for a clone is from diskstats in the same 2-s slice, one node at a time, with other work running.
- Postgres disk ops from log rows were not measured; `pg_stat_statements` is not installed.
- Run now frequency after tonight is unknown.
- PVE root writes from pve-scripts-sync after `974289f5a` were not re-measured.

Scratch data: `/tmp/node-iops/ci-trace/` (`pipelines7d.json`, `applylines.json`, `io-node*.log`, `pods-watch*.log`, `analyze.py`).
