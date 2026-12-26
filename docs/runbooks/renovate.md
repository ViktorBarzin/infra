# Renovate

Renovate keeps third-party versions in this repo current: `helm_release` chart versions, image pins in `.tf` files, Helm values files, pins annotated with a `# renovate:` comment, and (since 2026-12-08) the FROM lines of the first-party Dockerfiles this repo builds. It runs as a CronJob in the `renovate` namespace (`stacks/renovate`), pushes one bump per run straight to `master` as the `renovate-bot` Forgejo account, and the Woodpecker pipeline applies it.

Design: `docs/plans/2026-10-09-software-currency-design.md` ("Phase 3"). Decision: ADR-0030.

## Where things are

| What | Where |
|---|---|
| Repo config (managers, package rules, holds) | `renovate.json5` at the repo root |
| Per-version ignore list (the rails append to it on a revert) | `renovate/ignored-versions.json`, pulled in as `local>viktor/infra//renovate/ignored-versions` |
| Runtime config (platform, token source, one commit per run) | `stacks/renovate/files/config.js` |
| Wrapper (Woodpecker-busy guard, rails-hold cool-down, optional stop after the first automerge, Pushgateway metrics) | `stacks/renovate/files/run-renovate.sh` |
| Kill switch | `variable "suspended"` in `stacks/renovate/main.tf`, default `false` since 2026-10-11 (set `true` to stop runs) |
| Bot token | Vault `secret/renovate`, property `forgejo_token`, delivered by the `renovate-env` ExternalSecret |
| GitHub token (release notes, API rate limit) | Vault `secret/viktor`, property `ghcr_pull_token` (classic PAT, `read:packages` scope only) |
| Cache (repo clone, lookup cache) | PVC `renovate/renovate-cache`, `proxmox-lvm`, 5Gi with autoresize to 20Gi, no backup (rebuilt by the next run) |

## How a run works

1. The wrapper asks Woodpecker for the last 10 pipelines of repo 82 (`viktor/infra`). If any is `running`, `pending` or `blocked`, it records exit code 75 and stops, because a push now would cancel that pipeline. It also stops with 75 when the rails held a bump in the last 2 hours (`renovate_rails_hold_timestamp_seconds` in Pushgateway; `RAILS_HOLD_COOLDOWN` overrides the 7200 s), so a blocked gate does not receive the same bump on every run. The CronJob fires every hour at :17 (since 2026-11-05; every 10 minutes from 2026-10-11 until the first backlog cleared on 2026-10-15, then every 6 hours until 2026-10-21, when 34 updates had queued up, then every 2 hours until 2026-11-05, when 29 updates were queued at a ceiling of about 12 a day). Two more checks then decide whether a run goes ahead (both added 2026-10-11, after outages on the shared Proxmox host):
   - Gap between bumps: the newest Renovate pipeline must have finished at least `RENOVATE_MIN_GAP` seconds ago (default 1200), so the cluster settles after one upgrade before the next starts. In practice one bump lands about every 30 to 40 minutes.
   - Calm gate: etcd WAL fsync p99 over 10 minutes must be at most `CALM_MAX_FSYNC` seconds (default 0.5), and `EtcdWalFsyncSlow` / `EtcdBackendCommitSlow` must not be firing (queried from `PROMETHEUS_URL`, default `http://prometheus-server.monitoring`). It fails closed: if Prometheus does not answer, the run is skipped. On 2026-10-11 the p99 reached 7.8 s while other workloads overloaded the host; applies time out in that state, and the rails could revert a good bump only because the cluster was slow.
   Each check records exit code 75 and prints its reason in the Job log.
   - CVE-first ordering (infra job only, `CVE_PRIORITY=1`, since 2026-11-04): `files/cve-priority.js` asks Prometheus for Trivy's fixable Critical/High CVEs in the deployed workloads (a Deployment's current ReplicaSet only) and exports `RENOVATE_PACKAGE_RULES`. Each affected image gets a rule with `prPriority` set to its number of distinct CVEs (patch, minor and digest updates; package name matched with or without a registry). Each affected namespace gets the same for Helm chart updates under `stacks/<namespace>/**`. The Job log shows one line, for example `cve-priority: 140 image rules, 96 chart rules; most CVEs: blakeblackshear/frigate (213), ...`. If Prometheus does not answer, the line says so and the run keeps the usual order. Majors are not raised by CVE count, and `HELD:` rules still apply. Majors slot (since 2026-11-05): on the weekday in `MAJORS_FIRST_WEEKDAY` (6, Saturday, UTC) the script also adds a rule that gives every pending major `prPriority` 2000, above any CVE rule, so that day's runs land majors first; the Job log says `cve-priority: majors day, major updates go first`. Without it, majors sort after every patch and minor and wait for as long as the queue is not empty. Known-exploited first (since 2026-12-21): an image carrying a CVE on CISA's known-exploited list (the `trivy:kev_vulnerability_id:current` record) gets a second rule with `prPriority` 2500 plus its count of such CVEs for its patch, minor and digest updates, and its namespace the same for Helm charts in `stacks/<namespace>/**`. That is above every count rule and the majors slot, and below the Dockerfile pin group (3000). The Job log names them: `cve-priority: known-exploited first: ...`. Before this, mpepping/cyberchef (11 CVEs, one known-exploited) waited 13 days behind images with more CVEs and fired `UpgradeFixNotLanded` and `TrivyKnownExploitedCVE`. Tests: `node --test stacks/renovate/files/cve-priority.test.js`.
