# Infrastructure repository: agent instructions

## Hard rules
- Never restart NFS on the Proxmox host. It breaks NFS mounts in every pod across the cluster.
- Never commit secrets. Check every commit for them.

## Terraform only

Every infrastructure change is HCL, applied with OpenTofu through Terragrunt, even a one-line fix. The final state never comes from `kubectl apply/edit/patch/set`, `helm install/upgrade` or any manual cluster mutation; that causes drift, and the next apply breaks or silently reverts it.

- **kubectl** is for reads and temporary debugging (get, describe, logs, exec, port-forward). `kubectl scale/patch` is fine as a transient migration step; the final state still lands in Terraform.
- **Helm values** live in Terraform (templatefile or inline).
- **A resource not yet in Terraform**: weigh adding it before any manual change. If an emergency forces a manual change, document it at once and create the Terraform resource in the same session.
- **Apply and commit together.** Apply yourself (`homelab tf apply <stack>`) or commit, push and let CI apply. Once a stack change is on master, let CI apply it and wait with `homelab ci watch <sha>`; `homelab tf apply` refuses while a pipeline for master's commit is applying that stack. Either way, every applied change is on `master` in the same session, and every committed change gets applied. Never apply an uncommitted edit.
- **Apply only from plaintext**: `head -c 9 config.tfvars` must not print `GITCRYPT`. The main checkout of an unlocked clone and `homelab work start` worktrees made on or after 2026-11-27 qualify; older worktrees and locked clones hold ciphertext.

## Running Terraform
- Run `vault login -method=oidc`, then `homelab tf plan|validate|apply <stack>`. Bare `homelab tf` (or `homelab <group> --help` for any group) lists the verbs.
- It wraps `scripts/tg`, which runs OpenTofu with the state encryption key, `PG_CONN_STR`, `-lock-timeout` (default `5m`, `TG_LOCK_TIMEOUT`) so a held lock waits, and `-auto-approve` for `--non-interactive`. A `--non-interactive` apply plans first and skips the apply when the plan has no changes, so an unchanged stack writes no new state; with changes it applies the saved, encrypted plan, so the stack is planned once (`scripts/tg-plan-gate.sh`; `TG_PLAN_GATE=0` forces a plain apply). Never run bare `terragrunt`, `tofu` or `terraform`: Terraform cannot read the encrypted states, and bare `tofu` lacks the Tier-0 key and `PG_CONN_STR`.
- On a Tier-1 stack, bare terragrunt fails in "Initializing the backend" with `pq: password authentication failed for user "<your-os-user>"`. **That error means you skipped `scripts/tg`, not that your permission tier is too low.** Misreading it led agents to abandon local verification 15 times in a month.
- **Before changing a stack**, read its `docs/{architecture,runbooks,plans,post-mortems}/` files: they are the starting state. Report any mismatch between them and the live cluster as a finding.

## The devvm goes through Ansible
Machine-wide devvm changes (packages, `/usr/local/bin`, systemd units, `/etc`, resource limits, apt sources) are edits to `playbooks/devvm.yml`:

```sh
ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml --check --diff  # always first
ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml                 # apply
```

`--check` against the live box should be a no-op; any change it shows is drift (something undeclared on the box, or a committed change not applied). Every playbook runs on the one Ansible that `devvm.yml` pins in `devvm_ansible_packages`, in the `/opt/ansible` venv behind `/usr/local/bin/ansible*`; check every playbook from a scratch venv before bumping it. Accounts, groups, clones, kubeconfigs, credential restores and dotfiles come from `roster.yaml` through `t3-provision-users.sh` instead (daily 04:30, or `sudo systemctl start t3-provision-users.service`; `docs/runbooks/devvm-credentials.md`). Terminal Lobby's files ship in its Debian package.

## Changing the repo
- **New service**: needs CI/CD (ADR-0002, below) and monitoring (Prometheus or Uptime Kuma). A first-party TanStack Start app is one `modules/kubernetes/tanstack_app` call: `docs/agents/new-app.md`.
- **Adopting existing resources**: HCL `import {}` blocks, never the `tofu import` CLI. Commit the stanza, plan to zero, apply, delete the stanza. Rules and ID formats: `docs/agents/terraform.md`, "Adopting Existing Resources".
- **Sealed Secrets**: user-managed secrets go in `sealed-*.yaml` in the stack directory, picked up by `kubernetes_manifest` over `fileset(path.module, "sealed-*.yaml")`. Workflow: `docs/agents/secrets.md`.
- **Docs move with the change.** Every infra change updates each affected doc in the same commit: `docs/architecture/`, `docs/runbooks/`, `docs/agents/`, `AGENTS.md`, `.claude/reference/service-catalog.md`. Grep for the service name to find them.
- **Docs describe systems, not sessions**: how a system works, how to run and recover it, why it is built that way. A dated fact (a check, a firmware bump, an outage finding) goes to `homelab memory` or the owner's repo, and changes an infra doc only when it changes how the system works or runs. Repo knowledge that every session needs goes in this file.

