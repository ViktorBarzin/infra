# CI/CD Pipeline

## Overview

**Doctrine (ADR-0002): all image builds and CI compute run OFF-infra.** Every
owned image is built, tested, and linted on **GitHub Actions** (free on public
repos; 2000 free min/mo on private) and pushed to **`ghcr.io/viktorbarzin/<name>`**.
Woodpecker is **deploy-only** — a GHA job POSTs its API with the freshly-built
image tag and Woodpecker runs `kubectl set image` from inside the cluster.
There are **no in-cluster image builds or CI test runs anywhere** — the
in-cluster Woodpecker buildkit and the fallback-build pattern were removed as a
clean cut (ADR-0002, 2026-06-13). The Forgejo container registry is **frozen
and emptied** — break-glass only.

This breaks the old circular dependency (images needed to repair the cluster
used to be built and stored *inside* it) and keeps build IO + registry pushes
off the homelab spindle.

## Architecture Diagram

```mermaid
graph LR
    A[git push Forgejo<br/>viktor/&lt;repo&gt; canonical] --> B[push-mirror sync_on_commit]
    B --> C[GitHub mirror<br/>ViktorBarzin/&lt;repo&gt;]
    C --> D[GitHub Actions<br/>.github/workflows/build.yml]
    D --> E[lint / test]
    E --> F[buildx linux/amd64<br/>provenance:false]
    F --> G[push ghcr.io/viktorbarzin/&lt;name&gt;<br/>:sha8 + :latest]
    G --> H[svu tag -> Forgejo canonical]
    G --> I[POST Woodpecker deploy repo]
    I --> J[.woodpecker/deploy.yml<br/>event: manual]
    J --> K[kubectl set image<br/>in-cluster SA cluster-admin]
    K --> L[K8s Deployment<br/>pulls from ghcr]

    style D fill:#2088ff
    style J fill:#4c9e47
    style G fill:#f39c12
```

## Components

| Component | Location | Purpose |
|-----------|----------|---------|
| GitHub Actions | `.github/workflows/build.yml` (per repo) | Build + lint + test + push image; trigger deploy; cut semver tag |
| ghcr.io | `ghcr.io/viktorbarzin/*` | Container registry for ALL owned images (public + private packages) |
| Woodpecker CI | `ci.viktorbarzin.me` | **Deploy-only** — `kubectl set image` in-cluster; plus infra applies + maintenance crons |
| Forgejo | `forgejo.viktorbarzin.me/viktor/<repo>` | **Canonical** git source (push-mirrors to GitHub). Container registry **FROZEN** (break-glass only) |
| Pull-Through Cache | `10.0.20.10:5000/5010/5020/5030/5040` | LAN cache for upstream registries (DockerHub, ghcr, Quay, k8s.gcr, Kyverno) |
| Kyverno | `kyverno` namespace | Syncs `ghcr-credentials` (private-ghcr allowlist) + `registry-credentials` to namespaces |
| Vault | `vault.viktorbarzin.me` | K8s auth for Woodpecker deploy pipelines; CI tokens in `secret/ci/global` + `secret/viktor` |

## How It Works

### The fleet pattern (every owned app)

1. **Canonical source = Forgejo** `viktor/<repo>`. A **push-mirror**
   (`sync_on_commit`) pushes every commit to the GitHub mirror
   `ViktorBarzin/<repo>`. The `.github/workflows/build.yml` is committed on
   Forgejo and mirrors over. The mirror takes the Forgejo repo's visibility
   and its description, followed by "· mirror of
   forgejo.viktorbarzin.me/viktor/<repo>"; `offinfra-onboard` sets both, and
   `scripts/mirror-description --all` re-copies every description after an
   edit on Forgejo.
2. **GHA `build` job** (triggers `on: push: branches: [master]` ONLY — feature
   branches mirror but build/deploy nothing, the safety valve):
   - lint + test
   - `svu` computes the next `vX.Y.Z` from conventional commits and pushes the
     tag back to **canonical Forgejo** (GHA secret `FORGEJO_GIT_TOKEN` =
     write:repository PAT); `VERSION` is baked into the image
   - `docker buildx` `linux/amd64`, **`provenance: false`** (single-manifest —
     avoids the orphaned-index-children failure class), push
     `ghcr.io/viktorbarzin/<name>:<sha8>` + `:latest`
   - `delete-package-versions` keeps the newest ~10 ghcr versions
3. **The GHA deploy trigger** POSTs `ci.viktorbarzin.me/api/repos/<id>/pipelines`
   (the Woodpecker registration for the **GitHub mirror**, github-forge; GHA
   secret `WOODPECKER_TOKEN`) with `IMAGE_TAG` + `IMAGE_NAME`. Since 2026-09-24
   the template makes this the last step of the build job; repos onboarded
   earlier still run it as a separate `deploy` job.