2. Renovate clones the repo, looks up every dependency, and sorts the pending updates (vulnerability, priority, then pin, digest, patch, minor, major, then title). With the CVE rules, priority puts the update of the image with the most fixable CVEs first.
3. It commits the first update to `renovate/<stack>-<dep>` and fast-forwards `master` to it (`automergeType: branch`, `ignoreTests: true`). `prCommitsPerRunLimit: 1` stops every later branch in the same run, including the one Renovate's own post-automerge restart would otherwise land.
4. After the automerge Renovate logs `Restarting repository job after automerge result` and runs the repository job again. That second pass lands nothing (the commit limit is reached) and writes the Dependency Dashboard issue and the repository cache. It overlaps with the pipeline the push just started, so the pod runs at the `renovate` PriorityClass: the `tier-3-edge` value, so Woodpecker step pods cannot preempt it, and `preemptionPolicy: Never`, so it never evicts another pod. On 2026-10-11, at `tier-4-aux`, the step pods preempted it in two of three runs, and from `4b808e14` until the PriorityClass change the wrapper stopped Renovate at that log line, which also kept the dashboard from refreshing. That stop is still available with `RENOVATE_STOP_AFTER_AUTOMERGE=1` (SIGTERM to the process group, SIGKILL after `RENOVATE_STOP_GRACE`, default 20 s).
5. Pending-fix signal (infra job only, `CVE_PRIORITY=1`, since 2026-11-10): the wrapper also sets `RENOVATE_REPORT_TYPE=file` and `RENOVATE_REPORT_PATH=/tmp/renovate-report.json`. After a run that exited 0 and was not stopped early, `files/cve-fix-pending.js` reads that report, keeps the pending patch, minor and digest updates (majors are left out, because the HELD rules are majors) of running images with fixable Critical/High CVEs (same repository and tag) and of charts in `stacks/<ns>/` for namespaces with CVEs, and PUTs them to Pushgateway job `renovate-cve-fix` as `renovate_cve_fix_available_since_seconds`. `UpgradeFixNotLanded` fires when one of them is 7 days old. The Job log shows `cve-fix-pending: <deps> deps, <n> pending updates for images with CVEs, <m> older than 7 days`; a failure logs a `WARN` and does not fail the run. Tests: `node --test stacks/renovate/files/cve-fix-pending.test.js`.
6. The wrapper pushes `renovate_last_run_timestamp_seconds`, `renovate_last_run_exit_code`, `renovate_last_run_duration_seconds`, and on exit 0 `renovate_last_success_timestamp_seconds` to Pushgateway (`job="renovate"`, `instance="infra"`). A repository that Renovate aborts because a host it depends on failed (GitHub, a registry, Forgejo) ends with `Repository finished` and `"result": "external-host-error"` while Renovate still exits 0; the wrapper watches for that line and records the run as 1 (since 2026-10-19).

Branches that `prCommitsPerRunLimit` holds back log `Reached commits per run limit - skipping branch`. Renovate logs that at debug; `logLevelRemap` in `config.js` and `config-apps.js` raises it to info so it appears in the Job log.

Commit subjects read `<stack>: bump <dep> <old> -> <new>`. The body lists each pin and ends with `Renovate-Dep: <datasource> <package> <version>` trailers, which the rails use to write an ignore entry.

## Rails

Two pipelines run `scripts/renovate-rails` (since 2026-12-26). The infra push pipeline (`.woodpecker/default.yml`, apply step) prepares the bump around its usual apply loop, pushes its state, and hands the verify off to its own manual-event pipeline, `.woodpecker/renovate-verify.yml`. Woodpecker cancels a running push pipeline on every push to master, never a manual one, so a human push neither cancels a bump's 10-minute alert watch nor inherits it: before the split, about 39 human pipelines in 30 days cancelled a Renovate pipeline and then ran its watch themselves, about 11 minutes each. The rails act on commits whose git author is `renovate-bot@viktorbarzin.me`, plus the commits of a push made by the `renovate-bot` account that carry a `Renovate-Dep:` trailer, and the pushed commit itself. A human commit that sits in the same range (a `[ci skip]` push no pipeline ran) is never one of them: before infra#197 the rails counted every commit since the last pipeline, and reverted a human commit for an unrelated apply failure. For any other push it finds nothing to do and returns within a second.

```mermaid
flowchart TD
  P[push to master] --> D[detect changed stacks]
  D --> R{Renovate commits not yet<br/>handed off or reverted?}
  R -->|no| A[apply as before, move marker]
  R -->|yes| G{gate clear?<br/>waits up to 10 min}
  G -->|no| H[revert, no ignore entry<br/>Slack: held, move marker]
  G -->|yes| S[run the stack's backup CronJobs<br/>+ etcd snapshot for a chart bump]
  S -->|failed| H
  S --> B[baseline: verify --baseline<br/>which checks already fail]
  B --> A2[apply]
  A2 --> SP[state push: rebase, retry,<br/>head skips CI]
  SP --> HO[hand-off ConfigMap pinned to the<br/>pushed commit, move marker,<br/>start the verify pipeline]
  HO -. manual-event pipeline,<br/>not cancelled by pushes .-> V[scripts/verify/run per stack<br/>on the pinned commit]
  V -->|pass, or only checks<br/>that failed in the baseline| X[delete the hand-off]
  V -->|apply failed on a CI-side error,<br/>or the state stayed locked| HV[revert, no ignore entry]
  V -->|a check that passed in the baseline fails,<br/>or apply failed| F[revert on the newest master<br/>+ ignore entry, apply reverted tree]
  F --> I[file a broken issue on viktor/infra<br/>the fixer agent investigates]
  F --> W{previous version's new pods<br/>healthy for 2 min?}
  W -->|yes| FS[Slack names the snapshot]
  W -->|no: restarts or crash loop| RF[roll forward: bump back,<br/>ignore entry removed,<br/>apply, Slack: human needed]
  FS --> PU[push, head skips CI]
  RF --> PU
  HV --> PU
  PU --> X
```

| Pipeline | Stage | Command | What it does |
|---|---|---|---|
| push | prepare | `renovate-rails prepare`, after stack detection | Finds Renovate commits on master after the marker, minus ones a later commit reverted and ones an open hand-off holds. Runs the gate, the snapshot, then a baseline `scripts/verify/run --baseline <stack>` (a few seconds per stack, in parallel), and adds each commit's stack to the apply lists. |
| push | sync | `renovate-rails sync`, before the apply loops | Takes the CI apply lock, then rebases onto the newest master and adds the stacks of any commits found there to the apply lists. |
| push | apply | the platform and app loops | A failed apply of a stack the rails are verifying does not fail the step; the verify pipeline handles it. A stack whose state stays locked for the whole 10-minute wait fails the step. Before and after each apply, `renovate-rails overlap <stack>` marks every open hand-off that shares a namespace with the stack (window restart, below). |
| push | settle | `renovate-rails settle` | Reports a held or stuck bump (Slack, metrics) and moves the marker when there is nothing to hand off. |
| push | push | `renovate-rails push deploy`, `renovate-rails unlock` | The state push: fetch, rebase, push to Forgejo master, 3 retries when master moved. The pushed head carries the CI skip marker. Then releases the apply lock. |
| push | hand-off | `renovate-rails handoff` | Writes ConfigMap `woodpecker/renovate-rails-<push pipeline>` with the rails workspace (commits, stacks, `.rails_since`, baselines, snapshot list, apply results) and the commit just pushed, moves the marker, and starts the verify pipeline. Then starts one for any older hand-off whose verify pipeline is gone. |
| push | exit | last command | Red when a stack failed to apply or prepare could not revert a held bump. A reverted bump no longer turns the push pipeline red. |
| verify | verify | `renovate-rails verify` | Claims the hand-off, checks out its pinned commit, restores the workspace and runs `scripts/verify/run --since <time before apply> <stack>` for each stack. On a failed apply, or a verify failure the baseline did not already show, it takes the apply lock, reverts the commit on the newest master, pushes the revert, applies the reverted tree, checks that the previous version runs (rolling forward if it does not), posts to Slack, files the issue, writes Pushgateway metrics, pushes, and deletes the hand-off. |
| verify | exit | `renovate-rails exit` | Red when a bump was reverted, rolled forward or could not be handled. |
| cron | redispatch | `renovate-rails redispatch`, hourly (`.woodpecker/renovate-redispatch.yml`) | Starts a verify pipeline for every hand-off that has none running. |

