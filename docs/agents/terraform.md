# Terraform: adopting resources and the state backend

Moved verbatim from the repo's agent instruction files (`AGENTS.md`, `.claude/CLAUDE.md`) on 2026-09-22, when the two merged into one root `AGENTS.md`. Related as-built docs: `docs/architecture/overview.md`.

## Adopting Existing Resources — Use `import {}` Blocks, Not the CLI

When bringing a live cluster/Vault/Cloudflare resource under Terraform management, use an HCL `import {}` block (Terraform 1.5+). Do **NOT** use `terraform import` on the CLI for anything landing in this repo — the CLI path leaves no audit trail and makes multi-operator adoption fragile.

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

**Why `import {}` and not `terraform import`:**

- Reviewable in PRs before any state mutation. The CLI path is an out-of-band action nobody sees.
- Plan-safe: the `import` plan step shows the exact object being adopted. Mistyped IDs or the wrong resource address are caught before apply, not after.
- Survives state backend changes (Tier 0 SOPS vs Tier 1 PG) transparently — both work identically from the operator's perspective because both use `scripts/tg`.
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
| Authentik | guest invite codes and onboarding only: the console mints Invitations as `cloud-inviter` (app-kit K5), and adds an account to Cloud Users and Cloud Email Vouched as the same account (`cloud users add`). The reconciler holds no Authentik credential; the console holds the `tanstack_app` module's reader and approver tokens and the `cloud-inviter` token, which this repo creates | `stacks/authentik/cloud-apps.tf`: the shared OAuth2 provider and application `cloud-apps` that every App (public or private) signs in through, its binding, and `secret/cloud/system` (carrying over Cloud's hand-written M5 keys). `stacks/authentik/cloud-inviter.tf`: `cloud-inviter` (role `add_invitation`, plus global `view_user` and add-to-group on Cloud Users and Cloud Email Vouched for onboarding), its token in `secret/cloud/inviter`, the group Cloud App Guests, and the deny stage on `invitation-enrollment`; `validate-invite-code` guards its codes. `stacks/cloud`: the console's application `cloud`, its groups Cloud Users and Cloud Operators, the CLI's client `cloud-cli`, and the scope mapping `cloud: email (verified when vouched for)` both send |
| Vault | `secret/cloud/<namespace>/*` | `stacks/vault/cloud.tf`, and `secret/cloud/system` and `secret/cloud/inviter` from `stacks/authentik`, `secret/cloud/garage` (the Garage admin token for Cloud Buckets) from `stacks/garage` |

Rules: never write an `import {}` block, a data source loop or a resource for a Cloud-owned object; never delete one by hand to "clean up drift" (Cloud would recreate it, or a Project would break). No state holds them, so no plan proposes changes to them; keep it that way. **Authentik:** Cloud creates no Authentik object (M2 contract, Addendum v2 point 7), except guest Invitations made as `cloud-inviter` (app-kit K5); those are runtime objects, never managed here. Every App's oauth2-proxy signs in through `cloud-apps`, bound to a policy that admits every active account except `guest` and service accounts, and admits only the App's email allowlist. The access guard (`stacks/authentik/app-access-guard.tf`) lists `cloud-apps` in `app_access_exempt` for that reason. A cluster-wide audit that lists live objects must skip the `cloud.viktorbarzin.me/managed=true` namespaces. No homelab namespace may be named `p-*`, because the reconciler's admission policy treats that prefix as Cloud's.

Apply order for the Cloud pieces from a fresh start: `dbaas` (roles must exist before Vault's static roles rotate them), then `vault` (static roles, policies, and CI's write grants on `secret/cloud/system`, `secret/cloud/inviter`, `secret/garage` and `secret/cloud/garage`), then `garage` (the S3 store for Buckets; it writes `secret/cloud/garage`), then `authentik` and `cloud`. M5 keeps that order (`docs/runbooks/cloud.md`, "Apply M5"). Before the first `cloud` apply with the console (M4), seed `secret/cloud-console` (`docs/runbooks/cloud.md`).

## Provider credentials: ephemeral reads, never data sources