4. **`.woodpecker/deploy.yml`** (event: **manual** only, so the raw
   Forgejo→GitHub mirror pushes don't fire a tag-less deploy) runs `kubectl set
   image deployment/<app> <container>=<image>` in-cluster. The `woodpecker-agent`
   SA is `cluster-admin`, so the `bitnami/kubectl` step needs no
   kubeconfig/RBAC. The Deployment image is in `lifecycle.ignore_changes`
   (`# CI_SETS_IMAGE`) so the SHA tag sticks and `terragrunt apply` doesn't
   fight it. After the Deployments roll out, the same step runs `kubectl set
   image cronjob/<name> <container>=<image>` on every CronJob that runs the
   app image, whose image is `CI_SETS_IMAGE` too. A CronJob therefore starts
   from a pinned tag, which Kyverno `set-image-pull-policy` gives
   `IfNotPresent`, and each node pulls a build once. Until 2026-12-29 CronJobs
   tracked `:latest` with `imagePullPolicy: Always` and pulled at every start,
   about 25 pulls a day on the node disks. An app whose image runs only in
   CronJobs (broker-sync, chesscom-streak) has a deploy pipeline for them.

Keel was a redundant net here (it found the deployed SHA already running)
until it was retired on 2026-10-11.

**Tooling**: `infra/scripts/offinfra-onboard` + `infra/scripts/offinfra-templates/`
scaffold a repo onto this pattern (mirror, workflow, Woodpecker deploy repo,
old-pipeline removal, default-branch flip). Mirror + workflow commits go via
the Forgejo API over the internal Traefik LB
(`curl --resolve forgejo.viktorbarzin.me:443:10.0.20.203`) since the devvm
can't reach Forgejo's public hairpin. The rendered `build.yml` is one job,
since GitHub bills every job at least a whole minute: it starts the image build
in the background, runs the `--test-steps` fragment meanwhile, and pushes only
after both pass. GitHub's runners build on their own Docker with an inline
cache, setup-buildx runs only on the homelab runner, and the deploy trigger and
the Slack alert are steps (see "GitHub Actions minutes"). Since 2026-12-27; a
repo onboarded earlier got this shape from the `[gh-minutes]` PRs.

**Failure alerts**: the template's `Slack notify on failure` step posts
`<name> off-infra build FAILED` to `#alerts` only for the first failure of a
streak. It reads the previous finished run of the same workflow on the same
branch (`gh run list`, job permission `actions: read`) and stays quiet when
that run failed too; a lookup error posts. Before 2026-11-10 every failed run
posted, and Renovate's pushes onto one broken master posted tasks' alert 21
times. Rendering happens only at onboarding, so a repo onboarded earlier keeps
the old per-run step until its `build.yml` is edited or re-rendered; tasks got
it by hand on 2026-11-10.

### ghcr package visibility

| Visibility | Packages | Pull mechanism |
|------------|----------|----------------|
| **Public** | beadboard, nextcloud-todos, claude-agent-service, claude-memory-mcp, kms-website, freedify, tuya_bridge, x402-gateway, android-emulator, wine-app, loop | Anonymous |
| **Private** | tv, tv-android, tv-tracker, job-hunter, instagram-poster, payslip-ingest, wealthfolio-sync, recruiter-responder, tripit, infra-cli, infra-ci, k8s-portal, excalidraw-library, cold-start-controller | `ghcr-credentials` dockerconfigjson |

Private-image pulls use the `ghcr-credentials` dockerconfigjson, cloned by the
kyverno stack's `sync-ghcr-credentials` ClusterPolicy to an explicit
**ALLOWLIST** of private-ghcr namespaces only (NOT cluster-wide; source
`stacks/kyverno/modules/kyverno/ghcr-credentials.tf`). Cred = Vault
`secret/viktor/ghcr_pull_token` (a dedicated classic PAT scoped to
`read:packages`, UI-minted 2026-06-15 — no longer the admin `github_pat` alias.
GitHub has no token-mint API, so rotation is manual: re-mint the classic
`read:packages` PAT → `vault kv patch secret/viktor ghcr_pull_token=…`. The
ExternalSecret `kyverno/ghcr-credentials` renders the source Secret, picks the
change up within its 1h refresh with no apply (ADR-0046), and Kyverno then
re-syncs it to the allowlisted namespaces).

### Migrated apps (issues #13–#27)

tv (then f1-stream), job-hunter, tuya_bridge, beadboard, nextcloud-todos,
claude-agent-service, claude-memory-mcp, kms-website, Freedify,
instagram-poster, payslip-ingest, broker-sync (image name `wealthfolio-sync`),
fire-planner (retired 2026-11-26), recruiter-responder, x402-gateway — plus **tripit** (the original
pilot, 2026-06-09). Earlier public-repo apps already on GHA (Website,
k8s-portal, apple-health-data, audiblez-web, insta2spotify,
audiobook-search) now also land on ghcr.

**plotting-book** is a special case (a GitHub-first repo owned by Anca,
ADR-0003): the build runs in *her* GitHub repo
(`PassionProjectsAnca/Plotting-Your-Dream-Book`) and pushes to **private
`ghcr.io/passionprojectsanca/book-plotter`** — under her org's ghcr namespace,
not `viktorbarzin`, using the workflow's built-in `GITHUB_TOKEN` (no shared
PAT). The cluster pulls it via the Kyverno-synced `ghcr-credentials` secret (the
`plotting-book` namespace is on the allowlist; the shared `ghcr_pull_token` has
read access). Migrated off public DockerHub (`viktorbarzin/book-plotter`) on
2026-06-27. The Woodpecker deploy hook (repo 43, registered to Anca's repo) is
unchanged. Flow:

```text
 DEVELOP ───────────────────────────────────────────────────────────────────────
   Anca (Codex / t3 web agent)
        │  git push → main
        ▼
 ┌──────────────────────────────────────────────────────────────┐
 │ GitHub: PassionProjectsAnca/Plotting-Your-Dream-Book (private)│  ← canonical
 │   .github/workflows/build-and-deploy.yml     on: push → main  │
 └───────────────────────────┬──────────────────────────────────┘
                             │  GitHub Actions runner (off-infra build · ADR-0002)
        ┌────────────────────┴─────────────────────────────────┐
        ▼                                                        ▼
 ┌─────────────────────────────────────────────┐      ╔═══════════════════════════════════════╗
 │ build job                                   │ push ║  GHCR · PRIVATE package                ║
 │  • svu next --always → tag vX.Y.Z (→ repo)  │═════▶║  ghcr.io/passionprojectsanca/         ║
 │  • buildx linux/amd64, provenance:false     │ tags ║       book-plotter  :vX.Y.Z  :latest  ║
 │  • login ghcr (GITHUB_TOKEN, packages:write)│      ╚═══════════════════╤═══════════════════╝
 │  • delete-package-versions (keep newest 10) │                          │
 └───────────────────────┬─────────────────────┘                          │ pull (private,
                         ▼  deploy job  [gate: repo var DEPLOY_ENABLED ≠ "false"]  via secret)
   POST ci.viktorbarzin.me/api/repos/43/pipelines {IMAGE_TAG, IMAGE_NAME}         │
                         ▼                                                         │
 ┌─────────────────────────────────────────────────────────────┐                 │
 │ Woodpecker repo 43 · .woodpecker/deploy.yml (event: manual)  │                 │
 │   kubectl set image deployment/plotting-book = <ghcr>:vX.Y.Z │                 │
 │   kubectl rollout status                                     │                 │
 └───────────────────────────┬─────────────────────────────────┘                 │
                             ▼                                                     │
 ═══════════════ Kubernetes · ns: plotting-book ════════════════════════════      │
 ┌─────────────────────────────────────────────────────────────┐                 │
 │ Deployment plotting-book  (Recreate · image = ignore_changes)│                 │
 │   imagePullSecrets: ghcr-credentials ────────pull───────────┼─────────────────┘
 │   Pod → Express :3001  +  SQLite on PVC (proxmox-lvm)        │
 └─────────────────────────────────────────────────────────────┘
   guards / supporting:
     • Kyverno require-trusted-registries [Enforce] → ghcr.io/* ALLOWED   (admission)
     • ghcr-credentials ⇐ Kyverno generate-clone ⇐ ESO ⇐ Vault secret/viktor/ghcr_pull_token

 ═══════════════ Serving path (unchanged) ══════════════════════════════════
   Browser ─▶ plotting-book.viktorbarzin.me  (non-proxied DNS → Traefik .203)
           ─▶ Authentik forward-auth (gate) ─▶ Service :80 ─▶ Pod :3001
```

Governance: the Deployment + Kyverno allowlist are Terraform (`stacks/plotting-book`,
`stacks/kyverno`); the live image *tag* is CI-owned (`ignore_changes`).

### Infra-owned images (issues #29 / #30)

Images owned by the infra repo build on GHA workflows **in the infra repo's own
`.github/workflows/`** (the github↔forgejo divergence was deliberately NOT
reconciled — the workflows were added to the GitHub lineage via PR):

| Image | Workflow | Destination |
|-------|----------|-------------|
| android-emulator | `build-android-emulator.yml` | public `ghcr.io/viktorbarzin/android-emulator` |
| wine-app (base for Windows apps, ADR-0035) | `build-wine-app.yml` | public `ghcr.io/viktorbarzin/wine-app` |
| infra CLI | `build-cli.yml` | DockerHub `viktorbarzin/infra` (kept) + `ghcr.io/viktorbarzin/infra-cli` |
| infra-ci | `build-infra-ci.yml` | private `ghcr.io/viktorbarzin/infra-ci` |
| k8s-portal | `build-k8s-portal.yml` | private `ghcr.io/viktorbarzin/k8s-portal`, deployed by `.woodpecker/first-party-deploy.yml` |
| excalidraw-library | `build-excalidraw.yml` | private `ghcr.io/viktorbarzin/excalidraw-library`, deployed by `.woodpecker/first-party-deploy.yml` (DockerHub `:v4` frozen as rollback) |
| pages-publish | `build-pages-publish.yml` | private `ghcr.io/viktorbarzin/pages-publish`, deployed by `.woodpecker/first-party-deploy.yml` |

The infra-built apps above, plus trading-bot
(whose repo has no Woodpecker registration of its own), deploy through one
shared manual pipeline on Woodpecker repo 1: the build POSTs
`{"PIPELINE":"first-party-deploy","APP":"<app>","IMAGE_TAG":"<tag>"}` and
`scripts/first-party-deploy.sh` runs `kubectl set image` on the Deployments
listed for that app. Details and the per-app table:
`docs/architecture/automated-upgrades.md`, "First-party images Keel used to
deploy".

**Maintenance gate (2026-12-21, ADR-0053; window-wide since ADR-0055).**
During a Maintenance window the Moved apps run as Twins on the Precision, and
which apps moved is decided at `start`. So while a window may be open nothing
applies or deploys anywhere. `scripts/maintenance-gate.py` reads the window
marker in Vault `secret/maintenance` and in Workers KV, namespace
`maintenance-marker`, key `active`. It refuses with exit 3 when either store
says a window is open, or when either cannot be read. It fails closed and
reads no list. Two callers use it:

- `scripts/tg`, before `plan`, `apply`, `destroy`, `refresh`, `import` and
  `state` on every stack. This covers the `default.yml` apply, drift
  detection and every local run.
- `scripts/first-party-deploy.sh`, before any `kubectl` call, for every
  target of the app. `.woodpecker/first-party-deploy.yml` runs it in one
  `deploy` step in `infra-ci`, which first unlocks git-crypt and logs in to
  Vault as `default.yml` does, because the gate reads `cloudflare_email` and
  `cloudflare_account_id` from `config.tfvars`. A sealed Vault therefore
  blocks every first-party deploy.

App repos that deploy with their own `.woodpecker/deploy.yml`, the shop's
`viktor/tatkovagradina` among them, are not gated; the runbook
`docs/runbooks/maintenance-window.md` lists it as an accepted limit.

**`infra-ci`** is the image the `.woodpecker/default.yml` apply step and
`drift-detection.yml` run in (proven by pipelines 165/166). `chatterbox-tts` is
already built by tripit's GHA → ghcr.

The image carries the OpenTofu providers in its plugin cache
(`TF_PLUGIN_CACHE_DIR=/tmp/terraform-plugin-cache`): the build reads the
`required_providers` block that the root `terragrunt.hcl` generates into every
stack, adds the unpinned `random`, `null` and `external`, and runs
`tofu init` once. An apply then links those providers from the image: its
`tofu init` prints `Installed <provider> (unauthenticated)` and `Using ... from
the shared cache directory`, while a download prints `(signed, key ID ...)` or
`Signature validation was skipped`. The build context is the repo root, narrowed by
`ci/Dockerfile.dockerignore` to `terragrunt.hcl`,
and `build-infra-ci.yml` also runs on a `terragrunt.hcl` change, so a Renovate
provider bump ships a new image. Until that image is out, applies download the
new version as before.

Every `.woodpecker/*.yml` step names it as
`ghcr.io/viktorbarzin/infra-ci:latest@sha256:<digest>`, with no `pull: true`,
and clones with `woodpeckerci/plugin-git:<version>`; Kyverno
`set-image-pull-policy` gives a pinned image `IfNotPresent`, so a CI node pulls
each one once. Until 2026-12-29 both floated (`:latest` with `pull: true`, an
untagged plugin-git) and every step pod pulled again: about 250 pulls a day,
each thousands of writes on the node disk
(`docs/research/2026-12-29-r730-host-io/nodes.md`). Renovate's `woodpecker`
manager moves the pins: a build that pushes a new infra-ci `:latest` becomes
one `images: bump ghcr.io/viktorbarzin/infra-ci digest` commit at its next run
(every 3 hours), and the first Scheduled run after it uses the new image. A
bad image is one commit to revert: Woodpecker reads the pipeline from the
commit it runs, so the revert's own run uses the old digest.

The Woodpecker `build-ci-image.yml` and `build-cli.yml` pipelines were
**REMOVED**. Break-glass for infra-ci is now a manual
`.woodpecker/breakglass-infra-ci.yml` (ghcr pull-and-save to the registry VM).

### Forgejo container registry — FROZEN

Issue #32 wiped all `viktor/*` container packages (~19G reclaimed, `/data`
58%→20%). The registry is **break-glass-only** now; nothing pushes to it. The
`forgejo-cleanup` CronJob stays in `DRY_RUN` (nothing to clean). Pull-through
caches on the registry VM (`10.0.20.10`) are unchanged. See
`docs/runbooks/forgejo-registry-breakglass.md`.

### Forgejo Debian registry retention

terminal-lobby's release workflow publishes one .deb of about 60 MB per
release to `viktor`'s Debian registry, and the devvm installs the newest one
(`tl-reconcile`, no pin). A Forgejo package cleanup rule on the `viktor`
account keeps the 10 newest terminal-lobby versions: type `debian`, keep the
most recent 10, "Apply pattern to full package name" on, remove pattern
`terminal-lobby/.+`. It does not touch `ttyd-devvm` or `viu`. Forgejo's
`cleanup_packages` cron (`@midnight`) runs the rule, rebuilds the Debian index
and deletes the freed blobs. The first run, on 2026-12-28, took
terminal-lobby from 429 versions to 10 and `/data/gitea/packages` from
21.7 GB to 1.3 GB.

The rule is a row in Forgejo's database (`package_cleanup_rule`, owner_id 1).
Forgejo has no API or Terraform resource for cleanup rules, so it is not in
this repo. To recreate it, open Settings > Packages > Cleanup rules as
`viktor`. Signing in through Authentik lands on a separate Forgejo account,
`vbarzin` (id 66), whose rules match nothing, because `viktor` is a local
account with no Authentik link. Do not delete versions through
`DELETE /api/v1/packages/...`: for Debian it leaves the deleted versions in
the `Packages` index, so apt lists files that 404.

### Image registry / pull path

1. **Containerd `hosts.toml`** redirects pulls from docker.io and ghcr.io to the
   pull-through cache at `10.0.20.10` (5000 = docker.io, 5010 = ghcr.io).
2. **Pull-through cache** serves cached images from the LAN, fetches upstream on
   a miss.
3. **Kyverno ClusterPolicies** sync `ghcr-credentials` (private-ghcr allowlist)
   and `registry-credentials` to namespaces.

## Woodpecker — what it still runs

Woodpecker is **deploy + cluster-touching steps only**:

