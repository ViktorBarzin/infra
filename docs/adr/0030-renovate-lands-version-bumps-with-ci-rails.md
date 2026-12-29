# ADR-0030: Renovate lands version bumps straight to master, with safety rails in CI and no agent

- Status: accepted
- Date: 2026-10-09
- Related: `docs/plans/2026-10-09-software-currency-design.md` (full design), `docs/architecture/automated-upgrades.md`, `docs/plans/2026-04-20-infra-audit-design.md` (finding F03)

## Context

On 2026-10-08 Muse flagged CVE-2026-88879 in Traefik. Traefik was on v3.7.1 while v3.7.14 existed, and the upgrade was done by hand the next day. Viktor asked whether our upgrade posture is enough, and said he wants the cluster always on the latest software.

What we found on 2026-10-09:

- Keel updates app images, mostly on `policy: patch`. Helm charts pinned in Terraform `helm_release` resources, which include Traefik, Vault, Prometheus and the cluster operators, had no automatic detection. 7 of the 28 had no version pin.
- The DIUN → n8n → service-upgrade-agent pipeline was meant to cover this. Its n8n filter keeps `status=update` (a new digest on an existing tag) and drops `status=new` (a new tag), so it never received a version bump. Its last upgrade commit was 2026-04-19.
- Vault was on 1.18.1 with about 25 Community CVE fixes missing, and Prometheus on v2.48.1 (December 2023). Both are reachable from the internet.

## Decision

1. **Renovate is the detector for every third-party version**: all `helm_release` versions, every third-party image pin in Terraform and Helm values (including the ~230 apps Keel used to manage), and the base images and dependencies of our own image repos that opt in with `renovate.json`.
2. **Renovate commits straight to master. There are no PRs and no agent in the loop.** It runs every 30 minutes (every 10 minutes from 2026-10-11 to clear the backlog, every 6 hours since 2026-10-15; it skips while an infra pipeline runs) and lands at most one bump per run, one commit per chart or pin, because Woodpecker cancels a running pipeline when the next push arrives.
3. **Majors and the cluster operators land unattended.** Intermediate versions are stepped only where upstream requires it (Vault, Authentik, CNPG, Calico), through Renovate package rules.
4. **Safety rails live in the existing Woodpecker pipeline**, for commits authored by the Renovate bot: the shared upgrade-gate alert allowlist, a snapshot for stateful stacks, the apply, a health check, and on failure a `git revert` that also adds that exact version to Renovate's ignore list, plus a Slack page. There is no automatic data restore.
5. **Keel is retired** (revised the same day; the first version of this ADR moved Keel to `policy: major`). Viktor preferred Renovate because it matches the GitOps pattern: every version lives in git and changes through a commit. All app tags move into Terraform at their live versions in one change, with Keel scaled to 0 first.
6. **The DIUN → n8n → agent pipeline is retired**, along with the service-upgrade agent files.
7. **Trivy Operator provides the CVE signal.** It alerts on fixable Critical/High findings on internet-reachable workloads and on secrets found in images. Everything else goes to a weekly section of `alert-digest`. Findings do not trigger upgrades directly, since Renovate (every 30 minutes) already picks up fixed versions.
8. **A Renovate liveness alert** fires when no run has succeeded for 2 hours. There is no separate versions-behind metric.
9. **Every automated upgrade must pass its component's checks before it counts as landed** (added the same day, after Viktor asked to "make sure each chart works after the upgrades, especially the db and gpu ones"). Each Renovate-owned component has a `verify` script, run as a Kubernetes Job; one without a script does not auto-land. Databases must show a healthy cluster, a successful write/read probe with their extensions, healthy dependent apps and a successful post-upgrade backup. The GPU stack must keep 100 GPU slots, run a CUDA test pod, answer one real inference on each GPU workload and keep DCGM metrics flowing. Apps get the generic check plus their own script where one exists, and go through the same rails, including revert on failure.
10. **Database engines upgrade too, majors included**, in place after a dump and with no restore test first. MySQL tracks the latest innovation release. Immich's Postgres follows the tag in Immich's own release compose. The GPU node's kernel stays held; everything above it upgrades.
11. **CI gets Vault-admin rights** so Vault chart bumps apply through the same pipeline instead of being skipped.

## Alternatives considered

- **An agent lands each bump** (Renovate pushes a branch; the upgrade agent reads the changelog, snapshots, merges, verifies and bisects). Viktor preferred fewer moving parts. The parts of that flow that matter most (gate, snapshot, verify, revert) move into CI instead.
- **Pure Renovate automerge with CI apply as the only gate.** Rejected because it gives no pre-upgrade snapshot for Vault or databases and no revert on a failed rollout.
- **Fix DIUN as the trigger.** DIUN watches images only, so chart versions would still need a separate watcher.
- **Keep Keel for apps on `policy: major`**, with a watcher that checks each rollout. Chosen first, then replaced: Keel changes the live cluster outside git, so its changes skip the snapshot, verify and revert steps, and Terraform needs `ignore_changes` markers to tolerate it.

## Consequences

