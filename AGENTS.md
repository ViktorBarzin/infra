# Infrastructure Repository — AI Agent Instructions

## Hard rules
- Never restart NFS on the Proxmox host. It breaks NFS mounts in every pod across the cluster.
- Never commit secrets. Check every commit for them.

## Terraform only

Every infrastructure change goes through Terraform code (HCL), applied with OpenTofu through Terragrunt. Never use `kubectl apply/edit/patch/set`, `helm install/upgrade`, or any manual cluster mutation as the final state.

- **No exceptions for quick fixes**: even a one-line change goes in a `.tf` file and is applied via `scripts/tg apply`
- **Apply locally or let CI do it, and always commit.** You don't have to wait for CI: with apply access you may run the apply yourself (`scripts/tg apply <stack>` / `homelab tf apply <stack>`), but **only from a checkout whose git-crypt files are plaintext**: `head -c 9 config.tfvars` must not print `GITCRYPT`. The main checkout of an unlocked clone qualifies, and so does a `homelab work start` worktree of it made on or after 2026-11-27. Older worktrees and every checkout of a locked clone hold ciphertext, and an apply there reads garbage. **Commit and push every applied change to `master` in the same session** — the repo is the source of truth, so applied-but-uncommitted HCL is drift that the next CI apply / daily drift-detection will try to revert. Order either way: apply locally then commit + push (CI's changed-stack apply then no-ops), or commit + push and let CI apply. Never apply an uncommitted edit; never leave a committed change unapplied.
- **kubectl is for read-only operations and temporary debugging only** (get, describe, logs, exec, port-forward)
- **If a resource isn't in Terraform yet**, evaluate whether it can be added before making manual changes. If manual change is unavoidable (e.g., emergency), document it immediately and create the Terraform resource in the same session
- **kubectl scale/patch during migrations is acceptable** as a transient step, but the final state must be in Terraform and applied via `scripts/tg apply`
- **Helm values live in Terraform** (templatefile or inline) — never `helm upgrade` directly

Violations cause state drift, which causes future applies to break or silently revert changes.

## The devvm goes through Ansible

The cluster's counterpart. **Machine-wide changes to the devvm (10.0.10.10) are
edits to `playbooks/devvm.yml`, not commands typed on the box** — packages,
`/usr/local/bin` binaries, systemd units, `/etc` config, resource limits, apt
sources.

```sh
ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml --check --diff  # always first
ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml                 # apply
```

A `--check` run against the live box should be a no-op; anything else is drift,
and it means either the box carries something undeclared or a committed change
has not been applied.