| Pipeline | File | Purpose |
|----------|------|---------|
| per-app deploy | `.woodpecker/deploy.yml` (each repo) | `kubectl set image` + Slack notify (event: **manual**) |
| terragrunt apply | `.woodpecker/default.yml` | Changed-stacks apply of Forgejo master in the hourly Scheduled run and in a Run now, never on a push (ADR-0064; runs in `infra-ci`). When the range changes a host or ingress line in any stack other than `cloud`, `stacks/cloud` is appended to the END of the app list, because its `cloud-managed-ingress` policy embeds the live host list read at plan time (`stacks/cloud/taken_hosts.tf`); without it cloud stayed drifted until DriftUnaddressed fired. A range that changes a file outside `stacks/` and `modules/` also applies every stack whose `.tf` reads that file through a `"/../<path>"` reference (for example `scripts/kured-lock.sh` and `scripts/update_k8s.sh` in `k8s-version-upgrade`, `scripts/cloud-drain-handoff.sh` in `kured`, `scripts/workstation/roster.yaml` in `vault` and `t3code`); before 2026-12-19 such a push applied none of them and the stack stayed drifted. A range that changes a shared module under `modules/` applies every app stack that names it, and every stack that names a module calling it, at any depth: a change to `ingress_factory` also reaches the `tanstack_app` and `wine_app` stacks, and one to `authentik/api_token` reaches `tanstack_app` through `app_signup`. Before 2026-12-28 the search stopped at one level, and 13 `tanstack_app` stacks missed an `ingress_factory` change. When `rbac` is applied, `k8s-dashboard` is appended to the app list, because its token injector reads rbac's `k8s-user-roles` ConfigMap and the owners' dashboard token Secrets at plan time. Applies Tier-0 `vault` like any other platform stack since 2026-10-10 (ADR-0030 decision 11, software-currency design "Groundwork"), so Vault chart bumps land through CI. The `ci` Vault role carries two policies, defined in `stacks/vault/main.tf`: `ci` (KV reads, DB static creds for `scripts/tg`, the tofu-state Transit key, a deny on `secret/claude-breakglass/*`) and `ci-vault-admin` (the paths the vault stack manages: ACL policies, mounts, auth backends and their roles, audit devices, identity groups and entities, database and kubernetes engine config, the tofu-state and sops-state-<namespace> Transit keys, and `secret/vault`). Write access to `sys/policies/acl` makes that admin in effect, which the design lists as an accepted risk. The role no longer carries `terraform-state`, because that policy denies `secret/data/vault` and a deny overrides grants from other policies. Before 2026-10-10 vault was skipped, and from 2026-09-02 (infra#84) the skip was recorded: a Slack post and the `ci_stack_pending_human_apply` gauge, which `CIStackPendingHumanApply` alerts on after 2h. The reporting, the gauge and the alert were removed on 2026-10-19, since no stack is skipped any more. For git-stored (Tier-0) states, `scripts/tg` commits the new state itself during the apply, and the final step pushes whatever commits `origin/master` lacks, even when nothing else is staged. Before 2026-09-27 that step exited on "No changes to commit" and the state commit was lost with the workspace, so dbaas, cnpg, external-secrets and platform had no state commit on master after 09-16 and dbaas planned as drifted after being applied. Since 2026-10-10 the same step runs the Renovate rails (`scripts/renovate-rails`: gate, backup snapshot, baseline) for renovate-bot commits, and since 2026-12-26 hands the verify Job and the revert to a manual-event pipeline after the state push; see `docs/runbooks/renovate.md` "Rails". The stacks it applies come from the range since the last good apply (ConfigMap `woodpecker/infra-last-applied`, below), plus the stacks still pending there; with no usable marker the run fails rather than guess a base. The Renovate rails use their own marker (`woodpecker/renovate-rails`) and fall back to the same base. A stack whose state lock is still held after a 10-minute wait fails the step; the red verdict comes after the state push and the hand-off. Every CI push to master ends in a commit with the CI skip marker, with fetch, rebase and 3 retries (`renovate-rails push`). The run holds the ConfigMap lock `woodpecker/infra-apply-lock` from before its checkout to the state push, so it never applies beside a Renovate verify pipeline's revert, and skips a stack that master changed after its checkout (`ci-run newer`), which the next run applies. After the apply loop, a service-graph step runs `scripts/tg show -json` on each applied stack's state, extracts its Declared Edges and the cluster's Live Edges with `scripts/service-graph/extract.py`, and sends them to the Goldmane edge aggregator with those stacks in scope (ADR-0065, `refresh.apply`). A failure there prints one line and never fails the apply. After it takes the apply lock and before it applies, the run clears a Helm release wedged in `pending-upgrade` for over 30 minutes in monitoring, crowdsec or nextcloud (`scripts/helm-unstick`, the `helm-unstick` CronJob until 2026-12-28); a namespace it cannot read turns the run red at the end. Before the apply lock it deletes Woodpecker workspace claims that leaked (`scripts/ci-run reap`: no pod uses the claim, it is 30 minutes old, and it was created before every workflow still queued or running was queued, read from `/api/queue/info`; the `woodpecker-pvc-reaper` CronJob with a 6 h age gate until 2026-12-28). At its end a Scheduled run reports green or red for `InfraCIRed` (`scripts/ci-run status`) |
| Renovate verify | `.woodpecker/renovate-verify.yml` | Manual-event pipeline (`PIPELINE=renovate-verify`, `RAILS_HANDOFF=renovate-rails-<n>`) the apply run starts per Renovate hand-off: checks out the pinned commit, runs the verify, reverts on the newest master on failure, pushes, deletes the hand-off ConfigMap. Pushes do not cancel it. Runs on repo 1 (the GitHub registration; the CI token cannot start pipelines on repo 82), timeout 120 minutes. The hand-off step of every later apply run (the hourly Scheduled run) restarts a verify that ended before its verdict. Runbook: `docs/runbooks/renovate.md` "Rails" |
| certbot | `.woodpecker/renew-tls.yml` | TLS renewal cron. Schedule `@weekly` (Sunday 00:00). Each run issues the `*.viktorbarzin.me` wildcard with a new ECDSA P-384 key (`scripts/renew-tls.sh`, `--elliptic-curve secp384r1`; P-256 until 2026-12-06, changed because the NSA post-quantum advisory flags curves below P-384). The script does not print its auth hooks, the Cloudflare token or the key. The run writes the certificate and key to Vault `secret/tls` (the only KV path the `ci` policy may write for it), forces a sync of the ExternalSecret `kyverno/tls-secret`, waits until that clone source holds the new certificate, then writes `tls-secret` in every other namespace except `kube-*`. No stack state holds the key since 2026-12-07 (ADR-0046). Two later steps issue a certificate for `ha-london.viktorbarzin.me` alone and copy it to the Pi in London (`scripts/ha-london-tls/deploy.sh`, `docs/architecture/london-site.md`, "Home Assistant on the London LAN"); they run after the wildcard steps, so their failure never holds back the cluster's certificate |
| drift-detection | `.woodpecker/drift-detection.yml` | Terraform drift, **`0 4 * * *`** (was `@daily`/00:00 until 2026-08-16, which collided with `renew-tls`). Runs in `infra-ci`. Plans every stack including Tier-0 `vault` (skipped until 2026-10-10, when the `ci` role had no Vault-admin rights). Holds kured's node lock as `drift-detection` while it plans (since 2026-12-15: the run sits in kured's 02:00-06:00 London reboot window, and a drain that evicted the Woodpecker agent left the run dead with nothing pushed). Re-plans drifted stacks against current master before reporting, and lists the changed **resources** per stack via `scripts/drift-report.py` — see "Reading a drift report" below. Each plan is saved with `-out` and shown as JSON for every stack whose plan exited 0 or 2; after the loop `scripts/service-graph/extract.py` turns them into Declared Edges, reads Live Edges from the cluster, compares the two into `edge-drift.json`, and sends both to the Goldmane edge aggregator with every planned stack in scope (ADR-0065, `refresh.nightly`). A stack whose plan failed keeps its previous Declared Edges. The graph step never fails the run or changes a stack's verdict |
| provision-user | `.woodpecker/provision-user.yml` | Add namespace-owner user from Vault spec |
| registry-config-sync | `.woodpecker/registry-config-sync.yml` | Copy `playbooks/files/registry-cache/*` (no secrets) → `/opt/registry` on `10.0.20.10` on change, restart what reads them (`scripts/ci/registry-config-sync.sh`) |
| pve-nfs-exports-sync | `.woodpecker/pve-nfs-exports-sync.yml` | Sync `scripts/pve-nfs-exports` → `/etc/exports` on PVE |
| postmortem-todos | `.woodpecker/postmortem-todos.yml` | Auto-resolve safe TODOs from new post-mortems |
| k8s-portal | `.woodpecker/k8s-portal.yml` | Path-filtered deploy for the portal |
| breakglass-infra-ci | `.woodpecker/breakglass-infra-ci.yml` | **Manual** ghcr pull-and-save of infra-ci to the registry VM |

**No build/test pipeline exists on any repo.** Do not (re)introduce one.

### Pipeline and log retention

Woodpecker has no retention of its own (upstream issue #1068), so every
pipeline and its step logs stay in the `woodpecker` database on
`pg-cluster-v18` until something deletes them. On 2026-12-26 the
`log_entries` table held 13 million rows and 2.8 GB, 97% of the database, all
of it in the nightly `pg_dump`.

The CronJob `woodpecker-log-purge` (`stacks/woodpecker/log_purge.tf`,
20:00 UTC) runs `woodpecker-cli pipeline purge --older-than 720h --keep-min 50`
for every repo on the server, both forges, from the admin list `GET /api/repos`.
It deletes pipelines older than 30 days and always keeps each repo's newest 50.
Deleting a pipeline deletes its workflows, steps and log rows. Running and
pending pipelines are skipped. It uses the admin token `woodpecker_api_token`
from Vault `secret/ci/global` through the ExternalSecret `woodpecker-log-purge`,
and the in-cluster Service, because the public ingress answers 429 after a few
hundred calls. For a dry run, run `stacks/woodpecker/log-purge.sh` on the
devvm with `DRY_RUN=1`, `WOODPECKER_CLI` set to a local `woodpecker-cli`
v3.19.0 binary, `WOODPECKER_SERVER` set to a port-forward of
`svc/woodpecker-server`, and the token in `WOODPECKER_TOKEN`. It lists what it
would delete per repo and pushes nothing.

Each run pushes `woodpecker_log_purge_*` to the Pushgateway (job
`woodpecker-log-purge`). `WoodpeckerLogPurgeStale` fires after 50 h without a
clean run. Postgres reuses the freed pages instead of shrinking the table
files, so the table's size on disk stays flat while the dump shrinks.

Since 2026-12-27 step logs are files, not rows: `WOODPECKER_LOG_STORE=file`
writes them under `/woodpecker-logs` on the server pod's `emptyDir` (6Gi,
`stacks/woodpecker/values.yaml`). In Postgres they were about 9% of the CNPG
cluster's WAL and a 2.9 GB table that every backup copied, and they are read
only for recent failures (`docs/plans/2026-12-27-postgres-wal-reduction.md`).
The logs have no backup, and a server pod that is recreated or moves to
another node starts with none: read a failed run's log before then. Pipelines
and their status stay in Postgres, and the purge above still removes old
pipelines with their log files. The old `log_entries` rows were truncated
after the switch, so the UI shows no log for pipelines before it.

### Reading a drift report (2026-08-16)