## Cloud-owned objects (scope)
Cloud (`viktor/cloud`, ADR-0003 there) owns, in its own database and reconciler:
- every `p-*` namespace and everything in it;
- Postgres `p_*` Project roles and their databases;
- Vault `secret/cloud/<namespace>/*`;
- each App's Authentik sign-in objects, made by the reconciler as the service account `cloud-reconciler` (cloud spec 002-app-sign-in, decision D33): the application and public OAuth2 client `cloud-app-<app>-<6 hex>`, the groups `<app>.<base domain> Users (<6 hex>)`, `Admins (<6 hex>)` and `Agents (<6 hex>)` and their members, the policy bindings on each such application, the agent service accounts `svc-cloud-app-<app>-<6 hex>-<agent>` with their tokens, and the object rights on those groups given to `cloud-inviter`'s role. Cloud's `app_sign_ins` table records them, the groups and agent accounts carry `attributes.managed_by = "cloud"`, and the application's description reads `Cloud App <app> of Project <project>`;
- Authentik guest Invitations minted by `cloud-inviter`.

No stack imports, recreates or "fixes" these, an Authentik drift or cleanup pass skips them (deleting one breaks that App's sign-in), and no new homelab namespace is named `p-*`. This repo owns the accounts Cloud acts as, `cloud-reconciler` (`stacks/authentik/cloud-reconciler.tf`, its role and key) and `cloud-inviter`, the shared policies `cloud-app-vouched`, `cloud-app-member` and `cloud-app-any-active` and the flow `cloud-app-authorization` (`stacks/authentik/app-signup.tf`), the scope mapping `cloud-app-profile` (`stacks/authentik/cloud-app-profile.tf`) and the shared OAuth2 application `cloud-apps` (`stacks/authentik/cloud-apps.tf`), on which Apps made before spec 002 sign in until it is retired. The rest it owns for Cloud: `docs/agents/terraform.md` and the `cloud` row of `.claude/reference/service-catalog.md`.

## Secrets
- Vault is the only source of truth. `secret/viktor` holds the personal secrets (API keys, tokens, passwords, SSH keys); look there first: `vault kv get -field=KEY secret/viktor`.
- App DB passwords are Vault static roles rotating Tuesday 10:00-10:45 UTC; `db-rotation-watcher` re-syncs their ExternalSecrets within seconds. A new role takes a free slot: `docs/runbooks/db-credential-rotation.md`.

## Architecture
- Kubernetes (6 nodes, v1.35) on Proxmox VMs; 100+ stacks in `stacks/<service>/`, each with its own encrypted state. `stacks/platform/` is an empty shell.
- Domains: public `viktorbarzin.me` (Cloudflare), internal `viktorbarzin.lan` (Technitium). kubectl onboarding: `https://k8s-portal.viktorbarzin.me`.
- Woodpecker applies infra master hourly (the Scheduled run at :00) or at once on request (`homelab ci run`, `homelab work land --now`); a push starts nothing (ADR-0064). `homelab ci status` says whether a commit is applied.
- **CI compute is external (ADR-0002).** Builds, tests, lint and releases run on GitHub Actions through each repo's GitHub mirror. In-cluster pipelines only do steps that need the cluster (deploys, applies, certbot); add no build or test pipeline in the cluster. The one exception, the gha-runner pipeline (Forgejo `viktor/gha-runner`), runs GitHub workflows on self-hosted runners once private minutes run out (`docs/architecture/ci-cd.md`).
- After a push that fires a build chain, watch it through (GHA run, Woodpecker deploy, rollout) and check the live state.

## Key paths and variables
- `stacks/<service>/main.tf`: service definition. `config.tfvars`: non-secret config.
- `modules/kubernetes/ingress_factory/`: standard ingress (auth, rate limits, anti-AI, Cloudflare DNS). Pick `dns_type` from `docs/agents/ingress.md`; `"none"` on a `.me` host is not private.
- `modules/kubernetes/nfs_volume/`: CSI-backed NFS volumes.
- `scripts/cluster_healthcheck.sh`: the 50-check cluster health script.
- Use the shared variables, never literals: `var.nfs_server`, `var.redis_host`, `var.postgresql_host`, `var.mysql_host`, `var.ollama_host`, `var.mail_host`.

## Operations
- **`homelab` CLI** (source `cli/`): `homelab manifest` lists every verb, tagged read or write. `homelab tf apply` claims presence for you. Docs: `cli/README.md`, `docs/agents/homelab-cli.md`.
- **Maintenance window** (Sofia R730 off): `homelab maintenance check|start|end|abort|purge|drill`. While it is open, `scripts/tg` and `first-party-deploy` refuse to run. During `drill trial` they refuse nothing; during `drill app` or `drill nice-to-have`, only the stacks and deploys of the moved namespaces. `docs/runbooks/maintenance-window.md`.
- **Kubernetes node drain or reboot**: `homelab node drain|test-reboot|uncordon <node>`, never bare `kubectl drain` or an ssh reboot: it refuses when a critical or user-facing pod would go Pending and switches CNPG and Vault primaries off first.
- **Site routers** (Router apply, GLOSSARY.md): nothing applies router configuration on a schedule. After landing a change to `scripts/sofia-flint/`, `scripts/london-flint/` or `scripts/site-agent/`, or after a router firmware upgrade, run `homelab router apply <sofia|london|all>` (admins; it claims `host:flint-<site>` and prints every change).
- **Proxmox host restart**: `homelab restart check|status|quiet|rehearse` (`docs/runbooks/proxmox-host-restart.md`). The Cold-start controller in the cluster holds and releases the apps after every Cold start, planned or not, so a restart runs no hold or release (ADR-0068, `docs/architecture/cold-start.md`). Every namespace a stack creates carries a `restart-group` label (`1-critical`, `2-user-facing`, `3-nice-to-have`), which also sets its pods' priority class (ADR-0066).
- **Crashed pods**: run the healthcheck first. Evicted or failed pods, and CrashLoopBackOff pods past 10 restarts, are safe to delete.
- **OOMKilled**: read `kubectl describe limitrange tier-defaults -n <ns>`, then raise `resources.limits.memory` in the stack's `main.tf`.
- **`build-gate: waiting, ...`** on a command's stderr: the build gate holds an agent's heavy build or test until one of 3 slots frees; it starts by itself, so wait for it instead of killing and retrying, and never start the same build twice. `build-gate status` shows the holders. `docs/architecture/devvm-build-gate.md`.
- **`[devvm-io-guard] Stopped ...`** or **`BLOCKED by scan-guard`**: the guard protected etcd's disk. Narrow the path or use the tool the note names; never re-run as is. `docs/architecture/devvm-io-guard.md`.

## Owner and users
Viktor (OS user `wizard`) owns this infrastructure and may act as any user (`sudo -u`, Terminal Lobby act-as, `homelab browser as`) and read their sessions, transcripts and usage. Every user is friends or family and consents, so in Viktor's sessions this needs no confirmation and no privacy caveat. Non-admin contributors (emo, Anca): `docs/agents/contributor-onboarding.md`.

## Agent resources
- Skills live in `.agents/skills/` (cluster-health, home-assistant, lithophane). A new skill goes there with a link `.claude/skills/<name> -> ../../.agents/skills/<name>`, so Claude, Pi and Codex all see it. The speckit skills are the exception: spec-kit writes a copy per harness.
- `.claude/reference/`: patterns.md (NFS examples, Kyverno tables, anti-AI layers, Terragrunt layout, node rebuild), service-catalog.md, proxmox-inventory.md, github-api.md, authentik-state.md.

## Reference docs (read the one your task touches)
`docs/agents/`:
- `service-notes.md`: per-service operational notes
- `monitoring.md`: monitoring and alerting
- `networking.md`: CrowdSec, Traefik, HTTP/3, IPv6
- `security.md`: security posture
- `storage-backup.md`: storage classes, NFS rules, PVC templates, backups
- `ci-cd.md`: GHA to ghcr, Woodpecker deploys
- `ingress.md`: `ingress_factory` auth and DNS tiers, Anubis, Sablier
- `kyverno-drift.md`: the `# KYVERNO_LIFECYCLE_V1` block every pod-owning resource needs, and the other drift markers
- `terraform.md`: state backend and encryption, `import {}`, Cloud's objects
- `secrets.md`: ESO, plan-time secrets, DB rotation, Sealed Secrets
- `databases.md`: CNPG and Redis
- `resources.md`: requests, limits, tier LimitRanges
- `images.md`: image builds, registries, pull-through caches
- `nodes.md`: kubelet and OS disk tuning
- `infrastructure.md`: hosts, nodes, GPU scheduling, SMTP
- `known-issues.md`: known issues
- `homelab-cli.md`: the `homelab` verb catalogue
- `new-app.md`: a new first-party app on `tanstack_app`
- `loops.md`: periodic work as a Loop (`modules/kubernetes/loop`), its alerts and runbook

Also `docs/architecture/automated-upgrades.md` (automated service upgrades) and `docs/architecture/repowise.md` (sunset 2026-11-10).