Terraform saves every data source in state, with all of its attributes. A `data "vault_kv_secret_v2"` therefore puts a copy of the whole Vault path in the state, not only the key that the stack uses. Until 2026-12-06 the root `terragrunt.hcl` read all of `secret/platform` this way for the Cloudflare API key, so every state held a copy of `secret/platform`.

Rules:

- **A provider credential comes from `ephemeral "vault_kv_secret_v2"`.** Terraform (1.10 and later) does not save ephemeral values in the plan or the state. Use it as `ephemeral.vault_kv_secret_v2.<name>.data["<key>"]` in the `provider` block. The root `cloudflare_provider.tf` (`cf_platform`), every `provider "authentik"` block, `stacks/forgejo-acl`, `stacks/opnsense` and `stacks/devvm` use this pattern.
- **vault provider 5.13 cannot open a path that holds a null value ephemerally.** The plan fails with `Value Conversion Error ... cannot construct attr.Type from <nil>`. `secret/viktor` holds one, so `stacks/infra` configures its Proxmox provider from the `data.vault_kv_secret_v2.viktor` that it reads anyway. Check a path with `vault kv get -format=json secret/<path> | jq '[.data.data[] | type] | unique'`.
- **An ephemeral value goes only to a provider block, a `locals` value, a write-only argument (`*_wo`), another ephemeral block, a variable or module output with `ephemeral = true`, or a provisioner.** Terraform refuses it in a normal resource argument, a data source argument and `for_each`.
- **A secret that a resource needs goes into a write-only argument when the resource has one.** Examples: `password_wo` on `vault_database_secret_backend_connection`, `oidc_client_secret_wo` on `vault_jwt_auth_backend` (both in `stacks/vault`). A write-only value is sent only when its `*_wo_version` changes. After you change the value in Vault, increment the version and apply.
- **New code does not read a whole KV path into state.** If a resource argument needs a Vault value and the resource has no write-only argument, use an ExternalSecret (`docs/agents/secrets.md`). A `data "vault_kv_secret_v2"` is the last choice; read a path that holds only the keys the stack needs.
- **A stack that needs a key of `secret/platform` in a resource (for example `k8s_users`) declares its own `data "vault_kv_secret_v2" "platform"`.** `stacks/authentik` and `stacks/k8s-dashboard` do this. Do not reuse `cf_platform`: it is ephemeral.

A data source removed from the configuration stays in the state until the next apply of that stack. `terraform apply -refresh-only` writes the state without it and changes no resource.