The gate is the same opt-in allowlist the other unattended upgraders use. `renovate-rails` reads `UPGRADE_GATE_ALERTS` from `stacks/k8s-version-upgrade/scripts/upgrade-step.sh` (firing alerts with severity critical) and `alertFilterRegexp` from `stacks/kured/main.tf` (any firing alert), so there is one list to edit. It queries Prometheus directly, so an Alertmanager silence does not open it. If Prometheus does not answer, the gate counts as blocked. If the chain's list cannot be parsed, every firing critical blocks, as in the chain itself.

The snapshot runs, once, every unsuspended CronJob whose name ends in `-backup` in the stack's namespaces: `VERIFY_NAMESPACES` in its `verify.sh`, else the namespaces `scripts/verify/stack-namespaces` reads from the stack source (the same list the verify runner checks), else the stack name. Until 2026-10-14 the rails skipped the source step, so `servarr` resolved to `servarr` alone and the `aiostreams` backups never ran. `cnpg` also runs `dbaas/postgresql-backup`, and any Helm chart bump also runs `default/backup-etcd`, because a chart may change CRDs. The Jobs are named `rails-<cronjob>-<sha>-<n>` and kept for 24 hours. The Slack message and the revert commit name each Job and the NFS path it wrote to. No data is restored automatically.

A failed bump becomes one commit by `Woodpecker CI <ci@viktorbarzin.me>`: `Revert "<stack>: bump ..."`, with that exact version added to `renovate/ignored-versions.json`. For a digest-only pin the entry disables digest updates for the package instead (`matchUpdateTypes: ["digest"]`), and stays until someone removes it. The verify pipeline makes the revert on the newest master, not on the pinned commit, so the rollback apply keeps every later change to the stack. It applies the reverted tree itself, then pushes with the CI skip marker on the head commit (a `Woodpecker CI: ... [CI SKIP]` commit when the last commit lacks it). A push without it would start a push pipeline and cancel whichever push pipeline was running. The next push pipeline applies the reverted tree again: its diff range starts at the previous push pipeline's commit, so it includes commits pushed with the marker. That run is a no-op when the rollback apply succeeded, and the retry when it did not. The CI skip marker anywhere in a head commit's message makes Woodpecker skip the push, which is why the rails never write it into other text.

Which failures count. Before the apply, the rails run each stack's checks once with `--baseline`: quick, no alert window, no rollout or ingress waits. The checks that fail there were failing before the bump. After the apply, a failed verify reverts the bump only when a check fails that passed in the baseline. When every failed check also failed in the baseline, the bump counts as verified and the log names the pre-existing failures. Of the 27 reverts between 2026-10-10 and 2026-10-14, 22 were not caused by the bump; at least 9 of those were checks already failing before it (Kyverno webhook panics, a crash-looping immichframe, `resume` not running since July). The comparison uses check names, which name the workload or route (`floor: rollout immich/Deployment/immich-frame`, `floor: ingress aiostreams/aiostreams`). If the baseline produced no result, or the failed verify names no check, every failure counts, as before. `RAILS_BASELINE=0` in the pipeline environment turns the baseline off.

Rollback check and roll forward. After applying the reverted tree, the rails watch the stack's namespaces for 2 minutes (`RAILS_ROLLBACK_WATCH`). A pod created after the rollback apply started that restarts twice, or waits in `CrashLoopBackOff`, an image-pull error or a config error, means the previous version does not run. That happens when the bump changed state the old version cannot read: a database migration, a data format, a CRD. The rails then roll forward: a CI commit `Roll forward "<subject>"` re-applies the bump and removes its ignore entry, the stack is applied again, and the Slack message says both versions failed and a human needs to look (outcome 4). On 2026-10-14 AIOStreams v2.36.0 applied migrations 43 to 46, a verify probe caught it mid-startup, and the revert to v2.35.9 crash-looped for 20 hours on "Database is at migration 46 but this build only knows up to 42"; linkwarden's revert hit the same class on 2026-10-11 (Prisma P3009). A broken rollback costs the terraform rollout wait (up to 10 minutes for a Deployment that never becomes ready) plus the watch. The pods the failed bump created are older than the rollback, so their restarts do not count while they terminate.

Investigation (since 2026-11-10). Every bump the rails revert with an ignore entry, and every roll forward, also gets a Forgejo issue on `viktor/infra` labelled `broken`, titled `Renovate rails reverted: <commit subject>`. The `broken` label dispatches the fixer agent (claude-agent-service), so a failed upgrade is investigated without anyone picking it up: the body names the failed stack and reason, the pipeline URL and the blocked version, and asks the agent to fix the cause and remove the entry from `renovate/ignored-versions.json` in the same commit, or to leave it with evidence when the version is broken upstream. Viktor asked for this so the pipeline can upgrade everything over time on its own; until then a revert only posted to Slack and the version sat blocked (13 entries on 2026-11-10, of which 8 were obsolete or not caused by the bump). The issue is filed with the CI token (`secret/ci/global` `forgejo_repo_token`, user `viktor`), because the fixer's loop guard ignores issues its own bot account files. An open issue with the same title is not filed again, and a Forgejo error is logged without failing the rails. Held bumps get no issue.