The nightly run posts the changed **resources** per stack, not just a list of
stack names, because a count alone cannot distinguish a one-line certificate
diff from a stack about to recreate 115 DNS routes — and cannot be
sanity-checked at all. Formatting and parsing live in `scripts/drift-report.py`
(unit tests: `python3 scripts/drift_report_test.py`) rather than in the pipeline
YAML, which has a long history of Woodpecker `${...}` expansion, `set -e`, ANSI
and line-prefix bugs that are untestable in place.

```
cloudflared — +115 -11
    + 115 × module.cloudflared.cloudflare_worker_route.outage_failover_host
    - 10 × module.cloudflared.cloudflare_worker_route.outage_failover_carveout
```

Three things the report tells you that the old count could not:

- **Symbols** are `+` created, `-` destroyed, `~` updated in-place, `±` replaced.
  A stack showing only `±` on `null_resource` is almost always a
  `triggers = { always = timestamp() }` resource, which can never plan clean by
  construction. As of 2026-09-27 there are none left. The last one was
  `monitoring`'s `null_resource.grafana_admin_only_folder_acl`, which re-asserted
  the folder ACL on every apply. Its trigger is now a hash of the dashboard files
  in that folder, the case where the sidecar can rebuild the folder, so a `±`
  there means those dashboards changed. The trade-off: a permission edited by
  hand in the Grafana UI is no longer put back by the next unrelated apply.

  `infra`, `technitium` and `dbaas` used to be listed here too. As of 2026-09-03
  none of them contains a `timestamp()` or `uuid()` trigger any more, checked by
  grep across the whole `stacks/` tree. `technitium`'s gate had its `always`
  trigger removed once its four digest triggers were shown to cover every real
  rollout, with Prometheus watching DNS health continuously in between (commit
  `3e75f574`); `technitium` and `tts` were each re-planned afterwards and both
  report `No changes`. `infra` was separately resolved earlier the same day.
  `dbaas` was not re-planned, so treat "no nondeterministic trigger" as the
  claim there rather than "plans clean".

  Before treating any remaining `±` as unavoidable, check whether the trigger is
  doing work nothing else does, as `monitoring`'s is.
- **Edge drift** (since ADR-0065): a Live Edge with no Declared Edge, such as
  an ExternalSecret created by hand, or a Declared Edge with no Live Edge, is
  listed in the owning stack's section with its provenance and counts that
  stack as drifted, so `DriftUnaddressed` covers it. A finding in a namespace
  no stack owns goes under the pseudo-stack `_edges`. Observed (traffic) Edges
  never count. See `docs/runbooks/goldmane-flow-trail.md`, "Edge drift in the
  drift report".
- **"Could not be planned" is separate from "differs"**, and means state
  unknown. When the errored stacks form a contiguous **alphabetical tail** the
  report says the run most likely aborted partway and the counts are incomplete.
  Tier-1 stacks read state from CNPG, so a Postgres blip mid-run fails every
  stack after it. On 2026-08-16 that produced 29 errors and 79 "drifting", which
  read as a mass revert; re-planning six by hand returned five clean.
- **The commit planned against** is named. The run clones master once and then
  plans for hours, so anything committed mid-run — notably the `renew-tls`
  certificate commit at ~00:06 — leaves later stacks diffing against a tree that
  no longer exists. Until 2026-12-07 a wave of stacks all showing the same
  `module.tls_secret` change was the sign of that; the module is gone now
  (ADR-0046), so the certificate commit no longer changes any plan.

#### The confirmation pass (2026-08-16)

Drifted stacks are **re-planned against current master** before anything is
reported. The first pass finds candidates; the second decides. A stack that
comes back clean on the re-plan was a stale checkout, not drift, and is counted
as clean — so the metrics, the Slack report and `DriftStacksMany` all see the
confirmed set.

This exists because the first pass compares a frozen checkout against a cluster
that CI keeps applying newer commits to. The worked example: `renew-tls-certificate`
(`@weekly`, Sunday 00:00) and `drift-detection` were both registered at 00:00, so
on renewal Sundays they started together. On 2026-08-16 the run cloned at 00:01,
the new wildcard certificate was committed at 00:06 and pushed into 150 of 151
namespaces by 00:11, and every stack planned afterwards reported
`module.tls_secret.kubernetes_secret.tls_secret will be updated in-place`. **79 of
the run's 92 changed resources were that one secret** — 126 stacks manage it —
while `ac`, planned in the first minute, was clean. Genuine drift that night was
about six stacks.

Two follow-on changes: the cron moved from `@daily` (00:00) to **`0 4 * * *`**, which
separates it from `renew-tls` and from the PVE backup chain; and metrics are emitted
*after* the confirmation pass rather than inside the plan loop, so a reclassified
stack needs no metric rewritten (the Pushgateway is also read once for the
first-seen timestamps instead of once per drifted stack). `drift_stack_first_seen`
is preserved across runs, so `DriftUnaddressed` ages a stack that genuinely keeps
drifting.

The read-back is fussier than it looks. The Pushgateway does not serve a metric
in the shape you pushed it: it adds `instance` and `job` grouping labels, sorts
the label set, and renders the value as a Go float
(`drift_stack_first_seen{instance="",job="drift-detection",stack="monitoring"}
1.788494507e+09`). The lookup compared the whole label set as a literal string
against what the run had pushed, so it matched nothing, every drifted stack was
stamped as first seen at the current run, and `drift_stack_age_hours` read 0 for
every stack from the day the metric was added until 2026-09-04. Anything else
reading a metric back off the gateway wants to match on the metric name plus the
label it cares about, and to parse the value as a float rather than feeding it to
shell arithmetic. Ages accumulate from the first run after the fix; the earlier
first-seen history was overwritten nightly and is only recoverable from
`drift_stack_state` in Prometheus.

**Errored stacks are deliberately not re-planned** — "could not be planned" is a
different signal from "differs", and re-running a failing plan does not make the
result more trustworthy. A backend blip part-way through a run therefore still
costs the remaining stacks their result for that night.

### `default.yml` apply: one registration, and reliability