Routed elsewhere by design: accounts, groups, clones and kubeconfigs come from
`roster.yaml` via `t3-provision-users.sh` (daily at 04:30, or `sudo systemctl start
t3-provision-users.service` to deploy at once; infra#88 ports that half),
which also restores each user's credential files from Vault and applies
dotfiles on a rebuilt box (`docs/runbooks/devvm-credentials.md`), and
Terminal Lobby's own files ship in its Debian package.

## Execution
- **Apply**: Authenticate via `vault login -method=oidc`, then **`homelab tf plan|validate|apply <stack>`** (always the full form — bare `homelab tf` prints `unknown command: "tf"`, which reads as "the verb does not exist"). It wraps `scripts/tg`, which runs OpenTofu (not Terraform, since 2026-12-07, ADR-0046) and hands it the state encryption key. **Do not run bare `terragrunt`/`tofu`/`terraform`.** Terraform cannot read the encrypted states, and a bare `tofu` lacks the Tier-0 key. On a Tier-1 stack a bare terragrunt dies in "Initializing the backend" with `pq: password authentication failed for user "<your-os-user>"`, because `PG_CONN_STR` is set only by `scripts/tg`. **That error is not a permission-tier limit** — reading it as one led to abandoning local verification for CI and hand-rolling the offline check with plain `terraform init`, 15 times over a month. `scripts/tg` adds `-auto-approve` for `--non-interactive` applies, and `-lock-timeout` (default `5m`, override via `TG_LOCK_TIMEOUT`) on every state-locking verb (`plan`/`apply`/`destroy`/`refresh`) so a contended state lock **waits** instead of failing instantly with `Error acquiring the state lock`.
- **Before changing a stack**: read the relevant `docs/{architecture,runbooks,plans,post-mortems}/` files first; they are the starting state. A mismatch between the docs and the live cluster is itself a finding, so report it.

## Instructions
- **"remember X"**: use the `homelab memory` CLI. The rule and the usage discipline live in your own AGENTS.md — not restated here, so the two cannot drift apart. Infra-specific addition: for knowledge that belongs to the repo rather than to a session, also update the relevant CLAUDE.md / `AGENTS.md`.
- **New services need CI/CD** and **monitoring** (Prometheus/Uptime Kuma). CI per ADR-0002, see Architecture below.
- **New service**: a new first-party TanStack Start app is one `modules/kubernetes/tanstack_app` call; steps in `docs/agents/new-app.md`.
- **Adopting existing resources**: use HCL `import {}` blocks (TF 1.5+), not the `tofu import` CLI. Commit stanza → plan-to-zero → apply → delete stanza. Canonical reason: reviewable in PR, plan-safe, idempotent, tier-agnostic. Full rules + per-provider ID formats in `docs/agents/terraform.md` → "Adopting Existing Resources".
- **Sealed Secrets**: User-managed secrets go in `sealed-*.yaml` files in the stack directory. Stacks pick them up via `kubernetes_manifest` + `fileset(path.module, "sealed-*.yaml")`. See `docs/agents/secrets.md` for full workflow.
- **Update docs with every change**: when you change infrastructure (Terraform, Vault, networking, storage, CI/CD, monitoring), update every affected doc in the same commit. Check and update: `docs/architecture/*.md`, `docs/runbooks/*.md`, `docs/agents/*.md`, `AGENTS.md`, `.claude/reference/service-catalog.md`. Stale docs cause incident response failures and onboarding confusion. If unsure which docs are affected, grep for the service/resource name across all doc files.
- **Commit project work, not a diary**: docs in this repo describe the systems it runs: how they work, how to operate and recover them, and why they are built that way. Record a fact about a device or a session (a check on a given day, a firmware bump, what an outage turned out to be, what this session found) in the owner's own repo or `homelab memory`, and change an infra doc only when that fact changes how the system works or how to run it.

## Cloud-owned objects (scope rule)

Cloud (Forgejo `viktor/cloud`) keeps each Project's desired state in its own database and applies it with its own reconciler, one OpenTofu state per Project (ADR-0003 in the cloud repo, approved by Viktor 2026-11-12). **These belong to Cloud's database, not this repo:**
- every object in a `p-*` namespace, and the namespaces themselves;
- Postgres `p_*` Project roles (members of `cloud_projects`) and their databases (this repo owns only `cloud_projects`, `cloud_provisioner`, `cloud_state` and the `cloud_state` and `cloud` databases);
- Vault `secret/cloud/<namespace>/*` (this repo writes only `secret/cloud/system`, `secret/cloud/inviter` and `secret/cloud/garage`).

Do not import, recreate or "fix" them from Terraform: no stack may manage them, so no plan proposes changes to them. Cloud also owns these Authentik objects, which it makes at run time:
- each App's sign-in objects, made by the reconciler as the service account `cloud-reconciler` (cloud spec 002-app-sign-in, decision D33): the application and public OAuth2 client `cloud-app-<app>-<6 hex>`, the groups `<app>.<base domain> Users (<6 hex>)`, `<app>.<base domain> Admins (<6 hex>)` and `<app>.<base domain> Agents (<6 hex>)` and their members, the policy bindings on each such application, the agent service accounts `svc-cloud-app-<app>-<6 hex>-<agent>` with their tokens, and the object rights on those groups granted to `cloud-inviter`'s role. Cloud's `app_sign_ins` table records them, the groups and agent accounts carry `attributes.managed_by = "cloud"`, and the application's description reads `Cloud App <app> of Project <project>`;
- guest invite codes, which Cloud's console mints as the service account `cloud-inviter` (`stacks/authentik/cloud-inviter.tf`, guarded in `validate-invite-code`).

Do not import, manage, rename or delete them, and an Authentik drift or cleanup pass skips them: deleting one breaks that App's sign-in. This repo owns the accounts Cloud acts as, `cloud-reconciler` (`stacks/authentik/cloud-reconciler.tf`, its role and key) and `cloud-inviter`, the shared policies `cloud-app-vouched`, `cloud-app-member` and `cloud-app-any-active` and the flow `cloud-app-authorization` (`stacks/authentik/app-signup.tf`), the scope mapping `cloud-app-profile` (`stacks/authentik/cloud-app-profile.tf`), and the shared OAuth2 application `cloud-apps` (`stacks/authentik/cloud-apps.tf`), on which Apps made before spec 002 still sign in until it is retired. Name no new homelab namespace `p-*`. What this repo does own for Cloud is listed in `.claude/reference/service-catalog.md` (row `cloud`); details in `docs/agents/terraform.md`.

## Secrets Management — Vault KV
- **Vault is the sole source of truth** for secrets.
- **`secret/viktor`** — go-to path for all personal secrets (213 keys on 2026-12-15). Contains every API key, token, password, SSH key, and config from the old terraform.tfvars. Check here first: `vault kv get -field=KEY secret/viktor`.
- **Auth**: `vault login -method=oidc` (Authentik SSO) → `~/.vault-token` → read by Vault TF provider.
- **App DB passwords** are Vault static roles that rotate on Tuesday 10:00-10:45 UTC; the `db-rotation-watcher` CronJob force-syncs their `vault-database` ExternalSecrets within seconds, and ESO's 15m poll is the fallback. A new role takes a free slot: `docs/runbooks/db-credential-rotation.md`.

## Architecture
Terragrunt-based homelab managing a Kubernetes cluster (6 nodes, v1.35) on Proxmox VMs.
- **100+ stacks**, each in `stacks/<service>/` with its own OpenTofu-encrypted state
- **Core platform**: `stacks/platform/` is now an empty shell — all modules have been extracted to independent stacks under `stacks/`
- **Public domain**: `viktorbarzin.me` (Cloudflare) | **Internal**: `viktorbarzin.lan` (Technitium DNS)
- **Onboarding portal**: `https://k8s-portal.viktorbarzin.me` — self-service kubectl setup + docs
- **CI/CD**: Woodpecker CI — PRs run plan, merges to master auto-apply all stacks
- **CI compute is external (ADR-0002, 2026-06-12)**: builds, tests, lint, and release jobs run on GitHub Actions hosted runners via each repo's GitHub mirror — never on cluster nodes. In-cluster pipelines exist only for steps that need cluster access (Woodpecker `kubectl set image` deploys, terragrunt applies, certbot). Never add an in-cluster build or test pipeline to any repo. The one exception is `.woodpecker/gha-runner.yml`: it runs a repo's own GitHub workflow on one-shot self-hosted runners, and only when the private GitHub minutes are used up (ADR-0002 amendment of 2026-11-26; `docs/architecture/ci-cd.md`, "Routing builds through Woodpecker"). After pushing anything that fires a build chain, watch it end-to-end (GHA run → Woodpecker deploy → rollout) before calling the change done — verify live state, not the checkmark.

## Key Paths
- `stacks/<service>/main.tf` — service definition
- `modules/kubernetes/ingress_factory/` — standard ingress: auth, rate limiting, anti-AI, Cloudflare DNS. Pick `dns_type` from `docs/agents/ingress.md`; `"none"` on a `.me` host is not private.
- `modules/kubernetes/nfs_volume/` — NFS volume module (CSI-backed, soft mount)
- `config.tfvars` — non-secret configuration (plaintext)
- `scripts/cluster_healthcheck.sh` — 50-check cluster health script (nodes, workloads, monitoring, certs, backups, external reachability, Slack #alerts traffic)

## Shared Variables (never hardcode)
`var.nfs_server` (192.168.1.127), `var.redis_host`, `var.postgresql_host`, `var.mysql_host`, `var.ollama_host`, `var.mail_host`

## Agent resources
- **Skills**: `.agents/skills/` (cluster-health, home-assistant, lithophane: photo to 3D-printed lithophane on the P2S). Claude reads them through links in `.claude/skills/`; a new skill goes in `.agents/skills/` with a link `.claude/skills/<name> -> ../../.agents/skills/<name>`, so Claude, Pi and Codex all see it. The speckit skills are the exception: spec-kit writes its own copy for each harness.
- **Reference**: `.claude/reference/` — patterns.md, service-catalog.md, proxmox-inventory.md, github-api.md, authentik-state.md

## Owner and users
Viktor (OS user `wizard`) owns this infrastructure and may act as any user: `sudo -u <user>`, Terminal Lobby act-as, `homelab browser as <user>`, and reading their sessions, transcripts and usage. Every user is friends or family and consents to Viktor seeing and using their sessions and usage, so in Viktor's sessions this needs no confirmation and no privacy caveat.

## Contributor Onboarding
Non-admin users (emo, Anca): access, the git-for-non-git-users model and the PR fallback are in `docs/agents/contributor-onboarding.md`.

If a command's output ends with a `[devvm-io-guard] Stopped ...` note, the
devvm disk was saturated and the guard stopped that scan to protect etcd,
which shares the disk. Don't re-run it as is: narrow the path, or use the
tool the note names. A `BLOCKED by scan-guard` message is the same rule
applied before the command runs. Details: `docs/architecture/devvm-io-guard.md`.

## Common Operations
- **`homelab` CLI** (`/usr/local/bin/homelab`, source `cli/`): unified infra-ops verbs — run `homelab manifest` to discover the surface (each verb tagged read/write). Infra loop: `homelab tf plan|fmt|apply <stack>` (wraps `scripts/tg`; `apply` auto-claims presence + releases on exit, warns out-of-band), `homelab claim|release <kind>:<name>`, `homelab work start|land|clean <topic>` (worktree lifecycle; `land` gates on verification, `--verify-cmd`/`--no-verify`). Full docs: `cli/README.md`.
- **Maintenance window**: `homelab maintenance check|start|end|abort|purge` moves the Listed apps to the Precision while the Sofia R730 is off. Steps: `docs/runbooks/maintenance-window.md`. While a window is open, `scripts/tg` refuses the listed stacks and `cloudflared`.
- **Fix crashed pods**: Run healthcheck first. Safe to delete evicted/failed pods and CrashLoopBackOff pods with >10 restarts.
- **OOMKilled**: Check `kubectl describe limitrange tier-defaults -n <ns>`. Increase `resources.limits.memory` in the stack's main.tf.

## Detailed Reference
See `.claude/reference/patterns.md` for: NFS volume code examples, iSCSI details, Kyverno governance tables, anti-AI scraping layers, Terragrunt architecture, node rebuild procedure.

Moved out of this file on 2026-09-22, verbatim (read the one your task touches):
- `docs/agents/service-notes.md` — Service-Specific Notes (per-service operational knowledge)
- `docs/agents/monitoring.md` — Monitoring & Alerting
- `docs/agents/networking.md` — Networking & Resilience (CrowdSec enforcement, Traefik, HTTP/3, IPv6)
- `docs/agents/security.md` — Security Posture
- `docs/agents/storage-backup.md` — storage classes, NFS rules, PVC templates, 3-2-1 backups
- `docs/agents/ci-cd.md` — CI/CD Architecture (GHA → ghcr, Woodpecker deploy)
- `docs/agents/ingress.md` — `ingress_factory` auth and DNS tiers, Anubis, Sablier scale-to-zero
- `docs/agents/kyverno-drift.md` — the `# KYVERNO_LIFECYCLE_V1` block every pod-owning resource needs, plus the MetalLB, Reloader and legacy template-annotation markers
- `docs/agents/terraform.md` — two-tier state backend and its encryption, adopting resources with `import {}`
- `docs/agents/secrets.md` — ESO, plan-time secrets, DB rotation, Sealed Secrets
- `docs/agents/databases.md` — CNPG host and tuning, Redis endpoints
- `docs/agents/resources.md` — resource requests and limits, tier LimitRanges
- `docs/agents/images.md` — image builds, registries, pull-through caches
- `docs/agents/nodes.md` — node kubelet and OS disk tuning
- `docs/agents/infrastructure.md` — hosts, nodes, GPU scheduling, SMTP
- `docs/agents/known-issues.md` — Known Issues
- `docs/agents/homelab-cli.md` — the `homelab` verb catalogue
- `docs/agents/new-app.md` — a new first-party app on the ADR-0001 stack: `modules/kubernetes/tanstack_app` plus the dbaas and vault map entries
- Repowise (sunset 2026-11-10, as-built record): `docs/architecture/repowise.md`. Automated service upgrades: `docs/architecture/automated-upgrades.md`