A held bump (gate blocked, the snapshot failed, the apply failed on a CI-side error, or the state stayed locked) is reverted the same way but without an ignore entry, so Renovate offers it again after the 2-hour cool-down. The pipeline that holds it stays green: the push pipeline for a gate or snapshot hold, the verify pipeline for the others. A CI-side error is one the apply loops in `.woodpecker/default.yml` retry: a provider download from registry.terraform.io, a Vault 5xx or read deadline, the PG state credentials. When the third attempt still fails that way, the loop lists the stack in `.apply_transient` and the rails hold its bump instead of ignoring the version. Before 2026-11-09 these counted as bump failures: on 2026-11-08 pipelines #3432 and #3438 could not download providers, and the rails ignored redis_exporter v1.97.0, reactive-resume v6.1.0 and sablier 1.19.1, versions that were never applied.

Cancellation: a push to master cancels the running push pipeline, so a human push can stop the rails between prepare and the hand-off. The marker covers that. ConfigMap `woodpecker/renovate-rails`, key `last_handled`, holds the newest master commit up to which every Renovate commit was handed off, held or reverted; it moves when the hand-off is written. The next push pipeline, whoever pushed it, starts from the marker, finds the Renovate commit that was never handed off, applies its stack again (a no-op if it was applied) and hands it off. Commits an open hand-off already holds are skipped even when the marker did not move. The marker only moves forward along master, so a restarted older pipeline cannot move it back. If it is missing or not an ancestor of the commit being built, the rails fall back to the pipeline's diff base.

Hand-off. One ConfigMap per hand-off, `woodpecker/renovate-rails-<push pipeline number>`, labelled `renovate-rails/handoff=true`, never the marker ConfigMap (which `set_marker` rewrites whole). It holds every workspace file the verdict reads, so the baseline comparison works in the verify pipeline (without the baseline, every failure would count against the bump), plus `sha` (the commit the push pipeline pushed, with its Tier-0 `state(<stack>)` commits), `ns.<stack>`, `verify_pipeline` and `overlap.<stack>`. The verify pipeline checks out `sha`, never a master that may lack the Tier-0 state commit. One verify pipeline per hand-off, so a batch of bumps still shares one watch. Verify pipelines run on any agent.

Idempotent dispatch. The hand-off records its verify pipeline. A dispatcher (the push pipeline, or the hourly cron `renovate-rails-redispatch` on repo 82) reads the Woodpecker API and starts a new verify pipeline only when the recorded one is not pending, running or blocked. Each verify pipeline claims the hand-off with an atomic JSON patch (`test` on `verify_pipeline`, then `replace`), so of two started at once only one proceeds and the other stops green as a duplicate. Before reverting a commit, the verify checks that master does not already revert it, so a verify killed after its push and started again does not revert twice. A hand-off whose verify keeps failing stays and is retried every hour; the verify pipeline's failure step posts to Slack.

Window restart. The verify floor attributes alerts by namespace (`scripts/verify/lib.sh` `new_alerts`), so an alert caused by a later apply in the same namespace would count against the bump. Every push pipeline (and every rollback apply in a verify pipeline) records, before and after each stack apply, the time on each open hand-off with a stack that shares a namespace (`overlap.<stack>`). When the verify watch ends and such an apply happened between the bump's apply and the end of the watch, the result is set aside and the stack is checked again with `scripts/verify/run --alerts-at-end`: the alert window ends 600 s after that apply, and an alert counts only when it became active after the bump's own apply and is still firing at the end. The set-aside output is printed as `(set aside)`. The watch is capped at 3600 s from the bump's apply (`RAILS_WATCH_MAX`); the repo timeout is 120 minutes. The restart check that counts pod restarts since the bump's apply is unchanged.

Apply lock. Push pipelines run one at a time, but a verify pipeline runs beside them and its revert applies and pushes. ConfigMap `woodpecker/infra-apply-lock` (`data.holder` = `<namespace>/<pod>`) keeps the two apart: a push pipeline holds it from `sync` to its state push, a verify pipeline from its revert to its last push; a passing verify never takes it. Without it, both could apply one Tier-0 stack from different committed states (CI cannot take the Vault lock), and a push pipeline checked out before a revert could apply the reverted bump right after the rollback. Once a push pipeline holds the lock it rebases onto the newest master: a normal push would have cancelled it, so only commits pushed with the CI skip marker can be there, and their stacks join its apply lists. The lock is taken with an atomic create; a holder whose pod no longer exists (a killed pipeline) is taken over with an atomic JSON patch. A waiter gives up after 30 minutes (`RAILS_APPLY_LOCK_WAIT`): a push pipeline fails, a verify pipeline goes red and leaves its hand-off for the hourly redispatch, which verifies it again. The verify pushes the revert before the rollback apply, so a verify killed in between leaves master ahead of live, which the next push pipeline applies; a verify started again for the same hand-off applies the rollback without a second revert.

State locks. In CI, `scripts/tg` waits up to 10 minutes on both lock tiers: the Tier-1 PG lock (`TG_LOCK_TIMEOUT=10m`) and the Tier-0 Vault advisory lock a person's apply holds (`TG_VAULT_LOCK_WAIT=600`). CI reads the Vault lock and does not take it, because the `ci` policy cannot write `secret/locks/*`. A stack still locked after the wait fails the push pipeline; until 2026-12-26 it was a green "SKIPPED" that nothing re-applied. A bump whose stack stayed locked is held in the verify pipeline: reverted without an ignore entry, since it was never applied.

Metrics (Pushgateway, `job="renovate-rails"`): `renovate_rails_last_run_timestamp_seconds`, `renovate_rails_last_outcome` (0 verified, 1 reverted, 2 held, 3 not fully handled, 4 reverted and rolled forward), `renovate_rails_last_revert_timestamp_seconds` (outcomes 1 and 4), `renovate_rails_roll_forward_timestamp_seconds`, `renovate_rails_hold_timestamp_seconds`.

Working with the rails:

- Read what a run did: `homelab logs query '{namespace="woodpecker"} |= "[rails]"' --since 2h`.
- Retry a reverted version: delete its entry from `renovate/ignored-versions.json` and land that change.
- A revert's issue: `Renovate rails reverted: ...` on Forgejo `viktor/infra`, label `broken`. The fixer's progress shows in its labels and comments (the `file-issue` skill describes them); add `paused` to stop its run.
- After a roll forward (Slack ":rotating_light:", outcome 4): the stack runs the bumped version that failed its checks. Read the newly failing checks in the revert commit's `Why:` line and fix forward. Do not pin the old version again unless you restore the data the bump migrated (the snapshot named in the message).
- See or move the marker: `kubectl -n woodpecker get cm renovate-rails -o yaml`. Deleting it makes the next pipeline consider only its own diff.
- The apply lock: `kubectl -n woodpecker get cm infra-apply-lock -o yaml` names the holder pod and its pipeline. Delete it only when that pipeline is finished and its pod is gone (the next waiter takes it over then anyway).
- Open hand-offs: `kubectl -n woodpecker get cm -l renovate-rails/handoff=true -L verify_pipeline`; `data.verify_pipeline` names the verify pipeline (`https://ci.viktorbarzin.me/repos/82/pipeline/<n>`). A hand-off older than about an hour with no running verify means the redispatch cron is not running: check `GET /api/repos/82/cron`. Deleting a hand-off drops its verify; the marker has already moved, so nothing verifies those commits again.
- Start a verify by hand: `POST /api/repos/82/pipelines` with `{"branch":"master","variables":{"PIPELINE":"renovate-verify","RAILS_HANDOFF":"renovate-rails-<n>"}}` and the `woodpecker_api_token` from `secret/ci/global`. A bare manual pipeline (no `PIPELINE`) runs the sibling sync pipelines instead.
- The Renovate wrapper's busy guard ignores verify pipelines, so a bump can land while another bump's watch runs; the 20-minute gap after the last Renovate push pipeline stays.
- Unit tests: `bash scripts/renovate-rails.test.sh` (temporary git repos, a fake kubectl and Woodpecker API, no cluster access), `bash scripts/verify/verify.test.sh` for `--alerts-at-end`, `python3 -m pytest scripts/test_tg_lock_timeout.py` for the lock waits, and `bash scripts/run-renovate.test.sh` for the CronJob wrapper (fake `renovate` and Pushgateway, needs `node`).

## Start, stop, run by hand

Unsuspend or suspend: change the `suspended` default in `stacks/renovate/main.tf` and land it. CI applies the stack.

Dry run from the CronJob template (pushes nothing; the `dryrun` instance label keeps it out of the liveness alert):

```sh
kubectl -n renovate create job renovate-dryrun --from=cronjob/renovate --dry-run=client -o json \
  | python3 -c 'import json,sys; j=json.load(sys.stdin); c=j["spec"]["template"]["spec"]["containers"][0]; c["args"]=c["args"]+["--dry-run=full"]; c["env"]=[e for e in c["env"] if e["name"]!="RENOVATE_INSTANCE"]+[{"name":"RENOVATE_INSTANCE","value":"dryrun"}]; print(json.dumps(j))' \
  | kubectl create -f -
kubectl -n renovate logs -f job/renovate-dryrun
kubectl -n renovate delete job renovate-dryrun
```

What a healthy dry run shows: `Processing N branches`, one `DRY-RUN: Would commit files to branch renovate/...` per branch, and no `WARN`/`ERROR` lines. Remove the `dryrun` group from Pushgateway afterwards: `curl -X DELETE http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/renovate/instance/dryrun` (from inside the cluster).

A real run outside the schedule (lands one bump, only when the CronJob is unsuspended): `kubectl -n renovate create job renovate-manual --from=cronjob/renovate`.

## Holding a component

Two ways, both in the repo:

- A version that failed: add one rule to `renovate/ignored-versions.json` (the rails do this on a revert). The next upstream release is tried automatically.

  ```json
  { "matchDatasources": ["helm"], "matchPackageNames": ["traefik"], "matchNewValue": "41.8.0", "enabled": false }
  ```

- A component that waits for a supervised session: a `HELD:` package rule in `renovate.json5` with `enabled: false` and a description saying why. Held today (2026-10-19): Woodpecker (every update; apply from a workstation before the push), osrm-backend majors and minors, and the majors of Nextcloud (on 35.0.1), Forgejo (17.0.0), Technitium (15.6.1), MySQL (26.10.0) and Postgres (18.6). MySQL and Postgres majors go blue-green to a new StatefulSet or CNPG cluster (`docs/runbooks/mysql-major-upgrade.md`, `docs/runbooks/pg-cluster-major-upgrade.md`). The separate hold on `mysql-standalone`'s `mysql:8.4.8` pin went with that StatefulSet on 2026-12-26. `stacks/dbaas` was released on 2026-10-19: the hold (from 2026-10-11) was there because the rails' pre-apply snapshot of its four backup CronJobs ran past `RAILS_SNAPSHOT_TIMEOUT` (1800 s). Since the move to MySQL 26.7 and PG 18 the nightly runs take 401-1020 s each (`backup_duration_seconds`, 2026-10-16 to 2026-10-19), and the repo timeout is now 120 minutes. n8n was released on 2026-10-13: its 2.43.4 migration had failed because the database was already on a 2.x schema (Keel had upgraded it before the 1.80.5 pin was restored) with `user.roleSlug` renamed back to `role` by hand; renaming the column back let 2.43.4 migrate cleanly. The image pins in `prometheus_chart_values.tpl` were released on 2026-10-15: every chart bump already restarts prometheus-server (the pod template carries the `helm.sh/chart` label), so the rails take the head-block gap for those anyway, and a supervised restart can keep the head with `docs/runbooks/prometheus-restart-keep-head.md`. Provider holds: every telmate/proxmox update (on 3.0.2-rc10 since 2026-10-16). The vault provider 5 major was released on 2026-10-16 after a plan of all 161 stacks, the cloudflare provider 5 major the same day after a plan of all 160 stacks and a state move of every Cloudflare object, and the goauthentik provider 2026 major the same day after a plan of its five consumer stacks. `stacks/vault` was released on 2026-10-15, once its plan worked with a pending chart change. Remove the rule to release the component.