infra is registered in Woodpecker on **both** the canonical Forgejo repo (id 82)
and the legacy GitHub mirror (id 1). Until 2026-12-27 **both fired
`default.yml` on every push**, and two `terragrunt apply` runs raced each other
for the per-stack PG state lock, historically the #1 source of `Error acquiring
the state lock` failures and push-supersede "killed" runs. A forge guard made
repo 1's copy a no-op from 2026-06-28, and a `repo:` filter stopped it starting
pods from 2026-12-05.

- **An infra push starts nothing** (ADR-0064, since 2026-12-27). `default.yml`
  runs as the hourly Scheduled run and as a Run now, both on repo 1, where
  every infra cron lives; on repo 82 only emo's "Run pipeline" button starts
  it. All of them take the CI apply lock first, so two never apply at once.
  **A cron created through the API is disabled unless the body says so**:
  Woodpecker 3.x `POST /api/repos/1/cron` stores `"enabled"` as sent, so a body
  of only name, schedule and branch makes a cron that never fires (its
  `next_exec` stays put). Send `"enabled": true`, then `GET` the cron to check.
  The crons live in `local.woodpecker_crons` (`stacks/woodpecker/main.tf`),
  which the `vault-woodpecker-sync` job (every 6 hours at :30) creates or
  updates; a cron dropped from that list stays in Woodpecker until it is
  deleted through the API. **A `PATCH` recomputes the cron's `next_exec` from
  now**, so patching `ci-scheduled` in the seconds before its :00 slot fires
  skips that hour. The sync patches only a cron that differs from the list,
  and runs off the hour.
- **Locks wait, then fail** (since 2026-12-26): `scripts/tg` waits up to 10
  minutes on both tiers in CI (`TG_LOCK_TIMEOUT=10m` for the Tier-1 PG lock,
  `TG_VAULT_LOCK_WAIT=600` for the Tier-0 Vault lock a person holds; CI reads
  that lock and does not take it). A stack still locked after the wait fails the
  step and is listed in `.apply_locked`; the grep matches the Tier-0 message (`is
  locked by`) and the Tier-1 ones (`Error acquiring the state lock` / `already
  locked`). Until then such a stack was a green SKIPPED that nothing re-applied.
- **Transient retry** (bounded, 3 attempts): only provider-registry download
  timeouts (`Failed to install provider` / `Client.Timeout`) and Vault 5xx are
  retried. Config errors (missing arg, invalid index) and helm `atomic` timeouts
  are NOT retried — they fail fast.

A pre-apply off-infra validate gate was evaluated and rejected: `terraform
validate` runs without state but catches ~0 of the observed failures (they are
provider-config-from-Vault-data, server-side-apply conflicts, helm installs, and
lock contention — all invisible to static validate), and `plan` cannot run
off-infra (no Vault/PG access). `terragrunt apply` already fails at its plan
phase without mutating on config errors, so a separate in-pipeline plan-gate was
also dropped as redundant.

### Which stacks a run applies: the last good apply (infra#286, 2026-12-27)

Woodpecker cancelled a running push pipeline when the next push to master
arrived, and until 2026-12-27 each pipeline applied only the stacks changed
since the previous push, so the stacks of a killed pipeline were never
applied: on 2026-12-26 pipeline #6234 (5f328e510, sealed-secrets and traefik)
was killed and #6236 applied 0 stacks. Memory and issues record the same loss
since June. A kill mid-apply also lost Terraform state writes and left Helm
releases `pending-upgrade`: 83 of 195 push pipelines between 2026-12-26 13:41
and 2026-12-27 14:30 UTC were killed. Repo 82's
`cancel_previous_pipeline_events` is `pull_request` only since then (set with
`PATCH /api/repos/82`; Woodpecker repo settings are not in Terraform), and a
push no longer starts a pipeline at all (ADR-0064). A run's range still comes
from the last good apply, so a run that fails or is killed by hand or by its
timeout loses nothing.

The CI apply lock's holder is `<namespace>/<pod>`, the step pod found by its
IP. A step pod's hostname is the step name (`apply`), the same in every
pipeline and the name of no pod, so until that fix on 2026-12-27 a holder
written with it looked gone to every waiter, which took the lock over at once.

`scripts/ci-apply-marker` keeps the range honest with one ConfigMap,
`woodpecker/infra-last-applied`:

| Key | Meaning |
|---|---|
| `sha` | The last master commit whose run got through its apply loops, its state push and the Renovate hand-off. Written as the last step before the red/green verdict, so a pipeline killed earlier leaves it where it was. |
| `pending` | Stacks that run did not apply: they failed (not ones the Renovate rails own; the verify pipeline handles those), the maintenance gate held `cloudflared` back, or the rails took a bump they could not revert off the lists (mode `stuck`; the next rails prepare decides again). |
| `pending_since` | One line `<stack> <commit>` per pending stack: the apply base of the run it first failed in. A stack still pending keeps its first base. |
| `pipeline`, `updated` | Which pipeline wrote it, and when. |

Each run:

1. Takes the base from the marker, which must be an ancestor of the master it
   checked out (`ci-apply-marker base none`): with no usable marker the run
   fails instead of guessing. The clone is shallow, so it fetches more of
   master until `sha` is an ancestor, not only until git has `sha`: the
   mirror clone can already hold `sha` while the depth-2 fetch of Forgejo
   master makes a commit between them a boundary. If the Kubernetes API does
   not answer or a fetch fails, the step fails too.
2. Lists the changed files as the tree diff plus every file a commit in the
   range touched (`git log --no-merges --name-only`), so a stack that a killed
   pipeline applied and a later commit put back is applied again. It first
   deepens the clone until no shallow boundary commit is in the range: git
   shows such a commit as a root, so the side parent of a merge would list
   the whole tree.
3. Adds the `pending` stacks to the apply lists. A pending `cloudflared` or `cloud` still goes
   after the app stacks.
4. Applies the followers after the app stacks (`ci-apply-marker followers`):
   `cloudflared` when a route line changed, `cloud` when a host line changed,
   either in the range or in a pending stack since its `pending_since` base.
   A stack that failed in the run that changed its host had both followers
   applied after it while live still lacked the host, so they apply again in
   the run where it succeeds. A pending stack with no recorded base makes both
   follow it.
5. After the hand-off, writes `sha` = the commit it applied (the newest
   master when it took the apply lock, `.run_sha`), `pending` = what it
   did not apply, and `pending_since` for each pending stack.

A failed stack therefore stays in every later run until one apply of it
succeeds, and each of those runs goes red. Re-applying a stack that a killed
run already applied is a no-op. The marker never moves backwards: a restarted
older run leaves a newer one alone.

Read it: `kubectl -n woodpecker get cm infra-last-applied -o yaml`. The apply
log prints `Apply base:` and `Still pending from earlier pipelines:`. To make
the next run apply a range again (after a restore, say), set `sha` to the
commit before it. Deleting the ConfigMap makes every run fail until `sha` is
set again.
Tests: `bash scripts/ci-apply-marker.test.sh`.

### Scheduled runs and Run now (ADR-0064)

A **Scheduled run** applies every **Pending stack** each hour; a **Run now**
is the same run started on request (GLOSSARY.md, "CI runs"). Both run
`.woodpecker/default.yml` on Woodpecker repo 1 (the GitHub registration),
where the admin token in `secret/ci/global` can start pipelines and every
other infra cron lives:

| Run | How it starts |
|---|---|
| Scheduled run | cron `ci-scheduled`, `0 * * * *`, kept by the `vault-woodpecker-sync` job (`local.woodpecker_crons` in `stacks/woodpecker/main.tf`) |
| Run now (agents, fixer) | `POST /api/repos/1/pipelines` with `{"branch": "master", "variables": {"PIPELINE": "ci-run"}}` |
| Run now (emo) | Woodpecker's "Run pipeline" button on repo 82 (no variables) |

An infra push starts nothing; the next Scheduled run applies it, at most an
hour later, or a Run now at once. How a run goes (`scripts/ci-run`):

1. While a Maintenance window is open it applies nothing and ends green.
2. It takes the CI apply lock `woodpecker/infra-apply-lock` before anything
   else and holds it to the state push. A Scheduled run that finds a live
   pipeline holding it ends green as skipped; a Run now waits up to an hour.
   A waiting pipeline holds a Woodpecker agent slot, so a Run now that sees
   a newer Run now pending or running on repo 1 stops waiting and ends green
   as skipped (`superseded` in `scripts/ci-run`, polled with the lock): the
   newer run checks out master later and applies everything the older one
   would. At most one Run now waits behind the holder, however many were
   started (infra#368: six waiting Run nows once filled every slot and held
   app builds and deploys for an hour). A Run now holding the lock is never
   stopped. `homelab ci run --wait` and `work land --now` follow the newer
   run.
3. It checks out Forgejo master, since the GitHub mirror it cloned can lag,
   and diffs from the marker (above).
4. Before each stack's apply, `ci-run newer <stack>` fetches master and skips
   the stack when its files on master differ from the run's checkout; the next
   run applies it from the newer tree. It compares the two trees, not the
   commits between them: the clone is shallow, and a merged branch forked
   before the shallow boundary made older commits look new, so run #9316 on
   2026-12-30 skipped 17 stacks it should have applied. A push used to cancel the running
   pipeline; without this a run could apply an older tree over a change
   someone pushed and applied by hand meanwhile. A stack the Renovate rails
   verify in this run is always applied, since its bump's verify needs it.
5. After the marker save it pushes `ci_pending_stacks` and
   `ci_oldest_pending_seconds` (Pushgateway job `infra-ci-pending`), posts the
   audit feed (`ci-run audit`, below), and starts the infra jobs whose files
   changed (`scripts/ci-jobs`): `pve-scripts-sync`, `pve-nfs-exports-sync`,
   `registry-config-sync` and `postmortem-todos`, each listing its files in
   its own `.yml` as `variables.job_paths`. Their state is kept in the same
   ConfigMap as `job.<name>` (last good commit), `job.<name>.run` and
   `job.<name>.failed`.

The site routers' configuration is not applied from CI. Until 2026-12-28 the
`router-provision` pipeline ran `scripts/sofia-flint/provision.sh` and
`scripts/london-flint/provision.sh` every hour; in its last week it repaired
something once. An admin now runs them from the devvm with
`homelab router apply <sofia|london|all>` (Router apply, GLOSSARY.md), and
CI holds no router SSH key: its old key, `router-provision@ci`, is off both
routers, and its Vault path `secret/woodpecker/router_provision_ssh_key` was
deleted on 2026-12-28.

Slack names a failed stack once, in the run where it first failed
(`ci-run notify`); later runs that apply it again stay quiet. drift-detection
counts a Pending stack as clean (`ci-apply-marker unapplied`), since the next
Scheduled run applies it.

A bare manual run on repo 82 starts only `default.yml`: the other workflows
that accept a bare manual run (`t3-membership-sync`, `breakglass-infra-ci`
and the four jobs) are filtered to repo 1.

Tests: `bash scripts/ci-run.test.sh`, `python3 scripts/ci_jobs_test.py`,
`bash scripts/ci-apply-marker.test.sh`.

### Woodpecker API

Uses **numeric repo IDs** (`/api/repos/<id>/pipelines`), NOT owner/name paths
(those return HTML). The deploy registration for each app is the **GitHub
mirror** repo (registered github-forge). IDs are stable across renames and must
be looked up from the Woodpecker UI/DB.

### Server and agent gRPC keepalive

The agents hold long-lived gRPC streams to the server (`Next()` polls and
workflow lease extensions). The server's `WOODPECKER_KEEPALIVE_MIN_TIME` must
stay below the agents' ping interval, or the server counts each ping as a
strike and closes the connection with `GOAWAY ENHANCE_YOUR_CALM
"too_many_pings"`, which the agents log as `grpc error: next(): code:
Unavailable`. Since 2026-10-19 `stacks/woodpecker/values.yaml` sets the server
to `5s` and the agents' `WOODPECKER_KEEPALIVE_TIME` to `10s`. Before that the
server ran gRPC's default of 5 minutes against agents pinging every 10s.

In v3.19.0 the agent never reads `WOODPECKER_KEEPALIVE_TIME`: `agent.go` asks
for the flag `grpc-keepalive-time` while `flags.go` registers
`keepalive-time`, so the agent passes 0 and gRPC raises it to its 10s minimum.
The 10s value is set anyway so the pair still matches once upstream fixes the
name.

`failed to extend workflow lease` with `queue: task not found` is unrelated
to keepalive. 15 of the 16 lease errors between 2026-10-12 and 2026-10-19
carried that message, and each one checked (5 of them) was logged in the same
second its pipeline finished with `success`: the agent's lease extender fires
once more after the server has already removed the finished workflow from its
queue. The pipelines are unaffected, and the keepalive change does not remove
these lines.

### Workspace volumes

Each step and service of a workflow is its own pod, so the workspace has to
outlive every pod: Woodpecker's Kubernetes backend makes one PVC per workflow,
`wp-<ulid>-0-default`, mounts it in every step pod and deletes it when the
workflow ends. A PVC is the only kind it can make; the agent settings choose
only its size, class and access mode (`VOLUME_SIZE`, `STORAGE_CLASS`,
`STORAGE_RWX`), in v3.19 to v3.21 and on main.

All three agents use the class `ci-scratch` (`stacks/openebs-hostpath`):
OpenEBS LocalPV Hostpath in node-deployment mode, one provisioner pod per CI
node. The pod on the node where the first step was scheduled makes
`/opt/ci-scratch/pvc-<uid>` with `mkdir` in its own container and removes it
with `rm -rf` when the claim goes; no helper pod starts, and a claim binds in
under a second. The PV is a `local` volume pinned to that node, so every later
step follows the first one there (hence the clone step's memory request,
below). The class is schedulable on CI nodes only. Until 2026-12-28 the
workspaces were on `local-path`, the cluster's default class, which starts one
helper pod in `local-path-storage` to make each folder and another to delete
it: two extra pod starts per workflow, each about 25-50 etcd writes and
hundreds of writes on the CI node's root disk. local-path has no mode without
them. Each claim still writes three `Provisioning` events, one from each
provisioner pod, because every pod sees the claim before it checks the node.

A claim that leaks (the agent dies, or a pod delete fails first) is deleted by
`scripts/ci-run reap` in the next infra run, whatever its class, and the
provisioner pod on its node then removes the folder. A PV on a node with no
provisioner pod (down, or taken out of `local.ci_nodes`) waits for one, so let
a node's workspaces finish before removing it from the list.

### Woodpecker YAML gotchas

- Commands with `${VAR}:${VAR}` must be **quoted** — an unquoted `:` triggers
  YAML map parsing when the vars are empty.
- Use `bitnami/kubectl:latest` (not pinned versions — entrypoint compatibility).
- Repo secrets from the sync job include `manual` in their events, so
  API-triggered pipelines get them. There are no global secrets.

### GitHub repo secrets

Per repo: `WOODPECKER_TOKEN` (POST the deploy pipeline), `FORGEJO_GIT_TOKEN`
(write:repository PAT for the `svu` tag push). ghcr push uses the workflow's
built-in `GITHUB_TOKEN` (`packages: write`).

## Infra repo CI topology

The infra repo runs on Woodpecker via **two** forge registrations: the Forgejo
forge (repo id 82, registered 2026-06-08) and the legacy GitHub forge (repo id
1). A push to infra master starts no pipeline (ADR-0064): the hourly
Scheduled run on repo 1 applies `.woodpecker/default.yml` (changed-stacks
terragrunt apply, in `infra-ci`), and a Run now does the same on request.
After its marker save the run posts the audit feed of the contribution model
(`ci-run audit`): one Slack message naming each master commit in its range by
an author other than Viktor (`vbarzin@gmail.com`, `me@viktorbarzin.me`),
`renovate-bot` and CI. Until 2026-12-27 a `notify-nonadmin-push` step did that
per push, by the pushing account. **Slack policy (2026-07-02): every infra
pipeline posts only on FAILURE** (plus the audit post and drift/error findings);
routine successful runs are silent. Operational facts (2026-06-10):

- **Webhook URL is the IN-CLUSTER service**:
  `http://woodpecker-server.woodpecker.svc.cluster.local/api/hook?...` (PATCHed
  via the Forgejo API). The Woodpecker default (`https://ci.viktorbarzin.me/...`)
  resolves to the non-proxied public A record from pods → NAT hairpin →
  intermittent `context deadline exceeded`, silently dropping push events. If
  Woodpecker "repairs" the repo it rewrites the hook back to `ci.viktorbarzin.me`
  — re-apply the in-cluster URL.
