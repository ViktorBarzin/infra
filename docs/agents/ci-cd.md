# CI/CD architecture

Moved verbatim from the repo's agent instruction files (`AGENTS.md`, `.claude/CLAUDE.md`) on 2026-09-22, when the two merged into one root `AGENTS.md`. Related as-built docs: `docs/architecture/ci-cd.md`.

## CI/CD Architecture — GHA Builds → ghcr + Woodpecker Deploy

**Doctrine (ADR-0002, fleet-wide as of 2026-06-13): ALL image builds + CI
compute run OFF-infra.** Every owned image is built/linted/tested on GitHub
Actions (public repos: free; private: 2000 free min/mo) and pushed to
`ghcr.io/viktorbarzin/<name>`. The one in-cluster exception is the fallback
runner for private repos once GitHub's free minutes run out
(`viktor/gha-runner`'s `.woodpecker/gha-runner.yml` on the builder agent, with a shared `buildkitd`
in namespace `woodpecker`; ADR-0002 amendment of 2026-11-26). Otherwise
Woodpecker is **deploy-only** (plus infra applies + maintenance crons). Canonical CI/CD reference:
`docs/architecture/ci-cd.md`; decision: `docs/adr/0002-all-image-builds-off-infra-gha-ghcr.md`.
**Watch what you trigger**: after a push that fires a build chain, follow it to
completion (GHA run → Woodpecker deploy → `rollout status`) and fix failures;
verify via live state, not the checkmark.