Single versions the rails or a person reverted live in `renovate/ignored-versions.json`, one entry per package and version with the reason. Delete an entry to let Renovate offer that version again. The list is empty since 2026-10-13: the three entries from 2026-10-12 (llama-swap v264, reactive-resume v6.0.2, navidrome 0.64.2) were landed by hand once their causes were fixed (a full registry cache disk, a missing `DATABASE_URL`, and the 0.64 artwork worker's memory peak). It was emptied again on 2026-10-15: prometheus 29.37.0 (pipeline #2456) failed only because rules read health `unknown` before their first 60s evaluation, and external-dns 1.23.0 (pipeline #2502) failed closed because technitium became a chart stack without a `verify.sh`. Both checks were fixed and Renovate offers the versions again.

A batch landed with a trailing `[ci skip]` commit is still inside the next pipeline's rails range: the rails verify every Renovate-authored commit between the marker and HEAD, so another session's push can verify, and revert, bumps that were applied by hand. On 2026-10-12 that reverted the Python 3.14 helper bumps of nvidia, llama-cpp and kyverno as collateral of the llama-swap failure; they were re-landed.

A verify that fails for a reason outside the bump still reverts it, and the ignore entry the rails add matches the package name in every stack, not only the one that failed. On 2026-10-13 Kyverno webhook panics from the `inject-ndots` policy failed the kyverno verify twice; the rails reverted that stack's Python bumps and the `python` `3.15-alpine` ignore blocked the bump in every stack naming the image `python`. Read the failing check in the pipeline log before trusting an entry in `renovate/ignored-versions.json`.

gpu-operator chart bumps go through the rails. The driver is on the host since 2026-12-26 (`driver.enabled=false`; `docs/architecture/compute.md`, GPU Passthrough), so a chart bump no longer restarts a driver pod or costs GPU time, and Renovate does not track the driver: its version is pinned in `playbooks/inventory.ini`. Since chart v26.7.3 the default dcgm-exporter (4.7.0-4.9.0) renames its metrics with unit suffixes, so `dcgmExporter.version` in `stacks/nvidia/modules/nvidia/values.yaml` is pinned to 4.6.1-4.8.4 until the alerts, dashboards, `verify.sh` and the HA Sofia GPU sensors move to the new names.

Not managed by Renovate at all: `modules/docker-registry/**` (synced to the registry VM by its own pipeline, outside the rails), `.woodpecker/**` and `ci/Dockerfile` (CI images), the deployed tags of our own images (`viktorbarzin/*`, `ghcr.io/viktorbarzin/*`, `forgejo.viktorbarzin.me/*`), and `:latest` or untagged refs in `.tf`.

First-party Dockerfiles (since 2026-12-08, Viktor; `docs/architecture/automated-upgrades.md`, "First-party Dockerfiles"): the `dockerfile` manager finds every Dockerfile, and two packageRules in `renovate.json5` turn it off except for the files in their `matchFileNames`, the ones a `.github/workflows/build-*.yml` builds on a push to their path. `dockerfile.managerFilePatterns` cannot do this: a manager's patterns add to its defaults. Their FROM lines carry a digest (`pinDigests` for this manager only). The first run pinned all of them in one commit, `images: pin Dockerfile base images to their digests`; later digest bumps are one commit per directory, `<dir>: bump <image> <tag> digest -> <short>`. Digest and patch bumps land like any other; minors and majors open a pull request for Viktor. A commit under `images/`, `cli/` or `ha-addons/` maps to no stack, so the rails log "the commits change no Terragrunt stack" and the GitHub build is the only check. The `Renovate-Dep` trailer of a Dockerfile bump names the new digest, so an ignore entry the rails write for one matches no update and never blocks the tag. A new infra Dockerfile with a build workflow needs a line in that `matchFileNames`. The pin commit has `prPriority` 3000, so it lands before the CVE-ordered queue. `chrome-service-browser` rolls only when a second commit moves its SHA in `stacks/chrome-service/pool.tf` and `files/broker/worker_pod.json`.

Shared-module image pins live in the callers, not in the module default: the anubis tag is pinned in each of its eight stacks, so Renovate bumps one stack per commit. A pin left inside `modules/**` lands in a Tuesday 00:00-03:59 window, and the rails verify every stack that uses the module.

Terraform providers are exact pins in root `terragrunt.hcl`, one `# renovate:` annotation each. Renovate lands at most one a week (Wednesday 00:00-03:59, subject `providers: bump ...`). CI re-applies the 32 platform stacks; the rails do not verify that commit, so a failed apply turns the pipeline red without a revert. Every telmate/proxmox update is held (on 3.0.2-rc10). The vault and cloudflare providers moved to 5.x and goauthentik to 2026.x on 2026-10-16, and their minors and patches go through the rails. `scripts/tg` runs `terragrunt init -upgrade` when a workstation lockfile predates a pin.

## App repos (renovate-apps)

A second CronJob, `renovate/renovate-apps`, updates first-party app repos: `bun.lock` dependencies on the default app stack (app-kit `docs/adr/0001-default-app-stack.md`, "Delivery") and, since 2026-12-08, the Dockerfile FROM lines of every Forgejo repo whose image runs in the cluster. It shares the `renovate-bot` account, the `renovate-env` Secret, the image pin and `run-renovate.sh` with the infra job. Everything else is its own, and the infra job's config, schedule and behaviour are unchanged.

| What | Where |
|---|---|
| Global config, which holds the whole policy (app repos need no `renovate.json`) | `stacks/renovate/files/config-apps.js`, ConfigMap `renovate/renovate-apps` |
| Repo list | `repositories` in that file, 40 repos, processed in order: the five that carried CVE-2026-111497 on 2026-12-08 (trading, broker-sync, job-hunter, stremio-nvenc, insta2spotify), the six app-stack repos (`viktor/tasks` since 2026-10-16; alexa-assistant, datenight, trip-reel and cloud since 2026-11-14; wealth since 2026-11-24), every other image repo (2026-12-08), and chesscom-streak and tv last |
| Schedule and kill switch | `variable "apps_schedule"` (`47 */6 * * *`, 30 minutes after the infra job) and `variable "apps_suspended"` in `stacks/renovate/main.tf` |
| Cache (repo clones, lookups, the OSV database, the Bun binary) | PVC `renovate/renovate-apps-cache`, 5Gi with autoresize to 20Gi, no backup |
| Metrics | Pushgateway `job="renovate"`, `instance="apps"`; no alert reads it yet |

Policy, from ADR-0001:

- The Bun manager runs on a `package.json` with a sibling `bun.lock`. The `github-actions` manager is on only for the Bun runtime pin (below); a packageRule disables everything else it finds. The `dockerfile` manager reads every FROM line (since 2026-12-08) with `pinDigests`: a repo's first run pins them all in one `Pin Dependencies` commit, and later digest and patch bumps land. Minors and majors of a base image open a pull request for Viktor, because nothing verifies or reverts an app deploy. `oven/bun` stays in the Bun runtime group and lands with it. Other ecosystems in an app repo are left alone, such as the legacy npm frontend and Python backend in `viktor/tasks` before its cutover.
- Bun comes from `binarySource: "install"`: containerbase installs the version the app pins in `"packageManager": "bun@x.y.z"` into the cache PVC. The 2.6 GB `-full` image would carry whatever Bun its tag ships, not the app's pin.
- npm releases wait 3 days (`minimumReleaseAge`), except `@viktorbarzin/*`. This matches the app's `bunfig.toml` `install.minimumReleaseAge`.
- `@viktorbarzin/*` versions are looked up on Forgejo's npm registry (`https://forgejo.viktorbarzin.me/api/packages/viktor/npm/`), where the apps install them from since 2026-11-12 (app-kit ADR-0003). npmjs.org only carries a mirror.
- Updates land straight on master (`automergeType: branch`, `ignoreTests: true`), majors included. A failed `bun.lock` update blocks the automerge and leaves the branch with an artifact error. Each landed commit starts the app's normal build and deploy.
- Nothing else waits for review (Viktor, 2026-10-18). Until then TanStack Start and Router and the Bun pin were pull requests for a person, and `viktor/tasks` PR #8 was one of them.
- `@tanstack/*start*` and `@tanstack/*router*` are pinned to exact versions and grouped into one branch, `renovate/tanstack-start-router`, which lands like any other. Start ships breaking changes in minor and patch releases; the app's CI runs lint, typecheck, unit and e2e tests before its deploy job, so a breaking bump stops there and the running version stays up. A red build on master after a TanStack bump is the signal to fix or revert it.
- The Bun runtime moves as one commit, `renovate/bun-runtime`: the `packageManager` / `engines` pin, the `oven/bun` tags in the Dockerfile and `bun-version` for `oven-sh/setup-bun` in the GitHub workflow. The whole group waits 3 days so a Docker tag cannot land ahead of its npm release. The devvm playbook's Bun pin is not in the app repo and still moves by hand.
- `osvVulnerabilityAlerts: true`. Security updates skip Renovate's 3-day wait, but the app's own `bunfig.toml` wait still applies to `bun install`. A fix younger than 3 days therefore fails the lock update and does not land. ADR-0001 takes urgent fixes through a `minimumReleaseAgeExcludes` entry and a manual bump.
- Run limit: `prCommitsPerRunLimit: 10` across all app repos (6 until 2026-12-08). Each landed bump is 2 pushes and each pull request 1.
- The wrapper's infra-only checks are off for this job: there is no `WOODPECKER_REPO_ID`, so no infra pipeline guard, and `RAILS_HOLD_COOLDOWN=0`. The etcd calm gate still applies.

Adding an app repo:

Every new image repo is added, for its Dockerfile, whether or not it is on the app stack.

1. On Forgejo, add `renovate-bot` as a write collaborator (`PUT /api/v1/repos/viktor/<repo>/collaborators/renovate-bot` with `{"permission":"write"}`; read access is not enough), and enable pull requests with fast-forward-only merges allowed. Renovate aborts a repo without push access (`REPOSITORY_ACCESS_FORBIDDEN`) or with pull requests disabled (`REPOSITORY_BLOCKED`). These settings are made through the Forgejo API outside Terraform, the same way as for `viktor/infra`.
2. Add the repo to `repositories` in `config-apps.js`, with `baseBranchPatterns` if Forgejo's default branch is not the one that builds.

A run with 40 repos can take longer than the 6-repo runs did; the Job's `active_deadline_seconds` is 3000.

Run by hand: `kubectl -n renovate create job renovate-apps-manual --from=cronjob/renovate-apps`, then `kubectl -n renovate logs -f job/renovate-apps-manual`. For a dry run, use the infra recipe above with `cronjob/renovate-apps`. A healthy run logs `Repository started` and `Repository finished` for each repo, with no `WARN` or `ERROR` lines.

## Cloud App repos (renovate-cloud-apps)

A third CronJob, `renovate/renovate-cloud-apps`, updates the App repos of Cloud's Users (Cloud backlog B13, Viktor's decision V13: merge every update, majors too). Users enrol their own repos, so it runs as its own Forgejo account and shares only the image and `run-renovate.sh` with the other two jobs.