- **Repo-scoped secrets must exist on BOTH repos**: pipelines reference
  repo-level secrets (`registry_ssh_key`, `pve_ssh_key`, `CLOUDFLARE_TOKEN`, …).
  When registering a new forge repo for infra, clone the secret set too.
- **Empty commits defeat path filters**: a commit with no changed files makes
  Woodpecker include ALL workflow files (path conditions can't exclude), so every
  repo secret must resolve. Normal commits with real files only compile the
  matching workflows.

Land infra changes by pushing Forgejo master (`homelab work land`; `--now`
starts a Run now and waits for the apply), and verify deploys through the
live cluster state and `homelab ci status`, which reads the last good apply,
rather than trusting a checkmark. `[ci skip]` no longer matters for infra:
no push starts a pipeline. The two remotes have **diverged** (parallel histories under
different SHAs); expect github pushes to reject non-fast-forward and leave them
— never force-push.

### Is infra CI applying? (InfraCIRed, 2026-11-27)

`default.yml`'s `notify-failure` step posts only when a step fails. A pipeline
that ends `error` at lint or config time has no steps, so it posts nothing:
from 2026-11-26 12:08 every repo-82 pipeline did that for a day (infra#226).
Two monitors cover infra CI:

- **Each Scheduled run reports itself** (`scripts/ci-run status`, since
  2026-12-28): green at the end of its apply step or when it skips, red from
  its `notify-failure` step, to the Pushgateway job `infra-ci-status`:
  `infra_ci_red_streak`, `infra_ci_last_success_timestamp_seconds`,
  `infra_ci_last_finished_timestamp_seconds`, `infra_ci_newest_red_pipeline`.
  It also pushes `ci_pending_stacks` and `ci_oldest_pending_seconds`. Alert
  **`InfraCIRed`** (critical) fires on two red Scheduled runs in a row or a
  stack pending for over 2 h; **`InfraCIScheduledRunMissing`** (critical) on
  no report for 2 h, which also covers a run killed or failing at lint time,
  since those report nothing. The `infra-ci-status` CronJob in
  `stacks/ci-pipeline-health` read the same facts from the Woodpecker API
  every 30 minutes until then (48 pods a day). Runbook:
  `docs/runbooks/infra-ci-red.md`.
- **`ci-pipeline-health`** (CronJob in `stacks/ci-pipeline-health`, daily 07:30 UTC, `files/sweep.sh`):
  lists every active Woodpecker repo and reports its failed pipelines of the
  last 24h to Slack and infra#10. Woodpecker returns at most 50 repos a page,
  so the sweep reads pages until one is empty; until 2026-11-27 it read one
  page and never saw repo 82 or 26 other repos. It leaves out repo 1's push
  pipelines, and keeps repo 1's crons.

## Configuration

### GitHub Actions (per-app `.github/workflows/build.yml`)

```yaml
name: build
on:
  push:
    branches: [master]
jobs:
  build:
    runs-on: ubuntu-latest
    timeout-minutes: 20   # never GitHub's six-hour default, see "GitHub Actions minutes"
    permissions:
      contents: write   # svu tag push
      packages: write    # ghcr push
    steps:
      - uses: actions/checkout@v4
      - name: lint + test
        run: make lint test
      - name: svu tag -> Forgejo
        run: |
          VERSION=$(svu next)
          # ... push tag to canonical Forgejo with FORGEJO_GIT_TOKEN
      - uses: docker/setup-buildx-action@v3
      - uses: docker/build-push-action@v6
        with:
          platforms: linux/amd64
          provenance: false
          push: true
          tags: |
            ghcr.io/viktorbarzin/<name>:${{ github.sha }}
            ghcr.io/viktorbarzin/<name>:latest
      # A step, not a job: GitHub bills every job at least a whole minute.
      - name: Trigger Woodpecker deploy
        run: |
          curl -X POST https://ci.viktorbarzin.me/api/repos/<DEPLOY_REPO_ID>/pipelines \
            -H "Authorization: Bearer ${{ secrets.WOODPECKER_TOKEN }}" \
            -d '{"branch":"master","variables":{"IMAGE_TAG":"...","IMAGE_NAME":"..."}}'
```

### GitHub Actions minutes (private repos)

Public repos build free. Private repos share one allowance of 2,000 minutes a
month on the account's GitHub Free plan, reset on the 1st. GitHub rounds every
job up to a whole minute, so a six-second job costs a full minute, and macOS
minutes count ten times.

September 2026 reached 90% of the allowance by the 24th. tv (then f1-stream) used 1,289
minutes: 360 from one test job that hung until GitHub's six-hour default
timeout, and about 330 from one-minute jobs doing a few seconds of work.
tripit used about 340. The template changed in response on 2026-09-24: every
job carries a `timeout-minutes`, and the deploy trigger is a step of the build
job rather than a job of its own. tripit also runs its backend test suite only
in the local `homelab work land` gate, not in CI.

October used all 2,000, and November passed 1,700 by the 26th. By then most
of the minutes went to apps made from app-template, whose separate
lint-and-test job, with Postgres, Playwright and e2e, billed 539 of them. The
rule since 2026-11-26: a private repo's push runs **one job** that lints,
type-checks, builds and pushes the image and triggers the deploy, with
`concurrency: cancel-in-progress`. Unit, HTTP and e2e tests run before a
change lands, as each repo's AGENTS.md says. Public repos such as
viktor/app-template keep their test jobs, because their minutes are free.
app-stack's `template/.github/workflows/build.yml` holds this shape, and
`scripts/workflows.test.ts` checks it. cloud, tv, wealth,
trip-reel and infra-map follow it. tripit keeps its lint and CLI-test job
(decision of 2026-09-24).

December's job logs showed where an image job's minutes still went: exporting
the `type=gha` cache took 30-100 s of every build and saved at most a ~7 s
bun install, and starting a buildx container took 11-20 s. Since 2026-12-27
(`[gh-minutes]` PRs) GitHub's runners build on their own Docker Engine:
setup-buildx runs only on the homelab runner. A template-shaped app starts
its image build in the background, lints, builds and type-checks on the
runner meanwhile, resets the workspace to the commit, waits for the build,
and only then pushes, so a failing check still never reaches ghcr. It keeps
no layer cache on GitHub. Other image workflows read an inline cache back
from their last pushed `:latest` image (`cache-to: type=inline`, no export
time), which keeps apt and pip layers cached. A test, deploy-trigger or
Slack job that billed its own minute is a step of the image job.

Cloud's public `ViktorBarzin/cloud-builder` builds Cloud Projects' private
repos for free minutes. Other repos do not route builds through it: GitHub's
terms limit hosted-runner jobs to the software project of the repo they run
in, and the penalties include disabled repos and account suspension.

### ci-route (plan 2026-12-27, unit 4)

ci-route is one always-on service that a Forgejo webhook calls, with no pod
per push. Until 2026-12-28 each app's `.woodpecker/build.yml` relay started an
infra pipeline per push instead, about 200 pods and 200k node-disk writes a
day. A repo joins with one line
in `stacks/ci-route/repos.txt` and needs no Woodpecker pipeline or token to
build. Stack `stacks/ci-route`, code `ci/route/`,
runbook `docs/runbooks/ci-route.md`.

- **Trigger.** One Forgejo system webhook (`restapi_object.forgejo_push_hook`,
  push events, HMAC-SHA256 in `X-Forgejo-Signature`) posts every push to
  `http://ci-route.ci-route.svc.cluster.local:8080/hooks/forgejo`. The service
  answers at once (Forgejo gives up after 30 s) and routes in the background.
- **Opt-in.** Only repos in `stacks/ci-route/repos.txt` build. A listed repo
  builds `build.yml` on each push to its default branch; a repo that needs
  more keeps `.ci-route.yml` at its root, read at the pushed commit
  (branches, tags, paths, paths-ignore, hosted-only; format in
  `ci/route/rules.py`, globs as Woodpecker's). Tag pushes build only where a
  tag rule matches, so the tags app-stack's release job pushes build nothing.
  Deleted refs and commits marked `[skip ci]` are dropped.
- **Changed files** come from Forgejo's compare of before...after. A new
  branch or a push of more than 15 commits counts as unknown and builds.
- **GitHub repo** comes from the Forgejo repo's push mirror, never from the
  bare name, so `emo/jobs` cannot build `ViktorBarzin/jobs`.
- **Mirror wait.** `workflow_dispatch` builds GitHub's tip, so a route waits
  until GitHub's ref contains the pushed commit (ancestry: compare status
  `identical` or `ahead`). After 10 minutes it posts the mirror's
  `last_error` to Slack, counts `ci_route_mirror_timeouts_total` and
  dispatches nothing.
- **Routing** is `ci_route.route`, as before: GitHub's runners under 1,950
  private minutes, else `runner=homelab` plus the gha-runner pipeline; a run
  already building the tip stops a second dispatch. Routes of one repo,
  workflow, ref and force run one at a time, and a push that arrives while one
  waits joins it.
- **Backstop.** At start and every 20 minutes the service compares each listed
  repo's branch tips with the `head_sha` of GitHub's runs. A tip with no run
  whose changes since the last run match the rules is routed and counted in
  `ci_route_backstop_missed_total` (alert `CIRouteMissedBuild`). Files of
  commits marked `[skip ci]` do not count; a workflow with no run yet builds
  unless it has path rules; a tip whose last route failed is looked at
  again. A failure while reading a push counts as a failed route and posts
  to Slack. Pending
  routes live in memory; this pass is what makes a restart lose nothing. Tag
  builds are not covered.
- **Callers.** `POST /route` (bearer `secret/ci-route/api` `api_token`) routes
  synchronously; `GET /routes?repo=&sha=` returns what happened to a commit
  and its GitHub run. Both are on `https://ci-route.viktorbarzin.me` (LAN
  only) and the Service. `homelab ci watch`, and so `homelab work land`,
  follows that record for a listed repo once the dry run ends. `homelab
  deploy tv` (v0.89) calls `POST /route` for tv's `android.yml` (force
  `hosted-only`) and `server-image.yml`.
- **Homelab runner.** The gha-runner pipeline has its own repo, Forgejo
  `viktor/gha-runner` (private, Woodpecker repo 621, trusted, no pull
  request pipelines). ci-route starts it with the token of `ci-route-bot`, a
  restricted Forgejo account that is a Write collaborator of that repo only
  (`stacks/forgejo-acl`), so the token cannot start an infra pipeline.
  Woodpecker 3.19 has no start-only permission; Write on one private repo is
  the narrowest grant. Repo 621 holds `github_ci_token` and `slack_webhook`
  (`stacks/woodpecker` `ci_repo_secrets`), and the memory-scratch policy
  matches its pods. Infra has no gha-runner pipeline.
- **Homelab sweep.** The pipeline started at dispatch exits once no homelab
  job has waited for 15 seconds, and GitHub can create a job later: on
  2026-12-29 cloud's `build.yml` job came 31 minutes after its run and waited
  with no runner. So every 60 seconds the service lists the unfinished runs
  of each repo it sent to the homelab runner, and starts the gha-runner
  pipeline for a queued `homelab` job when Woodpecker repo 621 has no
  created, pending or running pipeline whose `RUNNER_REPO` is that repo.
  One pipeline at a time per repo serves every waiting job of it, so the
  builder agent's two slots are not filled by one repo. After 3 pipelines
  for one job it stops and posts to Slack. A repo stays watched while it has
  an unfinished run, and for 10 minutes after a homelab route because GitHub
  lists a dispatched run late. The watch list is in memory; after a restart
  the backstop pass adds each repo whose run list holds an unfinished run.
  Log lines `homelab-job-waiting` and `homelab-job-stuck`; counter
  `ci_route_homelab_runner_starts_total`.
- **Dry run.** While `local.dry_run` is on, the service decides and logs every
  route (`would-hosted`, `would-homelab`, `would-already-building`) and
  dispatches nothing. It is off since 2026-12-28.

### Minutes gate and homelab runner (plan 2026-11-26)

The approved plan `docs/plans/2026-11-26-gha-quota-fallback.md` starts every
repo's GitHub workflows from the homelab, and picks GitHub's runners or the
homelab's at run time:

- the ci-route service routes each workflow a push starts
  (`ci_route.route`, source `ci/route/ci_route.py`);
- a public repo, or a private repo under 1,950 private minutes this month,
  dispatches the workflow with `runner=ubuntu-latest`;
- otherwise, or when GitHub refuses the job for billing, it dispatches with
  `runner=homelab` and starts the gha-runner pipeline in `viktor/gha-runner`
  (Woodpecker repo 621);
- `gha-runner` runs on `woodpecker-agent-builder` (`stacks/woodpecker/builder.tf`,
  two slots since 2026-12-26, label `builder=true`) and registers one-shot
  self-hosted runners (image `ghcr.io/viktorbarzin/gha-runner`, source
  `images/gha-runner/`, pinned as `:latest@sha256:<digest>` so Kyverno gives
  the step `IfNotPresent` and a node pulls each build once; the renovate-apps
  job moves the digest, limited by `renovate.json` in `viktor/gha-runner` to
  that one pin, and renovate-bot is a Write collaborator there through
  `stacks/forgejo-acl`) next to a Docker-in-Docker service until no `homelab`
  job of the repo has waited for 15 seconds (90 until 2026-12-26). It starts no
  job after 25 minutes: Woodpecker kills the pipeline at repo 621's 60-minute
  timeout, and a build job may take 30. A job still waiting then goes to the
  next pipeline: the one ci-route started for its own route, or the one the
  homelab sweep starts (ci-route, above). Two pipelines of one repo can
  register a runner for the same job; a runner that gets no job in 60
  seconds is stopped and deregistered.
- the step log holds the runner's console lines and its WARN and ERR trace
  lines. The base image prints the runner's whole trace to stdout, and its INFO
  lines (99% of a job's log, about 10,000 lines) are dropped by
  `gha_runner.py` since 2026-12-28. A job's step output is on GitHub.
- the build scratch of a gha-runner pipeline is in memory, since
  2026-12-27. The Kyverno MutatingPolicy `woodpecker-gha-runner-memory-scratch`
  (`stacks/woodpecker/gha_runner_scratch.tf`) mounts a memory emptyDir at the
  runner's work folder `/home/runner/_work` (checkouts, installs, build
  output; sizeLimit 4Gi) and at Docker-in-Docker's `/var/lib/docker` (images
  and data of workflow service containers; 4Gi). It matches only pods of
  Woodpecker repo 621 whose step is `run-jobs` or `docker`, labels Woodpecker
  sets itself. The emptyDir counts toward the container's memory, so
  run-jobs requests 1536Mi (limit 8Gi) and DinD keeps 1Gi (limit 8Gi). On a
  warm tatkovagradina build the runner pod wrote 52,729 IOs (981 MiB) to
  k8s-node4's root disk on sdc, which etcd shares, and the work folder held
  858 MB; DinD wrote 1 MB, because app builds push to buildkitd. The policy
  fails open: with Kyverno down, both write to node4's root disk again and
  builds still pass. The work folder keeps its default path. Both ways of
  moving it onto the pipeline volume broke builds on 2026-12-26: a symlink
  broke actions/checkout (its credentials are scoped with `includeIf gitdir:`
  on the runner's own path), and a real path (`RUNNER_WORK_FOLDER` in the JIT
  config) broke actions/cache restores such as setup-bun's, because cache
  paths are stored relative to the workspace and `$HOME` has to sit three
  levels above it, as on GitHub's runners. Package caches default to
  `$HOME`, the container's own layer, so the run-jobs step points
  `BUN_INSTALL_CACHE_DIR`, `npm_config_cache` and `XDG_CACHE_HOME` into
  `/home/runner/_work/_cache`: with the work folder alone in memory, bun's
  806 MB install cache still went to node4's disk, and bun copied it into
  `node_modules` across the two file systems instead of hardlinking. Jobs
  inherit the runner's environment. Woodpecker's Kubernetes backend can
  mount only PVCs, hence the policy.