**The fleet pattern (every owned app):** Forgejo `viktor/<repo>` (canonical)
push-mirrors (`sync_on_commit`) → GitHub `ViktorBarzin/<repo>`, and Forgejo's
system webhook tells the ci-route service (`stacks/ci-route`,
`docs/runbooks/ci-route.md`) → once the mirror has the commit it dispatches GHA
`.github/workflows/build.yml` (committed on Forgejo, mirrors over; no `on.push`,
only `workflow_dispatch` with input `runner`) on GitHub's runners, or on
one-shot homelab runners when the private minutes are used up
(`docs/architecture/ci-cd.md`, "ci-route"). Only repos listed in
`stacks/ci-route/repos.txt` build: a new repo joins with one line there. A
listed repo builds `build.yml` on each push to its default branch; anything
else (another workflow, tags, path filters, other branches) goes in the
repo's `.ci-route.yml`, never in an `on.push`. On a
homelab runner the work folder and Docker-in-Docker's data sit in memory
emptyDirs that a Kyverno policy adds (`stacks/woodpecker/gha_runner_scratch.tf`,
4Gi each), so a step name change in `viktor/gha-runner`'s `.woodpecker/gha-runner.yml` (`run-jobs`,
`docker`) must change that policy too. Feature
branches mirror but build/deploy nothing unless `.ci-route.yml` names them,
the safety valve. The `build` job: lint/test → the shared release step
`ViktorBarzin/actions/release@<version>` (Forgejo `viktor/actions`) cuts the
next `vX.Y.Z` tag on master, at least a patch per build, and pushes it to
CANONICAL Forgejo (GHA secret `FORGEJO_GIT_TOKEN` = write:repository PAT; a job
`concurrency` group per repo keeps two builds from taking one version) →
`buildx` `linux/amd64` `provenance:false` (single-manifest, dodges the
orphaned-index-children class) → push `ghcr.io/viktorbarzin/<name>:<X.Y.Z>` +
`:<sha8>` (+ `:latest` in some repos) → `delete-package-versions` keep-10.
Build args that record the commit (`SERVICE_VERSION`, `APP_VERSION`) stay the
commit id: the error fixer matches releases against commits. Branch builds
release nothing and keep the `:<sha8>` tag. The deploy trigger (the build
job's last step since 2026-09-24; a separate `deploy` job in older repos) POSTs
`ci.viktorbarzin.me/api/repos/<id>/pipelines` (the GitHub-mirror's Woodpecker
registration, github-forge; GHA secret `WOODPECKER_TOKEN`) with `IMAGE_TAG` +
`IMAGE_NAME` (the `X.Y.Z` version on master) → `.woodpecker/deploy.yml` (event:**manual** ONLY, so the raw
Forgejo→GitHub mirror pushes don't fire a tag-less deploy) runs `kubectl set
image deployment/<app> …` in-cluster as the repo's own ServiceAccount
(`ci-deploy-<namespace>`, set by a Kyverno MutatingPolicy from the pod's
`woodpecker-ci.org/repo-id` label; map in `stacks/woodpecker/repo-accounts.tf`,
no kubeconfig). **A new deploying repo must be added to `ci_deploy_repos`**, or
its step runs as `default`, which has no rights. Deployment image is `ignore_changes` (`# CI_SETS_IMAGE`) so the version
sticks vs `terragrunt apply`. The same deploy sets the new tag on every CronJob
that runs the image (`kubectl set image cronjob/<name> ...`, after the
Deployments roll out), and the CronJob image is `CI_SETS_IMAGE` too, so it
runs a pinned image that Kyverno gives `IfNotPresent` and each node pulls once.
Before 2026-12-29 CronJobs tracked `:latest` + `imagePullPolicy: Always` and
pulled at every start. A CronJob in another stack's namespace that runs an
app image (`ci-pipeline-health`, `k8s-upgrade`, `wealthfolio`) gets a Role
for that app's account in `ci_deploy_foreign_cronjobs`
(`stacks/woodpecker/repo-accounts.tf`); a Deployment there
(`claude-breakglass`, which runs claude-agent-service's image) gets one in
`ci_deploy_foreign_deployments`. `offinfra-onboard --cronjob
"<cronjob>=<container>"` renders the CronJob line. (Keel was a redundant net here until it was retired on
2026-10-11.) Apps without a Woodpecker repo of their own (the infra-built
k8s-portal, excalidraw and pages-publish, plus trading-bot) trigger the shared `.woodpecker/first-party-deploy.yml`
on Woodpecker repo 1 instead, with `PIPELINE=first-party-deploy`, `APP` and
`IMAGE_TAG`. While a Maintenance window is open, or its marker cannot be read,
`scripts/maintenance-gate.py` makes that pipeline refuse every deploy and
`scripts/tg` refuse every stack, so CI applies and drift detection fail too
(ADR-0055, `docs/architecture/ci-cd.md`). **Never** `set image`/`rollout restart` operator-managed
StatefulSets (memory id=740). Onboarding tool: `scripts/offinfra-onboard` +
`scripts/offinfra-templates/`; mirror + workflow commits via the Forgejo API over
the internal Traefik LB (`curl --resolve forgejo.viktorbarzin.me:443:10.0.20.203`).
Reference impls: tripit (the original pilot), tv (then f1-stream), job-hunter, tuya_bridge.

**Migrated apps (issues #13–#27):** tv (then f1-stream), job-hunter, tuya_bridge,
beadboard, nextcloud-todos, claude-agent-service, **claude-memory-mcp** (GHA →
ghcr, NOT DockerHub), kms-website, Freedify, instagram-poster, payslip-ingest,
broker-sync (image `wealthfolio-sync`), fire-planner (retired 2026-11-26), recruiter-responder,
x402-gateway — plus tripit. Earlier public-repo apps already on GHA (Website,
apple-health-data, audiblez-web, plotting-book, insta2spotify,
audiobook-search) now also land on ghcr.
- **PUBLIC ghcr packages:** beadboard, nextcloud-todos, claude-agent-service,
  claude-memory-mcp, kms-website, freedify, tuya_bridge, x402-gateway,
  android-emulator, immich-rate, immich-memories (fork, built by hand), loop.
- **PRIVATE ghcr:** tv, tv-android, tv-tracker, job-hunter, instagram-poster, payslip-ingest,
  wealthfolio-sync, recruiter-responder, tripit, infra-cli,
  infra-ci, k8s-portal, excalidraw-library, chesscom-streak, cloud, cloud-reconciler. Pulled via the Kyverno-synced `ghcr-credentials` allowlist
  (`stacks/kyverno/modules/kyverno/ghcr-credentials.tf`; NOT cluster-wide; cred
  = Vault `secret/viktor/ghcr_pull_token`, a dedicated classic PAT scoped to
  `read:packages` (UI-minted 2026-06-15; no longer the admin `github_pat`
  alias). GitHub has no token-mint API, so rotation is manual: re-mint →
  `vault kv patch secret/viktor ghcr_pull_token=…`. The ExternalSecret
  `kyverno/ghcr-credentials` picks it up within its 1h refresh (no apply;
  annotate it `force-sync=$(date +%s)` to sync now), and Kyverno re-syncs the
  allowlist. `registry-credentials` (Vault `secret/viktor/forgejo_pull_token`)
  and the `tts` copy of `ghcr-credentials` (`github_pat`) work the same way).

**Infra-owned images (issues #29/#30)** build on GHA workflows IN the infra
repo's own `.github/workflows/` (added to the GitHub lineage via PR; the
github↔forgejo divergence was deliberately NOT reconciled):
`build-android-emulator.yml` → public ghcr;
`build-cli.yml` → DockerHub `viktorbarzin/infra` (kept) + `ghcr.io/viktorbarzin/infra-cli`;
`build-infra-ci.yml` → `ghcr.io/viktorbarzin/infra-ci`; `build-k8s-portal.yml` →
PRIVATE `ghcr.io/viktorbarzin/k8s-portal` (deployed by `.woodpecker/first-party-deploy.yml`; the LAST in-cluster
Woodpecker build, migrated 2026-06-13 — completes "no local builds"); `build-excalidraw.yml` →
PRIVATE `ghcr.io/viktorbarzin/excalidraw-library` (deployed by `.woodpecker/first-party-deploy.yml`; replaced
manual DockerHub pushes 2026-07-02 — DockerHub `:v4` frozen as rollback). **infra-ci**
is the image the `.woodpecker/default.yml` apply step + `drift-detection.yml` run
in (proven by pipelines 165/166). chatterbox-tts is already built by tripit's GHA → ghcr.
The Woodpecker `build-ci-image.yml` + `build-cli.yml` pipelines were REMOVED;
infra-ci break-glass is a manual `.woodpecker/breakglass-infra-ci.yml` (ghcr
pull-and-save to the registry VM).

**Forgejo container registry: FROZEN + emptied** (issue #32 wiped all `viktor/*`
container packages). Break-glass-only now; nothing pushes. `forgejo-cleanup`
stays DRY_RUN. Pull-through caches on `10.0.20.10` are unchanged. Runbook:
`docs/runbooks/forgejo-registry-breakglass.md`.

**Verify scripts do not trigger applies** (2026-10-10): `default.yml` drops
`stacks/<stack>/verify.sh` from the changed-file list before picking stacks to
apply, because only `scripts/verify/run` reads those files. A commit that only
edits verify scripts applies nothing. The runner itself runs in the infra-ci
image with `KUBECONFIG=$PWD/config` (checked 2026-10-10).

**Renovate rails** (2026-10-10; verify split out 2026-12-26): `default.yml`
calls `scripts/renovate-rails` in its apply step: `prepare` after stack
detection (gate, backup snapshot, baseline), `settle` after the apply loops,
`push` (the state push), then `handoff`: one ConfigMap
`woodpecker/renovate-rails-<pipeline>` pinned to the pushed commit, and a
manual-event pipeline `.woodpecker/renovate-verify.yml` that verifies each
stack and on failure reverts (ignore entry, rollback apply, Slack, `broken`
issue). The hand-off of every later run restarts a verify that ended before
its verdict. It acts only on renovate-bot commits not yet handed off, tracked by
the ConfigMap `woodpecker/renovate-rails`; other commits are unaffected. A
failed apply of a stack the rails own does not fail the step, since the verify
pipeline reverts it. Apply runs and verify reverts take the ConfigMap lock
`woodpecker/infra-apply-lock`, so they never apply at once. Every CI push to
master ends in a commit with the CI skip marker.

**An infra push starts nothing** (ADR-0064, 2026-12-27). The hourly Scheduled
run (cron `ci-scheduled`, :00, repo 1) applies the stacks changed since the
last good apply (ConfigMap `woodpecker/infra-last-applied`,
`scripts/ci-apply-marker`) plus the stacks still pending there; a Run now
(`homelab ci run`, `homelab work land --now`, the fixer, emo's "Run pipeline"
button on repo 82) does the same at once. `homelab ci status|watch` in infra
read that marker. A killed run loses nothing (`docs/architecture/ci-cd.md`,
"Which stacks a run applies", "Scheduled runs and Run now"). Renovate runs every 3 hours
and waits until the rails handled its last bump, so at most one bump lands per run. Runbook: `docs/runbooks/renovate.md` ("Rails").

**Woodpecker now runs only:** per-app `deploy.yml` (manual, `kubectl set
image`), `default.yml` (terragrunt apply), `renew-tls.yml` (certbot),
maintenance crons (drift-detection, provision-user), the
jobs a Scheduled run starts when their files changed (pve-scripts-sync,
registry-config-sync, pve-nfs-exports-sync, postmortem-todos), the Renovate verify
pipelines (`renovate-verify.yml`), and the
manual `breakglass-infra-ci.yml`. **No build/test pipeline on any repo — do not
(re)introduce one.** (`.woodpecker/k8s-portal.yml`, the last in-cluster image
build, was removed 2026-06-13 — k8s-portal now builds on GHA → ghcr, see
Infra-owned images above.)

**Decommissioned (issue #31):** travel_blog (stack destroyed + dir removed), 6
dead builders' pipelines (terminal-lobby, webhook-handler, hmrc-sync,
trading-bot, travel-agent, trip-planner), and all `build-fallback.yml` files
(only Website had one).

**Woodpecker API**: numeric repo IDs (`/api/repos/<id>/pipelines`), NOT
owner/name (those return HTML). The deploy registration for each app is the
**GitHub mirror** repo (github-forge). Infra: Forgejo forge = repo 82, legacy
GitHub forge = repo 1 (crons, Scheduled runs, Run now). `InfraCIRed`
(critical) fires on two red Scheduled runs in a row or a stack pending over
2 h; `InfraCIScheduledRunMissing` (critical) when no Scheduled run finished for
2 h. Runbook `docs/runbooks/infra-ci-red.md`.

**Retention**: the CronJob `woodpecker-log-purge` (`stacks/woodpecker/log_purge.tf`,
20:00 UTC) deletes every repo's pipelines older than 30 days, keeping the
newest 50 per repo, with their logs. Pipelines and logs older than that are
gone; read them before then. Since 2026-12-27 step logs are files on the
server pod's scratch volume (`WOODPECKER_LOG_STORE=file`), not Postgres rows:
no backup, and a recreated server pod has none. Details and the dry run:
`docs/architecture/ci-cd.md`, "Pipeline and log retention".

**Woodpecker YAML gotchas**:
- Commands with `${VAR}:${VAR}` must be **quoted** — unquoted `:` triggers YAML map parsing when vars are empty
- Use `bitnami/kubectl:latest` (not pinned versions — entrypoint compatibility issues)
- There are no global secrets since 2026-11-15: the sync job writes each key of
  `secret/ci/global` as a repo secret to the repos listed in `ci_repo_secrets`
  (`stacks/woodpecker/main.tf`), with `manual` in its events

**GitHub repo secrets** (per repo): `WOODPECKER_TOKEN` (POST deploy pipeline),
`FORGEJO_GIT_TOKEN` (write:repository PAT for the svu tag push). ghcr push uses
the workflow's built-in `GITHUB_TOKEN` (`packages: write`).