- Version drift on the Helm-managed layer stops depending on someone noticing. The first runs clear a backlog of about 20 components over roughly 3 days.
- A failed bump costs one revert commit and one Slack page, and the next upstream release is tried automatically.
- Unattended majors can include CRD or schema migrations that `git revert` cannot undo. Recovery from those is the pre-upgrade snapshot, restored by hand. Viktor accepted this.
- Amended 2026-10-14: when the previous version does not run after a revert (it cannot read the migrated state), the rails roll the bump forward again and page instead of leaving the stack down; and a bump is reverted only for checks that passed before it. See `docs/runbooks/renovate.md`, "Rails".
- Nextcloud steps one major at a time through Renovate, which its upgrader requires.
- The first backlog (about 20 charts plus apps behind on minor or major) takes about 4 days at up to 48 bumps a day.
- A failed database major has no automatic way back; recovery is a manual restore from the pre-upgrade dump, which is not restore-tested first. MySQL innovation releases cannot be downgraded.
- A compromised CI job could change Vault's mounts and policies.
- Several checks need groundwork first: the GPU time-slicing config has to move to the right Helm key (a chart upgrade would otherwise likely drop GPU slots from 100 to 1), and MySQL, pg-cluster and ClickHouse need the metrics and backups the checks and snapshots read.
- Renovate needs a Forgejo bot account allowed to push to master, and its commits carry the audit trail (what changed and why) like any other commit.

## Amendment 2026-12-26: the verify runs in its own pipeline

Decision 4 put the rails in the existing push pipeline. Its 600 s post-apply alert watch made that pipeline the long tail of infra CI: in the 30 days to 2026-12-26, 344 of the 411 repo-82 pipelines over 8 minutes contained it, and about 39 human pipelines cancelled a Renovate pipeline and then ran its watch themselves, about 11 minutes each.

Viktor decided, after a grilling session and two challenger reviews of a first split:

1. The push pipeline keeps detection, `prepare` (gate, snapshot, baseline) and the apply, pushes its state, and only after a successful state push hands the verify off. The verify pipeline checks out exactly the commit the push pipeline pushed, so it never runs on a master that lacks the Tier-0 `state(<stack>)` commit.
2. The hand-off is one ConfigMap per push pipeline, `woodpecker/renovate-rails-<n>`, holding every workspace file the verdict reads (the baseline among them); never the marker ConfigMap. The verify pipeline deletes it after its verdict. The marker moves at dispatch.
3. One manual-event verify pipeline per hand-off (`.woodpecker/renovate-verify.yml`); pushes do not cancel manual pipelines.
4. The next push pipeline and an hourly cron start a verify pipeline for any hand-off without a running one. Dispatch is idempotent: the hand-off records its verify pipeline, and a claim by atomic JSON patch lets only one pipeline proceed.
5. Revert commits are pushed with the CI skip marker on the head; the verify pipeline applies the reverted tree itself, and the next push pipeline's range (from the previous push pipeline's commit) includes them, so a failed rollback apply is retried then.
6. Both CI writers to master fetch, rebase and push, with 3 retries.
7. In CI, `scripts/tg` waits up to 10 minutes on both lock tiers; a stack still locked fails the step instead of a green skip. A locked bump is held.
8. When another apply touches a namespace of a bump's stack during its watch, the alert window restarts from that apply, and the bump fails on any alert that became active after its own apply and still fires at the verdict.
9. The Renovate wrapper's busy guard ignores verify pipelines; the 20-minute gap after the last Renovate push pipeline stays.
10. Verify pipelines run on any agent. InfraCIRed keeps reading push pipelines only; a reverted bump turns the verify pipeline red, with the same Slack message and `broken` issue.

A review of the build added one rule: a verify pipeline applies beside push pipelines, so a ConfigMap lock (`woodpecker/infra-apply-lock`) keeps a push pipeline's apply-to-state-push and a verify's revert-to-push apart, a push pipeline holding it rebases onto the newest master first, and a verify pushes its revert before the rollback apply.

The verify pipelines and the redispatch cron run on Woodpecker repo 1 (the GitHub registration of this repo), because the CI token belongs to the GitHub-forge Woodpecker user and cannot start pipelines on repo 82. The diff base of a push pipeline comes from the previous push pipeline, not `CI_PREV_COMMIT_SHA`: Woodpecker sets that from the previous pipeline of any event, so any manual or cron pipeline on repo 82 would move it. Details: `docs/runbooks/renovate.md`, "Rails".

## Amendment 2026-12-27: the rails run in the Scheduled run (ADR-0064)

An infra push starts no pipeline since ADR-0064. The rails' prepare, apply, state push and hand-off run in the hourly Scheduled run or a Run now instead of a push pipeline; the verify pipeline and the lock are unchanged. The separate hourly redispatch cron was retired on 2026-12-28: each Scheduled run's hand-off already redispatches every open hand-off and now reports the hand-off metrics. What changes in the decisions above:

- Point 5: the next apply run's range starts at the last good apply (`woodpecker/infra-last-applied`), not at the previous push pipeline's commit, so it still includes a revert.
- Point 9: the Renovate wrapper no longer reads pipelines. It waits until the rails marker (`woodpecker/renovate-rails`, `last_handled`) covers its last commit, and runs at :47, so one bump lands per hour.
- Point 10: InfraCIRed reads the Scheduled runs (cron `ci-scheduled` on repo 1) and the age of the oldest pending stack, not push pipelines.
- The lock rule: an apply run takes the lock before it checks out master, so it no longer rebases onto the newest master; `scripts/ci-run newer` skips a stack master changed after the checkout, and the next run applies it.

## Amendment 2026-12-29: Renovate runs every 3 hours

Viktor chose to cut the R730's SAS disk reads. Each Renovate run starts a new pod, which reads about 62k blocks of the `renovate-cache` volume with a cold page cache: 12.5 reads/s at hourly (`docs/research/2026-12-29-r730-host-io/sas.md`). The CronJob now runs at `47 */3 * * *`. Point 9 of the 2026-12-27 amendment still holds per run: a run waits for the rails marker and lands at most one bump. The ceiling falls from 24 to 8 bumps a day; 1 to 9 landed a day from 2026-12-22 to 2026-12-29.