- the builder agent's pipeline volumes are `ci-scratch` (10G claim, no
  quota; "Workspace volumes" below) on the CI nodes. A gha-runner pipeline
  writes about 2 MB to its volume. From 2026-12-26 to 2026-12-27 they were on
  the SAS pool (`proxmox-lvm-sas`, 40G); that cost about 0.9 GB of writes on
  sdd per pipeline to format each new volume (about 14,000 writes in its
  first 25 seconds), and the class's reclaimPolicy Retain kept every volume
  after Woodpecker deleted its claim: 53 Released PVs, 48 GB of the SAS thin
  pool, in 4 hours. A Proxmox CSI class for a short-lived claim needs
  reclaimPolicy Delete. Docker-in-Docker on sdc was the reason for one slot
  until 2026-12-26, and with one slot fallback builds queued for up to 33
  minutes (p90, 2026-12-23..26). DinD pulls Docker Hub images through the
  registry VM's mirror (`10.0.20.10:5000`).
- image builds on the fallback runner go to one shared BuildKit daemon,
  `buildkitd` in namespace `woodpecker` (`stacks/woodpecker/buildkitd.tf`),
  whose layer cache stays on its own 60Gi SAS volume (GC under 40 GB, not
  backed up: rebuildable). A workflow that sees `runner=homelab` points
  `docker/setup-buildx-action` at it (`driver: remote`, `endpoint:
  tcp://buildkitd.woodpecker.svc.cluster.local:1234`) and sets no
  `cache-from`/`cache-to`; on GitHub's runners it builds on the runner's own
  Docker Engine (see "GitHub Actions minutes"). app-stack's template has this
  shape. Before, each fallback build pulled the Actions
  cache over the home internet link and pushed it back, 1-5 minutes per
  image. Only the `run-jobs` step of Woodpecker repo 621 may connect
  (NetworkPolicy `buildkitd`), because the daemon is privileged and its cache
  is shared. If it is down, fallback image builds fail and `BuildkitdDown`
  fires; there is no fallback to DinD.
- the DinD service is `privileged`, which Woodpecker's linter allows only in a
  repo trusted for `security`. The linter checks every file in `.woodpecker/`
  on every pipeline, not only the workflows whose `when` matches, so a repo
  with a privileged step in any file needs `trusted.security=true` for all
  of its pipelines (network and volumes stay untrusted). `viktor/gha-runner`
  (621) carries it. Infra's repos 1 and 82 do not: no infra pipeline is
  privileged, so a privileged step added to infra ends every infra pipeline
  in `error` with `Insufficient trust level to use privileged mode`, and no
  stack applies (infra#226, from when infra held the gha-runner pipeline).
  Woodpecker repo settings are not in Terraform; set them with `PATCH
  /api/repos/<id> {"trusted": {"security": true}}` (`woodpecker_api_token`).

infra and cloud-builder keep their GitHub push triggers: infra builds the
images that repair the cluster, and Cloud dispatches cloud-builder itself.
Every other repo with a GitHub workflow (51 on 2026-11-26) starts its builds
this way. Proven on 2026-11-26: infra-map's push went through ci-route to a
hosted run and its deploy; forced homelab runs built infra-map (110 s) and
cloud's two images (507 s, about three times its hosted time) on
`homelab-*` runners. Not yet seen: GitHub running a self-hosted job while
the $0 budget blocks hosted ones.

The gha-runner pipeline uses `github_ci_token` in Vault `secret/ci/global`, a
copy of `secret/viktor` `github_pat`, to mint just-in-time runner configs.
Viktor chose to reuse it on 2026-11-26. It has every scope, so only
`viktor/gha-runner` (621), a private repo, gets a Woodpecker copy. Rotate both
Vault copies together.

ci-route's routes and gha-runner's `RUNNER_REPO` take a bare name, which means
`ViktorBarzin/<name>`, or `owner/name` for a repo of another owner. The
minutes gate counts the private minutes of the repo's owner: ViktorBarzin's
for a bare name, the organisation's for `owner/name`
(`/orgs/<owner>/settings/billing/usage`), since each owner has its own 2,000
free minutes. Wrongmove (`immovika/realestate-crawler`, Woodpecker repo 7)
was the one routed repo of another owner. It has no Forgejo repo for the
ci-route service to hear, so since 2026-12-28 its `web/` workflows start on
their own GitHub push triggers, on GitHub's runners and immovika's minutes,
with no homelab fallback. Until 2026-12-27 the gate read only ViktorBarzin's
figure, so the crawler forced `--force-homelab` and wrote 140 GB to node disks
in 14 days while immovika had used 43 of its minutes (ADR-0002, amendment of
2026-12-27).

A workflow that can build only on GitHub's runners is routed with force
`hosted-only`: ci-route dispatches it to GitHub under the gate, and when the
minutes are at the gate or GitHub refuses the job it dispatches nothing and
returns `not-routed`, with no Slack alert. Its caller then builds it another
way. tv's `android.yml` is the one user
(since 2026-11-29): the homelab runner has no Android SDK and its job
container has 4 GiB, so `homelab deploy tv --tv` asks for it this way and
builds on the devvm when ci-route says no (tv ADR
2026-11-29-tv-builds-on-github-first). It asks the ci-route service's
`POST /route` (homelab v0.89), and `not-routed` is the no.

Not every route request comes from a push. tv's `server-image.yml` has no
rule in tv's `.ci-route.yml`: `homelab deploy tv --server` asks the
ci-route service's `POST /route` for it (no force, so the minutes gate
applies) when a release needs an image, then waits for the
image on ghcr. In December 2026 the push step built 115 server images for
37 releases (tv ADR 2026-12-27-the-server-image-builds-on-release).

