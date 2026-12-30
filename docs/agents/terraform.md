# Terraform: adopting resources and the state backend

Moved verbatim from the repo's agent instruction files (`AGENTS.md`, `.claude/CLAUDE.md`) on 2026-09-22, when the two merged into one root `AGENTS.md`. Related as-built docs: `docs/architecture/overview.md`.

## Adopting Existing Resources — Use `import {}` Blocks, Not the CLI

When bringing a live cluster/Vault/Cloudflare resource under Terraform management, use an HCL `import {}` block (Terraform 1.5+). Do **NOT** use `tofu import` on the CLI for anything landing in this repo — the CLI path leaves no audit trail and makes multi-operator adoption fragile.

**Canonical workflow:**

1. Write the `resource` block that matches the live object.
2. In the same stack, add an `import {}` stanza naming the target and the provider-specific ID:
   ```hcl
   import {
     to = helm_release.kured
     id = "kured/kured"  # Helm ID format: <namespace>/<release-name>
   }

   resource "helm_release" "kured" {
     name       = "kured"
     namespace  = "kured"
     repository = "https://kubereboot.github.io/charts/"
     chart      = "kured"
     version    = "5.7.0"
     # ... values matching the live release
   }
   ```
3. `scripts/tg plan` — every change it proposes is real divergence between HCL and live state. Iterate on values until the plan is **0 changes**.
4. `scripts/tg apply` — the import runs alongside whatever zero-change apply you have. If your plan is 0 changes, this commits only the state-ownership transfer.
5. After the apply lands cleanly, **delete the `import {}` block** in a follow-up commit. The resource is now fully TF-owned and the stanza would be a no-op that clutters diffs.

**Why `import {}` and not `tofu import`:**

- Reviewable in PRs before any state mutation. The CLI path is an out-of-band action nobody sees.
- Plan-safe: the `import` plan step shows the exact object being adopted. Mistyped IDs or the wrong resource address are caught before apply, not after.
- Survives state backend changes (Tier 0 local vs Tier 1 PG) transparently — both work identically from the operator's perspective because both use `scripts/tg`.
- Re-runnable: if the apply fails partway through, the `import {}` block is idempotent. The CLI path's state mutation is not.

**Finding the provider-specific ID:** each provider has its own convention.
| Resource | ID format | Example |
|---|---|---|
| `helm_release` | `<namespace>/<release-name>` | `kured/kured` |
| `kubernetes_manifest` | `{"apiVersion":"...","kind":"...","metadata":{"namespace":"...","name":"..."}}` | (pass as HCL object literal) |
| `kubernetes_<kind>_v1` | `<namespace>/<name>` for namespaced, `<name>` for cluster-scoped | `kube-system/coredns` |
| `authentik_provider_proxy` | provider UUID | `0eecac07-97c7-443c-...` |
| `cloudflare_dns_record` (provider v5; `cloudflare_record` on v4) | `<zone-id>/<record-id>` | `abc123/def456` |
| `cloudflare_zone_setting` | `<zone-id>/<setting-id>` | `abc123/http3` |

## Objects Terraform must not own: Cloud's Projects

Cloud's reconciler (Forgejo `viktor/cloud`, ADR-0003 there, approved by Viktor on 2026-11-12) creates and destroys Projects on this cluster with its own OpenTofu, one state per Project in the `cloud_state` database, never in `terraform_state`. Its objects are owned by Cloud's database:

| Where | Cloud-owned | Owned by this repo |
|---|---|---|
| Kubernetes | `p-*` namespaces and everything in them, including the RoleBinding to `cloud-reconciler-project` | `stacks/cloud`: namespace `cloud`, the console and reconciler Deployments, their service accounts, the ClusterRoles, the admission policies, Calico tier `cloud` and its policy. `stacks/kyverno`: the rule that keeps `tls-secret` and `registry-credentials` out of Project namespaces |
| Postgres (`pg-cluster-v18`) | `p_*` Project roles (members of `cloud_projects`) and their databases | `stacks/dbaas`: `cloud_projects`, `cloud_provisioner`, `cloud_state`, databases `cloud_state` and `cloud`, the pg_hba rules |
| Authentik | each App's sign-in objects, which the reconciler makes as `cloud-reconciler` (cloud spec 002-app-sign-in, D33): the application and public OAuth2 client `cloud-app-<app>-<6 hex>`, the groups `<app>.<base domain> Users (<6 hex>)`, `Admins (<6 hex>)` and `Agents (<6 hex>)` and their members, the policy bindings on those applications, the agent service accounts `svc-cloud-app-<app>-<6 hex>-<agent>` and their tokens, and the object rights on those groups given to `cloud-inviter`'s role; Cloud's `app_sign_ins` table records them, and the groups and agent accounts carry `attributes.managed_by = "cloud"`. Guest invite codes and onboarding: the console mints Invitations as `cloud-inviter` (app-kit K5), and adds an account to Cloud Users and Cloud Email Vouched as the same account (`cloud users add`). The reconciler holds the `cloud-reconciler` key; the console holds the `tanstack_app` module's reader and approver tokens and the `cloud-inviter` token, which this repo creates | `stacks/authentik/cloud-reconciler.tf`: the service account `cloud-reconciler`, its role and key (alone at `secret/cloud/reconciler-authentik`, field `token`). `stacks/authentik/app-signup.tf`: the shared policies `cloud-app-vouched`, `cloud-app-member` and `cloud-app-any-active` and the flow `cloud-app-authorization` each App's objects use. `stacks/authentik/cloud-app-profile.tf`: the scope mapping `cloud-app-profile`, which sends an App only the groups bound to its application. `stacks/authentik/cloud-apps.tf`: the shared OAuth2 provider and application `cloud-apps` that Apps made before spec 002 sign in through, its binding, and `secret/cloud/system` (carrying over Cloud's hand-written M5 keys). `stacks/authentik/cloud-inviter.tf`: `cloud-inviter` (role `add_invitation`, plus global `view_user` and add-to-group on Cloud Users and Cloud Email Vouched for onboarding), its token in `secret/cloud/inviter`, the group Cloud App Guests, and the deny stage on `invitation-enrollment`; `validate-invite-code` guards its codes. `stacks/cloud`: the console's application `cloud`, its groups Cloud Users and Cloud Operators, the CLI's client `cloud-cli`, and the scope mapping `cloud: email (verified when vouched for)` both send |
| Vault | `secret/cloud/<namespace>/*` | `stacks/vault/cloud.tf`, and `secret/cloud/system`, `secret/cloud/inviter` and `secret/cloud/reconciler-authentik` (the `cloud-reconciler` key, field `token`, read only by the reconciler's ExternalSecret `cloud-reconciler-authentik` into `AUTHENTIK_TOKEN_FILE`; to rotate it, first delete the `cloud-reconciler` token in Authentik (`DELETE /api/v3/core/tokens/cloud-reconciler/`), then taint `module.cloud_reconciler_token.terraform_data.token` and apply, with no `data_json_wo_version` bump; a taint alone keeps the old key, since `modules/authentik/api_token` PATCHes a token that exists; runbook, "The reconciler's Authentik key") from `stacks/authentik`, `secret/cloud/garage` (the Garage admin token for Cloud Buckets) from `stacks/garage` |

Rules: never write an `import {}` block, a data source loop or a resource for a Cloud-owned object; never delete one by hand to "clean up drift" (Cloud would recreate it, or a Project would break). No state holds them, so no plan proposes changes to them; keep it that way. **Authentik:** Cloud's runtime objects there are each App's sign-in objects (the row above; the reconciler makes them as `cloud-reconciler`) and guest Invitations made as `cloud-inviter` (app-kit K5). Never manage, import or delete them here: an Authentik drift or cleanup pass skips every `cloud-app-*` application and client, every group named `<host> Users|Admins|Agents (<6 hex>)`, every `svc-cloud-app-*` account, every group or account with `attributes.managed_by = "cloud"` and the bindings on those applications, since deleting one breaks that App's sign-in. Every App made before spec 002 has an oauth2-proxy on `cloud-apps`, bound to a policy that admits every active account except `guest` and service accounts, and admits only the App's email allowlist. The access guard (`stacks/authentik/app-access-guard.tf`) lists `cloud-apps` in `app_access_exempt` for that reason. A cluster-wide audit that lists live objects must skip the `cloud.viktorbarzin.me/managed=true` namespaces. No homelab namespace may be named `p-*`, because the reconciler's admission policy treats that prefix as Cloud's.

Apply order for the Cloud pieces from a fresh start: `dbaas` (roles must exist before Vault's static roles rotate them), then `vault` (static roles, policies, and CI's write grants on `secret/cloud/system`, `secret/cloud/inviter`, `secret/cloud/reconciler-authentik`, `secret/garage` and `secret/cloud/garage`), then `garage` (the S3 store for Buckets; it writes `secret/cloud/garage`), then `authentik` and `cloud`. M5 keeps that order (`docs/runbooks/cloud.md`, "Apply M5"). Before the first `cloud` apply with the console (M4), seed `secret/cloud-console` (`docs/runbooks/cloud.md`).

## Providers: each stack gets only the ones its code uses

The root `terragrunt.hcl` pins the eight shared providers in `local.provider_pins` (kubernetes, helm, vault, cloudflare, authentik, kubectl, proxmox, forgejo; Renovate owns each pin). For each stack, `scripts/stack-providers` reads its `.tf` files, the `generate` blocks in its `terragrunt.hcl` and every local module it calls, and lists the providers named by a `resource`, `data`, `ephemeral` or `provider` block. The root generates `required_providers` and `provider` blocks for those only, and `cloudflare_provider.tf` (whose key comes from Vault, so it brings vault along) only where Cloudflare is used. Using a new provider in a stack needs no declaration: the next plan picks it up. A provider outside the eight goes in an `*_override.tf` generate block, as `stacks/backup-mx` adds OCI. Tests: `python3 scripts/stack_providers_test.py`.

## Provider credentials: ephemeral reads, never data sources

Terraform saves every data source in state, with all of its attributes. A `data "vault_kv_secret_v2"` therefore puts a copy of the whole Vault path in the state, not only the key that the stack uses. Until 2026-12-06 the root `terragrunt.hcl` read all of `secret/platform` this way for the Cloudflare API key, so every state held a copy of `secret/platform`.

Rules:

- **A provider credential comes from `ephemeral "vault_kv_secret_v2"`.** Terraform (1.10 and later) does not save ephemeral values in the plan or the state. Use it as `ephemeral.vault_kv_secret_v2.<name>.data["<key>"]` in the `provider` block. The root `cloudflare_provider.tf` (`cf_platform`), every `provider "authentik"` block, `stacks/forgejo-acl`, `stacks/opnsense` and `stacks/devvm` use this pattern.
- **vault provider 5.13 cannot open a path that holds a null value ephemerally.** The plan fails with `Value Conversion Error ... cannot construct attr.Type from <nil>`. `secret/viktor` holds one. `ephemeral "vault_generic_secret"` on the data path (`secret/data/viktor`) opens it; its `data_json` is the secret's data. `stacks/infra` configures its Proxmox provider this way, and `stacks/dbaas` reads its MySQL user passwords this way. Check a path with `vault kv get -format=json secret/<path> | jq '[.data.data[] | type] | unique'`.
- **An ephemeral value goes only to a provider block, a `locals` value, a write-only argument (`*_wo`), another ephemeral block, a variable or module output with `ephemeral = true`, or a provisioner.** Terraform refuses it in a normal resource argument, a data source argument, `for_each` and `count`. `stacks/rbac` reads its control-plane SSH key this way and passes it to the module as a variable with `ephemeral = true`, which feeds only `connection` blocks.
- **A secret that a resource needs goes into a write-only argument when the resource has one.** Examples: `password_wo` on `vault_database_secret_backend_connection`, `oidc_client_secret_wo` on `vault_jwt_auth_backend` (both in `stacks/vault`). A write-only value is sent only when its `*_wo_version` changes. After you change the value in Vault, increment the version and apply.
- **New code does not read a whole KV path into state.** If a resource argument needs a Vault value and the resource has no write-only argument, use an ExternalSecret (`docs/agents/secrets.md`). A `data "vault_kv_secret_v2"` is the last choice; read a path that holds only the keys the stack needs. A secret the stack generates goes through `modules/vault/generated_secret` (ephemeral `random_password` into `data_json_wo`); recipe in `docs/agents/secrets.md`, "Secrets in stacks".
- **A stack that needs a non-secret field of `secret/platform` in a resource or a `for_each` (for example `k8s_users`) reads only that field with `modules/vault/kv_field`.** `stacks/vault`, `stacks/external-secrets`, `stacks/rbac` and `stacks/cloudflared` do this (`docs/agents/secrets.md`). `stacks/k8s-dashboard` reads the user map from the ConfigMap `k8s-portal/k8s-user-roles`, which `stacks/rbac` writes from `k8s_users`. Some stacks (`stacks/authentik`) still declare their own `data "vault_kv_secret_v2" "platform"`, which saves the whole path. Do not reuse `cf_platform`: it is ephemeral.

A data source removed from the configuration stays in the state until the next apply of that stack. `homelab tf apply <stack> -refresh-only` writes the state without it and changes no resource.

## Reading live objects across every namespace

A stack that derives something from objects in every namespace (Ingress
hosts, IngressRoutes, Middlewares, Services) reads them with
`modules/kubernetes/live_objects`: one `kubectl get <resource> --all-namespaces`
per kind through `data "external"`, given the stack's `var.kube_config_path`.
Do not loop `data "kubernetes_resources"` over the namespaces: it reads one
namespace per data source (provider 3.3.0 lists only `default` when namespace
is omitted or empty), and each read costs about 2 s. Over 192 namespaces that
was 75 s of each `cloud` apply and 576 reads per `cloudflared` plan, until
2026-12-27 (`cloud`, `cloudflared`, `traefik` and `metallb` use the module
since). The module's objects are the API's JSON, so a field an object does not
set is absent rather than null: read fields through `try()` or `can()`. In a
`tofu test`, replace the call with `override_module { target = module.<name>
outputs = { objects = { <resource> = [...] } } }` (`stacks/metallb`).

## Stack state: two-tier backend, encrypted by OpenTofu
- **Tier 0 (bootstrap)**: Local state, encrypted by OpenTofu and committed to git as `state/stacks/<stack>/terraform.tfstate.tofu`. Stacks: `infra`, `platform`, `cnpg`, `vault`, `dbaas`, `external-secrets`. These must exist before PG is reachable.
- **Tier 1 (everything else)**: PostgreSQL backend (`pg`) on the CNPG cluster `pg-cluster-v18`, reached at `10.0.20.200:5432/terraform_state` (the `postgresql-lb` MetalLB address) with `sslmode=require`. pg_hba refuses any connection to `terraform_state` without TLS (`hostnossl terraform_state all all reject`, `local.pg_cluster_v18_pg_hba` in `stacks/dbaas`, ADR-0046), so a checkout whose `scripts/tg` predates 2026-12-06 fails with `pg_hba.conf rejects connection ... no encryption` until it is rebased on master. The CNPG certificate has no IP SAN, so `verify-full` is out of scope. Native `pg_advisory_lock` for concurrent safety. Each stack gets its own PG schema. **Lock contention is non-fatal**: `scripts/tg` passes `-lock-timeout` (default `5m`) so a contended lock waits rather than hard-failing — this was the #1 cause of infra CI failures (a Woodpecker-killed run's unreaped PG lock, a concurrent local apply, or the daily drift `plan`; Tier-1 stacks have no Vault advisory-lock skip to fall back on, unlike Tier-0).
- **Auth**: `scripts/tg` auto-fetches PG credentials from Vault (`database/static-creds/pg-terraform-state`). Humans use `vault login -method=oidc`, agents use K8s auth (role: `terraform-state`, namespace: `claude-agent`). Only admins, `ci` and `terraform-state` can read that login; `eso-reader` denies it, and the shared read-only `tf_state_reader` login was dropped on 2026-12-06 (ADR-0046).
- **Plans from the claude-agent-service pod**: the pod has no `<repo>/config`, so `scripts/tg` writes one when it runs inside a pod (`KUBERNETES_SERVICE_HOST` set, service-account token readable, no `config` yet). It points at the in-cluster API and names the token and CA files instead of copying them. The pod's ServiceAccount `claude-agent` reads every object a plan refreshes through the ClusterRole `claude-agent-plan-read` (get, list and watch on all resources, `stacks/claude-agent-service/main.tf`). The devvm and CI write their own `config` first, so the step does not run there.
- **Tier 0 workflow**: `git pull` → `scripts/tg plan` → `scripts/tg apply` → `git push`. `scripts/tg` installs the committed state before the run and commits the new encrypted state after an apply.
- **Tier 1 workflow**: `vault login -method=oidc` → `scripts/tg plan` → `scripts/tg apply`. No git commit needed — PG is authoritative.
- **Tier detection**: Defined in `terragrunt.hcl` (`locals.tier0_stacks`), `scripts/tg`, and `scripts/state-sync`. All three share the same list.
- **Fallback**: If PG is down, Tier 0 local state can bring it back (`scripts/tg apply` in `dbaas` stack). Tier 1 ops are blocked until PG recovers.
- **Backups of Tier-1 state**: the nightly `dbaas/postgresql-backup` job pipes the `terraform_state` dump through `age` to the offline recipient in `state/age-recipient.txt` (`per-db/terraform_state/dump_*.dump.age`). Only the offline identity (Vaultwarden "sops age offline recovery key", the emergency kit) opens it. The nightly etcd snapshots (`backup-etcd` in `stacks/infra-maintenance`) encrypt to the same recipient, so a new key means applying both stacks (`docs/runbooks/git-crypt-rekey.md`). Restore: `docs/runbooks/restore-postgresql.md`.
- **CI lint (ADR-0046)**: `scripts/check-state-secrets.py`, run by `.github/workflows/lint-state-secrets.yml`, fails on a `data "vault_kv_secret_v2"`/`"vault_generic_secret"`, a `kubernetes_secret(_v1)` with `data`/`string_data`/`binary_data`, a `resource "random_password"` or a `helm_release` with `set_sensitive`, unless the address is in the `lint-allow` block of `docs/agents/residual-secrets.md`. Run it locally with `python3 scripts/check-state-secrets.py`.
- **OpenTofu and state encryption (ADR-0046, since 2026-12-07)**: every stack runs OpenTofu 1.13.9 (`ci/Dockerfile`, `devvm_tofu_version` in `playbooks/devvm.yml`; `scripts/tg` sets `TG_TF_PATH=tofu`, and `TG_USE_PARTIAL_PARSE_CONFIG_CACHE=true` so terragrunt parses each dependency's `terragrunt.hcl` once per run instead of once per reference). The root `terragrunt.hcl` generates `encryption.tf` into each stack, and OpenTofu encrypts every state and plan file with AES-GCM. `enforced = true`: a state or plan that is not encrypted fails to load, and Terraform cannot read these states at all. Lockfiles name `registry.opentofu.org`; `scripts/tg` deletes a lockfile that Terraform wrote and re-inits.
  - **Tier 1 key**: a new data key per write from the Vault transit key `tofu-state`, through the external key provider `scripts/tofu-transit-key`. The state keeps only the wrapped key. Reading a Tier-1 state needs Vault and a token that may use `transit/datakey/plaintext/tofu-state` and `transit/decrypt/tofu-state`: admins, `ci`, `terraform-state`. A Vault outage blocks Tier-1 plans and applies; Vault is restored before any Tier-1 stack.
  - **Tier 0 key**: pbkdf2 from the passphrase in `secret/tofu-state#tier0_passphrase` (recovery copy `secret/recovery/tofu-tier0-passphrase`, Vaultwarden "homelab tofu Tier-0 state passphrase", the emergency kit). `scripts/tg` reads it and passes the `key_provider "pbkdf2" "tier0"` block in `TF_ENCRYPTION`, which OpenTofu merges with `encryption.tf`; it is never written to disk. **With Vault down**, export `TOFU_TIER0_PASSPHRASE` from the kit and `scripts/tg` uses it instead of Vault.
  - **`scripts/state-sync`**: `decrypt <stack>` copies `terraform.tfstate.tofu` to `terraform.tfstate` (gitignored), where the local backend reads it. `encrypt <stack>` copies it back and refuses a file that is empty or not OpenTofu-encrypted, so plaintext never reaches git. SOPS left the apply path on 2026-12-07 (ADR-0046 Finish): the `terraform.tfstate.enc` files, `.sops.yaml`, the six `sops-state-<stack>` transit keys, sops in `ci/Dockerfile` and on the devvm, and terraform on the devvm are gone. Git history still holds the `.enc` files; the offline age key in the emergency kit opens them (`docs/runbooks/restore-full-cluster.md`).
  - **The pg backend reads `PG_CONN_STR` from the environment.** The root `terragrunt.hcl` sets no `conn_str`, so the generated `backend.tf` and `.terraform/terraform.tfstate` hold no password (before 2026-12-07 they did, and the devvm home backup copied them). A rotation of `pg-terraform-state` therefore no longer makes `init` report "Backend configuration changed".
  - **Rotating the state login**: `ci` may `vault write -f database/rotate-role/pg-terraform-state` (only that role); admins can too. It also rotates by itself every Tuesday. `scripts/tg` reads the login fresh on every run, so nothing else changes.
  - **Opening a state by hand**: `scripts/tg show` in the stack (Tier 0: with `TOFU_TIER0_PASSPHRASE` set if Vault is down). Do not run bare `tofu` or `terragrunt`: they lack the Tier-1 login and the Tier-0 key. A checkout last used with Terraform keeps Terraform's providers in `.terraform`, and `show` then fails with `unavailable provider "registry.opentofu.org/..."`; run `scripts/tg init -upgrade -input=false` in the stack once (`plan` and `apply` do this themselves).
- **Maintenance gate (2026-12-21, ADR-0053; window-wide since ADR-0055)**: `scripts/tg` runs `scripts/maintenance-gate.py stack <name>` before `plan`, `apply`, `destroy`, `refresh`, `import` and `state` on every stack. It reads the Maintenance window marker in Vault `secret/maintenance` and refuses with exit 3 when it is set **or cannot be read**. It makes no Cloudflare call; the Workers KV marker is for the outage Worker. It fails closed: Vault is down while the R730 is off, so the gate stays shut for the whole window. A missing, expired or revoked token refuses with `run vault login -method=oidc`; a valid token without read on `secret/maintenance` refuses with a reason that says it tells nothing about a window (`ha-fleet-ops` has the grant). Each gated op costs one Vault read. The gate reads no list. `scripts/tg` then exits 1 with `was refused by the maintenance gate; its reason is above`. `init`, `validate` and `fmt` are not gated. While a window is open, nothing applies, CI applies and drift detection included; `homelab maintenance end` clears the marker. Runbook: `docs/runbooks/maintenance-window.md`.
- **Adding an operator**: Tier 1 needs only Vault access with the transit grant above. Tier 0 needs the same Vault access, or the passphrase.
- **Migration script**: `scripts/migrate-state-to-pg` (one-shot, idempotent) migrates Tier 1 stacks from local to PG.