## Terraform State — Two-Tier Backend
- **Tier 0 (bootstrap)**: Local state, SOPS-encrypted in git. Stacks: `infra`, `platform`, `cnpg`, `vault`, `dbaas`, `external-secrets`. These must exist before PG is reachable.
- **Tier 1 (everything else)**: PostgreSQL backend (`pg`) on the CNPG cluster `pg-cluster-v18`, reached at `10.0.20.200:5432/terraform_state` (the `postgresql-lb` MetalLB address) with `sslmode=require`. pg_hba refuses any connection to `terraform_state` without TLS (`hostnossl terraform_state all all reject`, `local.pg_cluster_v18_pg_hba` in `stacks/dbaas`, ADR-0046), so a checkout whose `scripts/tg` predates 2026-12-06 fails with `pg_hba.conf rejects connection ... no encryption` until it is rebased on master. The CNPG certificate has no IP SAN, so `verify-full` is out of scope. Native `pg_advisory_lock` for concurrent safety. Each stack gets its own PG schema. **Lock contention is non-fatal**: `scripts/tg` passes `-lock-timeout` (default `5m`) so a contended lock waits rather than hard-failing — this was the #1 cause of infra CI failures (a Woodpecker-killed run's unreaped PG lock, a concurrent local apply, or the daily drift `plan`; Tier-1 stacks have no Vault advisory-lock skip to fall back on, unlike Tier-0).
- **Auth**: `scripts/tg` auto-fetches PG credentials from Vault (`database/static-creds/pg-terraform-state`). Humans use `vault login -method=oidc`, agents use K8s auth (role: `terraform-state`, namespace: `claude-agent`). Only admins, `ci` and `terraform-state` can read that login; `eso-reader` denies it, and the shared read-only `tf_state_reader` login was dropped on 2026-12-06 (ADR-0046).
- **Tier 0 workflow** (unchanged): `git pull` → `scripts/tg plan` → `scripts/tg apply` → `git push`. State sync via SOPS is transparent.
- **Tier 1 workflow**: `vault login -method=oidc` → `scripts/tg plan` → `scripts/tg apply`. No git commit needed — PG is authoritative.
- **Tier detection**: Defined in `terragrunt.hcl` (`locals.tier0_stacks`), `scripts/tg`, and `scripts/state-sync`. All three share the same list.
- **Fallback**: If PG is down, Tier 0 local state can bring it back (`scripts/tg apply` in `dbaas` stack). Tier 1 ops are blocked until PG recovers.
- **Tier 0 details**: Decrypt priority: Vault Transit (primary) → age key fallback. Encrypt: both Vault Transit + age recipients. Scripts: `scripts/state-sync {encrypt|decrypt|commit} [stack]`. **Since 2026-12-06 all 6 carry two post-quantum `age1pq1` recipients plus Transit, each verified to decrypt with either age key alone and with Transit alone.** The automation key is Vault `secret/recovery/sops-age-automation#age_key`, also the devvm's `~/.config/sops/age/keys.txt` (claude-agent's `sops-age-key` Secret was removed on 2026-12-06, and every non-admin policy denies `secret/recovery/*`, so the claude-agent pods cannot open Tier-0 state: `terraform-state` has no grant on the `sops-state-*` Transit keys); the offline key is only in Vaultwarden ("sops age offline recovery key") and the emergency kit. The Transit address in a file is the `VAULT_ADDR` of whoever encrypted it last: a devvm encrypt records `https://vault.viktorbarzin.me`, a CI apply records the in-cluster address, which works only inside the cluster, so from anywhere else such a file opens with an age key. Until 2026-09-16 4 of them (`platform`, `cnpg`, `dbaas`, `external-secrets`) had ZERO age recipients and recorded `http://vault-active.vault.svc.cluster.local:8200` as their Transit address, which sops reuses verbatim in preference to `$VAULT_ADDR` — so they were decryptable **only from inside the cluster**, `dbaas` included, the stack the docs name as the recovery path when PG is down. Cause: the CI image had `python3` but not `py3-yaml`, so state-sync's `.sops.yaml` read raised, `2>/dev/null || echo ""` swallowed it, and `sops -e --age ""` wrote files with no age key group. Both halves fixed (`py3-yaml` in `ci/Dockerfile`; `encrypt_state` now REFUSES an empty recipient list). **Repairing such a file needs no cluster access** — rewrite the recorded `vault_address` to the public URL and sops decrypts, because the Transit key is reachable there; recipe in `docs/architecture/secrets.md` → "SOPS state decryption fails". A failed `decrypt` also no longer truncates the state it could not read, and `encrypt` refuses an empty or non-JSON source.
- **OpenTofu state keys (ADR-0046)**: made on 2026-12-06, not yet in `terragrunt.hcl`. Tier-1: transit key `tofu-state` and the external key provider `scripts/tofu-transit-key` (needs `VAULT_ADDR` and a token with `transit/datakey/plaintext/tofu-state` and `transit/decrypt/tofu-state`: admins, `ci`, `terraform-state`). Tier-0: pbkdf2 passphrase in `secret/tofu-state#tier0_passphrase`. Details: `docs/architecture/secrets.md`.
- **Adding operator**: Generate age key (`age-keygen`: age 1.4.0, pinned in `playbooks/devvm.yml` as `devvm_age_version`, makes a post-quantum `age1pq1...` key by default; sops reads those from 3.12.0, and the devvm and CI run 3.13.3), add the pubkey to `.sops.yaml`, then run `scripts/state-sync decrypt <stack>` and `scripts/state-sync encrypt <stack>` for each Tier 0 stack (encrypt runs only when the plaintext is newer, so `touch` it first). Do not run `sops updatekeys`: it drops the Transit recipient, which only state-sync adds, and keeps the old data key. Procedure: `docs/runbooks/git-crypt-rekey.md`, "SOPS recipients". For Tier 1, only Vault access is needed.
- **Migration script**: `scripts/migrate-state-to-pg` (one-shot, idempotent) migrates Tier 1 stacks from local to PG.