After a hosted dispatch, ci-route watches the run for up to 180 s and says
what it saw in the `route` log: `GitHub lists the dispatched run <id>: <url>`,
then `a GitHub runner took run <id>; the build has started`. If neither line
appears, it says one of two things instead. `the dispatch succeeded, but
GitHub has not listed the run` means GitHub's run list lags the dispatch
(seconds to a minute), not that the build failed to start. `no runner took run
<id>` means the run sits queued. A failed poll is printed and retried. The
pipeline fails only when the dispatch itself fails, so check this log before
dispatching again by hand: an ad-hoc `jq '.workflow_runs[]'` on a run list that
is not there yet errors with `Cannot iterate over null` (infra#275).

A route dispatches nothing when a run of its workflow is already queued or
running at the tip of its ref (same commit, same branch or tag), and logs
`run <id> is already building <sha8>, the tip of <ref>; not dispatching
<workflow> again`. The step then succeeds, so `homelab deploy tv --tv` waits
for that run. `workflow_dispatch` builds the ref's tip, not the pushed
commit, so two pushes seconds apart both built the second commit, and
`homelab deploy tv --tv` right after a push built it again. In December 2026
this happened 31 times and cost about 50 billed minutes, 41 of them in tv.
A finished run does not stop a route, so routing an already built commit
rebuilds it. GitHub lists a dispatched run some seconds late, so a route
first waits while an earlier route of the same repo, workflow and ref (an
infra pipeline started in the last 5 minutes) still runs, and then looks for
the run 3 times, 10 s apart. Only a route that overlaps another one waits;
the wait is about as long as the earlier route takes (25 to 50 s). If
Woodpecker or GitHub does not answer this check, the route logs it and
dispatches as before.

`ci/route/migrate.py <repo>` moves a repo to this flow, and new repos are born
with it: app-stack's template (and so viktor/app-template) has no push trigger,
and `scripts/offinfra-onboard` runs the codemod, which writes the push filters
to `.ci-route.yml`, and prints the `repos.txt` line to add. A repo's push
starts no build until it is listed in `stacks/ci-route/repos.txt`.

To see where the minutes go:

```sh
gh api "/users/ViktorBarzin/settings/billing/usage?year=2026&month=9"  # per repo, per day
gh repo list ViktorBarzin --limit 300 --json name,visibility          # which rows count
```

The usage listing includes public repos as well, fully discounted, so filter
to the private ones before comparing against 2,000.

### Woodpecker deploy pipeline (per-app `.woodpecker/deploy.yml`)

```yaml
when:
  event: manual

# The deploy step only runs kubectl, so the pipeline clones nothing.
skip_clone: true

steps:
  deploy:
    image: bitnami/kubectl:latest   # runs as ci-deploy-<ns> (stacks/woodpecker/repo-accounts.tf)
    commands:
      - '[ -n "$IMAGE_TAG" ] || (echo ''IMAGE_TAG not set: refusing to deploy''; exit 1)'
      - "kubectl set image deployment/app app=${IMAGE_NAME}:${IMAGE_TAG} -n <ns>"
      - "kubectl rollout status deployment/app -n <ns> --timeout=300s"
  notify:
    image: plugins/slack
    when:
      # Failure-only (2026-07-02 policy): CI notifies about failed runs only.
      status: [failure]
```

The deploy reads nothing from the repo, so it clones nothing, and the
`IMAGE_TAG` check is the deploy step's first command, not a step of its own. A
deploy runs one pod, the deploy step; the workspace volume starts no helper
pod (see "Workspace volumes"). With a clone, a separate check and local-path's
two helper pods it ran five, each costing about 1,000 disk writes on a CI
node. The templates (`app-stack`'s
`template/.woodpecker/deploy.yml`, exported to `app-template`, and
`scripts/offinfra-templates/deploy.yml.tmpl`) generate this shape.

### CI/CD secrets sync

A CronJob in the `woodpecker` namespace (ServiceAccount `woodpecker-sync`)
copies keys of `secret/ci/global` from Vault to the Woodpecker API every 6h, each
as a repo secret of only the repos listed in `ci_repo_secrets`
(`stacks/woodpecker/main.tf`), and deletes any global secret.

Each step pod runs as its repo's ServiceAccount (enforced-identity plan, step 4,
2026-11-15). Woodpecker stamps the pod with `woodpecker-ci.org/repo-id` and drops
any label under that prefix a pipeline sets, and the Kyverno MutatingPolicy
`woodpecker-repo-service-account` maps it (`stacks/woodpecker/repo-accounts.tf`):

| repo | ServiceAccount | rights |
|---|---|---|
| infra (Woodpecker repos 82 and 1) | `ci-infra` | cluster-admin; the only account the Vault `ci` role trusts |
| an app that deploys | `ci-deploy-<namespace>` | `woodpecker-ci-deployer` in that namespace: set image on Deployments and CronJobs, rollout, a smoke Job; plus get and patch on the named CronJobs of `ci_deploy_foreign_cronjobs` and the named Deployments of `ci_deploy_foreign_deployments` in other namespaces |
| any other | `default` | none |

Until then every step ran as `default`, bound to cluster-admin and trusted by
the Vault `ci` role. The agent keeps the chart's Role in `woodpecker` only.

Step pods run only on the nodes labelled `woodpecker.viktorbarzin.me/ci-node=true`,
k8s-node2, k8s-node4 and k8s-node5 (`local.ci_nodes` in `stacks/woodpecker/main.tf`, set
on all three agents as `WOODPECKER_BACKEND_K8S_POD_NODE_SELECTOR`). Each node
that runs a step unpacks that step's image onto its root disk, and the
workspace folder (`ci-scratch`) is on the same disk, so fewer nodes means fewer
unpacks on the shared HDD pool. Three nodes, because two (node2 and node4) both
sat at 98-99% memory requests and left every step Pending. When all three are
full on memory requests, a step pod waits Pending. Every pod in the
`woodpecker` namespace, step and service pods included, runs at priority class
`ci` (300000), which Kyverno sets (ADR-0066). A step pod can preempt only
nice-to-have and guest pods, never a critical or user-facing one: at
`tier-3-edge` step pods preempted tv's gateway and recorder on 2026-12-27 and
kept tv down for 20 minutes. The workspace
PVC binds on the node of a pipeline's first pod, the clone step, and every later
step has to follow it there; so in `default.yml` and `drift-detection.yml` the
clone step requests the same memory as the heavy step after it (3Gi and 2Gi),
and the workspace lands where that step fits. Without it, the clone took a
node with room for itself only and the apply step waited there indefinitely. The
claude-agent-service pods use the same two nodes for the same reason
(`claude-agent.viktorbarzin.me/image-node`). This stack applies from a
workstation only (see the `helm_release` comment), so a change to the node
list is applied there before it is pushed.

## Decisions & Rationale

### Why all builds off-infra (ADR-0002)?

- **Breaks the circular dependency** — the images needed to repair the cluster
  no longer live inside it (they're on ghcr, an external registry).
- **Removes build IO + registry push load** from the contended homelab spindle.
- GHA is free on public repos and generous on private; buildx provenance:false
  sidesteps the orphaned-index-children failure class that plagued the
  in-cluster registry.
- **Clean cut** — no in-cluster fallback builds anywhere; one pattern,
  fleet-wide.

### Why ghcr (not push back to Forgejo)?

Forgejo's container registry repeatedly orphaned OCI index children
(2026-04-13/19, 2026-05-04, 2026-06-10) and its retention is not container-aware.
ghcr is external (DR-safe), free for this scale, and has native multi-arch
handling. The Forgejo registry was frozen + emptied (issue #32).

### Why Woodpecker stays for deploy?

`kubectl set image` needs in-cluster access; doing it from GHA would mean
exposing kube-apiserver or a long-lived kubeconfig. In Woodpecker the deploy
step gets its repo's namespace-scoped ServiceAccount and needs no credentials.

### Why `event: manual` on deploy.yml?

The Forgejo→GitHub push-mirror sends raw, tag-less pushes to the GitHub mirror.
If `deploy.yml` fired on `push`, every mirror sync would trigger a deploy with no
image tag. `manual` means only the GHA deploy trigger's explicit API POST (with
`IMAGE_TAG`) deploys.

### Why linux/amd64 only?

The cluster runs on x86_64 nodes only; ARM builds waste time and storage.

## Troubleshooting

### GHA build fails: ghcr push "denied"

The workflow `GITHUB_TOKEN` needs `packages: write` permission and the package
must allow the repo to push. Check the workflow `permissions:` block and the
package's "Manage Actions access" settings.

### Image pull fails: "ErrImagePull" / "ImagePullBackOff"

```bash
# Public image — check the pull-through cache is up
curl http://10.0.20.10:5010/v2/_catalog

# Private image — verify the ghcr-credentials Secret exists in the namespace
kubectl get secret ghcr-credentials -n <namespace>
# It's Kyverno-synced to an allowlist; if missing, the namespace isn't on the
# allowlist in stacks/kyverno/modules/kyverno/ghcr-credentials.tf
```

If the cause is the internal-DNS hairpin (fresh pulls timing out on the public
Forgejo path), see the CoreDNS `viktorbarzin.me` carve-out in
`docs/architecture/networking.md` and `docs/runbooks/registry-vm.md`.

### Deploy didn't happen after a push

Confirm the push was to **master** (feature branches build/deploy nothing).
Check the GHA run reached its deploy trigger (the last step of `build`, or the
`deploy` job in repos onboarded before 2026-09-24), then check Woodpecker received the
manual pipeline (`ci.viktorbarzin.me`, the GitHub-mirror deploy repo). Verify
live with `kubectl rollout status` — not the CI checkmark.

### Woodpecker deploy fails: "YAML: did not find expected key"

Unquoted command with `${VAR}:${VAR}` syntax when a VAR is empty. Quote the
command (see the deploy.yml example above).

## Related

- ADR: `../adr/0002-all-image-builds-off-infra-gha-ghcr.md` — the decision
- [Databases Architecture](./databases.md) — database credentials via Vault
- [Multi-Tenancy](./multi-tenancy.md) — per-user Woodpecker access
- Runbook: `../runbooks/forgejo-registry-breakglass.md` — using the frozen registry
- Runbook: `../runbooks/registry-vm.md` — pull-through cache VM + image-pull debugging
- Onboarding tool: `../../scripts/offinfra-onboard` + `../../scripts/offinfra-templates/`