| What | Where |
|---|---|
| Global config, the whole policy | `stacks/renovate/files/config-cloud-apps.js`, ConfigMap `renovate/renovate-cloud-apps` |
| Account | Forgejo `cloud-renovate`, restricted: it sees only repos it is a collaborator of. Not on `viktor/infra` or any non-Cloud repo. Made by an Operator (`docs/runbooks/cloud.md`, "Renovate on App repos") |
| Token | Vault `secret/renovate-cloud`, property `forgejo_token` (`write:repository`, `read:user`, `write:issue`, `read:organization`), Secret `renovate/renovate-cloud-env`, which holds that token only. No GitHub or Docker Hub token |
| Which repos | autodiscover by the Forgejo topic `cloud-app`, among repos where `cloud-renovate` is a collaborator; every `viktor/*` repo is filtered out too (`autodiscoverFilter`) |
| Managers | `bun`, `npm`, `dockerfile` (the template's), forced (`force.enabledManagers`), so a repo's `renovate.json` cannot turn on another manager; install scripts off, no post-upgrade commands, no plugins |
| Schedule and kill switch | `variable "cloud_apps_schedule"` (`7 */2 * * *`) and `variable "cloud_apps_suspended"` (default `false` since 2026-11-17; `true` stops the job) in `stacks/renovate/main.tf` |
| Cache | PVC `renovate/renovate-cloud-apps-cache`, 5Gi with autoresize to 20Gi, no backup |
| Metrics and alert | Pushgateway `job="renovate"`, `instance="cloud-apps"`; `RenovateCloudAppsNotSucceeding` after 7 hours without a success, quiet while suspended |

Policy:

- One pull request per repo a week, branch `renovate/all`, with every update grouped, majors included. Renovate creates and updates branches only in its window, Monday 00:00 to 05:59 UTC; the CronJob runs three times in it, and the other runs merge.
- Renovate merges the pull request itself (`automergeType: pr`, `platformAutomerge: false`) only when the branch status is green: every commit status of the head commit is success. Cloud's `cloud/build` is one of them. Cloud builds each `renovate/*` commit as a check build that never deploys and posts pending, then success or failure, so a failed check build is never merged. A commit with no status at all reads as pending, so nothing merges before some status exists. Renovate cannot require one named status: in a repo with other CI, that CI's statuses count too, and if it succeeds while Cloud posts nothing (builds off, no status token), Renovate merges without a Cloud build. The merge is then gated only by its own Deploy, which goes live only past its health check. `ignoreTests` and `internalChecksAsSuccess` stay false. Forgejo's own "merge when checks succeed" is off on purpose: with no required status checks on the branch it merges at once.
- Renovate's merge call names no head commit (Renovate 44.240.0, gitea `mergePr` sends only `Do`). A push to `renovate/all` between Renovate's status check and its merge would merge a commit nobody checked; only `cloud-renovate` pushes that branch.
- `force` holds the merge rules and the grouping against a repo's own `renovate.json`. A User can still hold a package back with `ignoreDeps`, or turn Renovate off in the repo with `"enabled": false`.
- npm releases wait 3 days, except `@viktorbarzin/*`, which come from Forgejo's npm registry. The restricted account may read them: Forgejo gives any signed-in user Read on a public user's packages (`services/packages/perm.go`, `DeterminePackageAccessMode`), and `viktor` is public; the registry answers anonymous reads too. First live run: check its log for `@viktorbarzin/` lookups without a 401 or 404. If they fail, add a hostRule for `forgejo.viktorbarzin.me` with `matchHost` on `/api/packages/` and no token, so those reads go anonymous. `rebaseWhen: conflicted`: a stale but mergeable branch merges without a rebase; the merge's own Deploy is the gate after it.

Limits:

- `prCommitsPerRunLimit: 20` pushes per run across all repos, so about 20 repos get their weekly branch per run and about 60 in the Monday window; the rest wait a week. A run ends at the Job's 25-minute deadline (`active_deadline_seconds`), and repos it did not reach wait for the next run. Past about 60 enrolled repos, raise the limit or widen the window.
- Docker Hub lookups (the `oven/bun` base image) are anonymous: the home address shares 100 manifest reads an hour with every anonymous client. The lookup cache keeps this to a few reads per run. Add a Docker Hub hostRule only with a pull token made for this job, in its own Secret.
- No github.com token, so no release notes in the pull requests.

User-to-User risk: one account writes every enrolled repo. A User's repo config cannot read its token (scripts and commands are off), but anyone who got the token, or code running in the pod through a package manager flaw, could push to every enrolled User's repo. It cannot reach `viktor/*` or any repo whose owner did not enrol it.

Repos come and go without a change here: `cloud new` (unless `--no-renovate`) and `cloud renovate enable <project> <app>` add the topic, `cloud-renovate` and Cloud's status account (`cloud-bot`) as Write collaborators with the User's own Forgejo token. `cloud renovate disable` removes the topic and `cloud-renovate`, and removes `cloud-bot` from a public repo; on a private repo `cloud-bot` stays as Read, which Cloud needs to build it. Cloud's side is in `docs/runbooks/cloud.md`, "Renovate on App repos".

Run by hand: `kubectl -n renovate create job renovate-cloud-apps-manual --from=cronjob/renovate-cloud-apps`, then `kubectl -n renovate logs -f job/renovate-cloud-apps-manual`. `Autodiscovered repositories` lists what it found.

## Alert

`RenovateNotSucceeding` fires when `instance="infra"` has not pushed a success timestamp for 13 hours (six 2-hourly runs, so a night of runs skipped by the calm gate during the backup window stays quiet; it was 2 hours while the CronJob ran every 10 minutes), unless the CronJob is suspended or was suspended at any point in the last 13 hours (`max_over_time(kube_cronjob_spec_suspend[13h])`), so a resumed CronJob gets one full window before the alert can fire. Check, in order:

1. `renovate_last_run_exit_code{job="renovate",instance="infra"}`: 75 means every recent run was skipped by a gate (Woodpecker busy, gap between bumps, calm gate, rails hold); 1 means Renovate exited non-zero (it logged an ERROR) or a repository aborted with `external-host-error` (the Job log names the host).
2. `kubectl -n renovate get jobs` and `kubectl -n renovate logs job/<latest>`.
3. A token problem shows as HTTP 401 against `forgejo.viktorbarzin.me`. Mint a new PAT for `renovate-bot` (scopes `write:repository`, `read:user`, `write:issue`, `read:organization`) and write it to `secret/renovate` `forgejo_token`; ESO refreshes the Secret within an hour.

## Bot account

Created through the Forgejo admin API on 2026-10-10, outside Terraform (the `infra-agent` bot is managed the same way):

- user `renovate-bot` (id 8), full name "Renovate", email `renovate-bot@viktorbarzin.me`, private visibility
- write collaborator on `viktor/infra`
- on the `master` branch protection push whitelist, next to `ebarzin`, `infra-agent`, `viktor`
- PAT `renovate-infra` with `write:repository`, `read:user`, `write:issue`, `read:organization`; the token and the account password are in `secret/renovate`

## When a fast-forward loses a race

If another push lands on master while Renovate is running, its fast-forward is rejected ("rejected (fetch first)") and Renovate opens a pull request for that branch instead. On later runs it rebases the branch and merges the PR through the Forgejo API. That needs `renovate-bot` on master's merge whitelist (added 2026-10-11 after PR #113 sat unmergeable and every run spent its one-commit budget rebasing it). If a Renovate PR is ever stuck again, merge it with the fast-forward-only style so master stays linear and the rails still see a renovate-bot commit.

## Known limits

- Docker Hub: about 240 Docker lookups per run. Renovate authenticates as the registry cache's Docker Hub account (`secret/registry-cache`, `DOCKERHUB_USERNAME`/`DOCKERHUB_TOKEN` in the `renovate-env` ExternalSecret), because anonymous manifest reads share the home IP's 100 per hour: two cold-cache dry runs used that up on 2026-10-11 and the second aborted with 429. The cache PVC keeps repeat lookups down. Requests to Docker Hub are capped at 2 at a time and 5 per second (`config.js` hostRule): an image used in several stacks is looked up once per stack, and the parallel token requests got 429 "too many failed login attempts" for `library/nginx` and `actualbudget/actual-server` even with valid credentials.
- Renovate bumps its own image at most once a week (Mondays 00:00-03:59 UTC).
- The Woodpecker guard keeps Renovate from cancelling other pipelines. A human or agent push can still cancel a Renovate pipeline; the next pipeline then verifies that bump (see "Rails").
- The infra repo's Woodpecker timeout is 120 minutes (raised from 60 on 2026-10-19 through the Woodpecker API, `PATCH /api/repos/82` with `{"timeout": 120}`). A rails run takes the gate wait (up to 10 minutes), the snapshot, the baseline (seconds), the apply and the verify (about 10 minutes for most stacks, 28 for `dbaas`, up to an hour for `descheduler`). A bump to `descheduler` can still run past it; the next pipeline then verifies it again from the marker. The four `dbaas` backup Jobs start together and share the Proxmox HDD, so a `dbaas` snapshot can take longer than the nightly runs, which are staggered.
- Pins under `modules/` and in `.woodpecker/*.yml` are outside Renovate (see "Holding a component").
