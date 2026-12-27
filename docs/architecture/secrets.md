# Secrets Management Architecture

## Overview

Secrets management is centralized in HashiCorp Vault as the single source of truth for all API keys, tokens, passwords, SSH keys, and database credentials. External Secrets Operator (ESO) syncs secrets from Vault KV to Kubernetes Secrets. Vault's database engine handles automatic credential rotation for MySQL and PostgreSQL. CI/CD systems authenticate via Kubernetes service account tokens. Sealed Secrets provide user-managed encrypted secrets without Vault access. OpenTofu encrypts every stack state at rest: Tier-1 with the Vault transit key `tofu-state`, Tier-0 with a passphrase (ADR-0046).

## Architecture Diagram

```mermaid
graph TB
    subgraph "Secret Sources"
        VAULT_KV[Vault KV<br/>secret/viktor<br/>135+ keys]
        VAULT_DB[Vault DB Engine<br/>7-day rotation]
        VAULT_K8S[Vault K8s Engine<br/>Dynamic SA tokens]
        USER[User-managed<br/>sealed-*.yaml]
    end

    subgraph "Sync Layer"
        ESO[External Secrets Operator<br/>43 ExternalSecrets<br/>9 DB-creds ExternalSecrets]
        KUBESEAL[Sealed Secrets Controller]
    end

    subgraph "Kubernetes Secrets"
        K8S_SECRET[K8s Secret]
    end

    subgraph "Consumers"
        POD[Pod env/volume]
        TF_PLAN[Terraform plan-time<br/>data kubernetes_secret]
        CI[Woodpecker CI/CD<br/>K8s SA JWT auth]
    end

    VAULT_KV -->|ClusterSecretStore: vault-kv| ESO
    VAULT_DB -->|ClusterSecretStore: vault-database| ESO
    ESO --> K8S_SECRET
    USER -->|kubeseal encrypt| KUBESEAL
    KUBESEAL --> K8S_SECRET

    K8S_SECRET --> POD
    K8S_SECRET --> TF_PLAN

    VAULT_K8S -->|JWT auth| CI
```

```mermaid
graph LR
    subgraph "Database Credential Rotation"
        VAULT_ROOT[Vault Root Creds] --> VAULT_DB_ENGINE[Vault DB Engine]
        VAULT_DB_ENGINE -->|Create role| DB_ROLE[DB Role: 7-day TTL]
        DB_ROLE -->|ESO syncs| K8S_SECRET[K8s Secret]
        K8S_SECRET -->|App reads| APP[Application Pod]
        APP -->|Uses rotated creds| DATABASE[(MySQL/PostgreSQL)]
        VAULT_DB_ENGINE -->|Revokes expired| DB_ROLE
    end
```

## Components

| Component | Version | Location | Purpose |
|-----------|---------|----------|---------|
| HashiCorp Vault | 2.2.0 (Helm chart 0.34.1), pinned by `local.vault_version` | `stacks/vault/` | Secret storage, dynamic credentials, rotation |
| External Secrets Operator | v1beta1 API | `stacks/external-secrets/` | Sync Vault secrets to K8s Secrets (52 total ExternalSecrets) |
| Sealed Secrets | 0.40.0 (Helm chart 2.20.0) | `stacks/sealed-secrets/` | User-managed encrypted secrets |
| OpenTofu | 1.13.9 | `terragrunt.hcl`, `scripts/tg`, `scripts/state-sync` | Runs every stack and encrypts every Stack state and plan (ADR-0046) |
| Vault K8s Auth | Enabled | `stacks/vault/` | CI/CD authentication via service account tokens |
| Vault DB Engine | Enabled | `stacks/vault/` | Dynamic DB credentials for 7 MySQL + 5 PostgreSQL databases |

## How It Works

### Vault KV: Single Source of Truth

`secret/viktor` contains 135+ keys covering:
- API keys for external services
- Database root passwords
- SSH private keys
- OAuth/OIDC client secrets
- Application configuration secrets
- Encryption keys

Authentication: `vault login -method=oidc` (Authentik SSO) → `~/.vault-token` → read by Vault Terraform provider. On `devvm`, `~/.vault-token` instead holds a long-lived **periodic** admin token auto-renewed daily by a systemd user timer (no weekly re-login) — see the [vault-token-renew-devvm runbook](../runbooks/vault-token-renew-devvm.md).

### External Secrets Operator (ESO)

ESO syncs secrets from Vault to Kubernetes using two ClusterSecretStores:

1. **vault-kv**: Reads from Vault KV (`secret/viktor`)
2. **vault-database**: Reads dynamic credentials from Vault DB engine

**52 total ExternalSecrets**:
- 43 standard ExternalSecrets (API keys, tokens, configs)
- 9 DB-creds ExternalSecrets (rotated database credentials)

ESO creates/updates K8s Secrets automatically when Vault values change. Applications consume these secrets via environment variables or volume mounts.

### Generated secrets

A secret that a stack generates lives in Vault, not in state (ADR-0046). `modules/vault/generated_secret` makes an ephemeral `random_password` per key and writes the keys to `secret/generated/<path>` with `data_json_wo` and `disable_read`. Its optional ExternalSecret copies the path into a Secret. Incrementing `wo_version` writes new values; the same version writes nothing. The `ci` and `terraform-state` policies may write `secret/{data,metadata}/generated/*` and no other new KV path. A stack that already had a `random_password` moves to the module in two applies: the first writes the current value (`seed`) and renders a shadow Secret to compare, the second adopts the Secret and forgets the old resources. Recipe: `docs/agents/secrets.md`, "Secrets in stacks".

### Plan-Time Secret Access Pattern

**Recommended pattern** (no Vault dependency at plan time):

1. Apply ExternalSecret to create K8s Secret
2. Stack uses `data "kubernetes_secret"` to read ESO-created secret at plan time
3. No direct Vault provider needed in consuming stack

**First-apply gotcha**: Must apply ExternalSecret resource first, then run full apply (two-stage).

**Legacy pattern** (14 hybrid stacks still use):
- Direct `data "vault_kv_secret_v2"` for plan-time needs (job commands, Helm templatefile, module inputs)
- Platform stack has 48 plan-time Vault references (cannot migrate due to circular dependency)

### Database Credential Rotation

Vault DB engine provides automatic 7 days credential rotation for:

**MySQL databases** (8 roles):
- speedtest (the MySQL copy, until its schema is dropped)
- nextcloud (the MySQL copy, until its schema is dropped)
- shlink (the MySQL copy, until its schema is dropped)
- grafana (unused since Grafana moved to Postgres on 2026-12-26; removed in the MySQL clean-up step)
- uptimekuma
- phpipam, plus the read-only `mysql-phpipam-read`
- verify-probe

**PostgreSQL databases** (12):
- health
- linkwarden
- affine
- woodpecker
- claude_memory
- speedtest (`pg-speedtest`)
- roundcubemail (`pg-roundcubemail`)
- shlink (`pg-shlink`)
- freshrss (`pg-freshrss`)
- grafana (`pg-grafana`, Tuesday 10:02)
- nextcloud (`pg-nextcloud`, Tuesday 10:14; `NC_dbpassword` env, Reloader restarts the pod)
- forgejo (`pg-forgejo`, Tuesday 10:09; Reloader restarts Forgejo, about 80 s of git and CI outage each week)

**Excluded from rotation**:
- authentik (uses PgBouncer, incompatible with rotation)
- crowdsec (Helm chart bakes credentials at install time)
- Root user accounts (used for Vault itself to create rotated users)

Workflow:
1. Vault rotates the database user's password (static role, 7-day period)
2. ExternalSecrets Operator syncs new password to K8s Secret (15-min refresh)
3. Apps read from K8s Secret via `secret_key_ref` env vars
4. Special case: Technitium uses a CronJob to push password to its app config via API

### Kubernetes Credential Management

Vault K8s secrets engine provides dynamic service account tokens:

**Roles**:
- `dashboard-admin`: Full cluster access for K8s dashboard
- `ci-deployer`: CI/CD deployment permissions
- `openclaw`: Claude Code container permissions
- `local-admin`: Local development cluster access

Usage:
```bash
vault write kubernetes/creds/ROLE kubernetes_namespace=NS
```

Returns a time-limited service account token and kubeconfig.

### CI/CD Secrets

**Woodpecker CI authentication**:
1. Woodpecker runner uses Kubernetes SA JWT
2. JWT validated via Vault K8s auth method
3. Woodpecker receives Vault token
4. Accesses secrets from `secret/ci/global`

The infra apply pipeline logs in to the `ci` role (bound to the `ci-infra` SA in `woodpecker`). Its token carries the `ci` and `ci-vault-admin` policies, both in `stacks/vault/main.tf`. `ci-vault-admin` covers the paths the vault stack manages, so CI applies `stacks/vault` like any other stack (since 2026-10-10, ADR-0030 decision 11). Write access to `sys/policies/acl` makes that admin in effect; the software-currency design lists this as an accepted risk. The `ci` role does not carry `terraform-state`, whose deny on `secret/data/vault` would block the vault stack's own read.

The four policies that read all of `secret/data/*` (`ci`, `terraform-state`, `openclaw-k8s`, `eso-reader`) deny `secret/{data,metadata}/workstation/+/files/*` and `.../loose/*` since 2026-11-11. Those paths hold each devvm user's SSH and GPG private keys, Git PATs and the admin kubeconfig, which only an admin restoring a rebuilt devvm reads ([devvm-credentials](../runbooks/devvm-credentials.md)). They also deny `secret/{data,metadata}/cloud/state-key`, Cloud's OpenTofu state encryption passphrase, which only the `cloud-reconciler` policy reads ([cloud runbook](../runbooks/cloud.md), "State encryption key"); `tests/cloud-state-key.test.sh` checks the four and fails when a fifth `secret/data/*` reader appears without the deny.

Since 2026-12-06 (ADR-0046) the same four deny `secret/{data,metadata}/recovery/*`, the recovery keys (the infra git-crypt key, the Tier-0 passphrase copy), so only an admin token reads them. The Tier-1 state login, `database/static-creds/pg-terraform-state`, reads and rewrites every stack's state: `ci` and `terraform-state` (the CI and claude-agent apply roles) keep it, and `eso-reader` denies it while it still serves every other static credential to the `vault-database` store. `tests/state-access.test.sh` checks both rules against a dev Vault.

The OpenTofu state keys (ADR-0046) are in `stacks/vault/main.tf`. Every stack has used them since 2026-12-07. Tier-1 states use the transit key `tofu-state` (aes256-gcm96, not exportable, `deletion_allowed = false`, `prevent_destroy`) through `scripts/tofu-transit-key`, an OpenTofu external key provider. It asks `transit/datakey/plaintext/tofu-state` for a new data key on each write, and the state keeps only the wrapped copy. Tier-0 states use a pbkdf2 passphrase, so they open while Vault is down. The vault stack generates it once with an ephemeral `random_password` and writes it with `data_json_wo` and `disable_read`, so no state holds it. Copies: `secret/tofu-state#tier0_passphrase`, `secret/recovery/tofu-tier0-passphrase#tier0_passphrase`, Vaultwarden "homelab tofu Tier-0 state passphrase" and the emergency kit. Only `vault-admin`, `ci` and `terraform-state` can use the transit key or read `secret/tofu-state`; `eso-reader` and `openclaw-k8s` deny that path. `ci-vault-admin` can create and update the transit key but not delete it, and can write the recovery copy but not read it. `tests/state-access.test.sh` checks these grants.

**Secret sync CronJob**:
- Runs every 6h
- Reads `secret/ci/global` from Vault
- Pushes to Woodpecker API via HTTP
- Ensures CI secrets stay synchronized

### Sealed Secrets (User-Managed)

For users without Vault access (or git-friendly secret storage):

1. User creates plain K8s Secret YAML
2. Encrypts with `kubeseal` CLI → `sealed-*.yaml`
3. Commits encrypted file to git
4. In-cluster controller decrypts at apply time
5. Terraform picks up via `fileset()` + `for_each` on `kubernetes_manifest`

Public key stored in cluster, private key only accessible to controller.

### OpenTofu state encryption

OpenTofu encrypts every Stack state and plan file before it writes it (ADR-0046, since 2026-12-07):
- The root `terragrunt.hcl` generates `encryption.tf` into each stack: method `aes_gcm`, `enforced = true` for state and plan.
- Tier 1 (PG backend): key provider `external`, `scripts/tofu-transit-key`, a new data key from transit `tofu-state` per write.
- Tier 0 (local backend): key provider `pbkdf2`, passphrase from `secret/tofu-state`. `scripts/tg` passes that block in `TF_ENCRYPTION`, so the passphrase is never on disk. With Vault down, `TOFU_TIER0_PASSPHRASE` from the emergency kit replaces the Vault read.
- Tier-0 state is committed as `state/stacks/<stack>/terraform.tfstate.tofu`. `scripts/state-sync` copies it to and from the gitignored `terraform.tfstate` and refuses to commit a file that is not encrypted.
- SOPS is gone from the apply path (ADR-0046 Finish, 2026-12-07): the `terraform.tfstate.enc` files and `.sops.yaml` were removed, the six `sops-state-<stack>` transit keys deleted, and sops and terraform taken off the CI image and the devvm. Git history keeps the `.enc` files; the offline age key opens them.
- The pg backend reads `PG_CONN_STR` from the environment: no generated `backend.tf` or `.terraform` holds the state password.
- The nightly `terraform_state` dump is piped through age to the offline recipient (`state/age-recipient.txt`).
- Residual secrets, and the CI lint that keeps the rest out of state: `docs/agents/residual-secrets.md`.
- Rules for agents: `docs/agents/terraform.md`, "Stack state".

### Complex Types in Vault

Maps and lists stored as JSON strings in Vault KV:

```hcl
# In Vault: key = '{"endpoint": "https://...", "token": "..."}'
# In Terraform:
config = jsondecode(data.vault_kv_secret_v2.app.data["config"])
```

Required because Vault KV only supports string values at leaf nodes.

## Configuration

### Vault Paths

- **Main secrets**: `secret/viktor` (135+ keys)
- **CI/CD secrets**: `secret/ci/global`
- **Generated secrets**: `secret/generated/<app>/<name>`, one path per `modules/vault/generated_secret` call
- **Database engine**: `database/creds/ROLE` (dynamic)
- **Kubernetes engine**: `kubernetes/creds/ROLE` (dynamic)

### External Secrets Stack

**Location**: `stacks/external-secrets/`

**ClusterSecretStores**:
```yaml
apiVersion: external-secrets.io/v1beta1
kind: ClusterSecretStore
metadata:
  name: vault-kv
spec:
  provider:
    vault:
      server: "http://vault-active.vault.svc.cluster.local:8200"
      path: secret
      version: v2
      auth:
        kubernetes:
          mountPath: kubernetes
          role: eso
```

**ExternalSecret example**:
```yaml
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: my-app-secrets
spec:
  refreshInterval: 1h
  secretStoreRef:
    name: vault-kv
    kind: ClusterSecretStore
  target:
    name: my-app-secrets
  data:
  - secretKey: API_KEY
    remoteRef:
      key: viktor
      property: my_app_api_key
```

### Vault Backup

**CronJob**: `vault-raft-backup`
- Logs in through Kubernetes auth as ServiceAccount `vault-raft-backup` (role `vault-raft-backup`, policy `raft-backup`: read on `sys/storage/raft/snapshot` only, 15-minute token). It used the root token in the hand-made `vault-root-token` Secret until 2026-12-06; that token was revoked and the Secret deleted, and Vault keeps no standing root token
- Writes a Raft snapshot every Sunday, started by the PVE host's nightly chain at about 00:40 UTC (the CronJob's own schedule is suspended), to the NFS share `192.168.1.127:/srv/nfs/vault-backup` on the PVE host (PVC `vault-backup-host`), 30-day retention
- Runs the same `hashicorp/vault` image as the server (`local.vault_version`)
- Since Vault 2.x the image runs as `USER vault` (uid 100) and the CronJob sets no securityContext, so snapshots written from 2026-10-09 onward are owned by uid 100; older ones are owned by root. The share is mode 2777 (group 33, no sticky bit), so the 30-day `find -delete` removes both
- The server and `auto-unseal` containers are unaffected by that image change: the pod securityContext already runs them as uid 100, gid 1000

### Terraform Provider Auth

The provider reads `VAULT_ADDR` from env and the token from `~/.vault-token`.
That file is populated by `vault login -method=oidc` (humans, ad-hoc) — except
on `devvm`, where it holds a long-lived **periodic** admin token (`display_name
token-devvm-wizard`, `period=768h`, `explicit_max_ttl=0`, policies
`default`+`sops-admin`+`vault-admin`) that a systemd user timer renews daily, so
no weekly re-login is needed. A drift guard refuses to renew if a stray
`vault login` clobbers the file with a foreign token. Deploy + recovery:
[vault-token-renew-devvm runbook](../runbooks/vault-token-renew-devvm.md).

```hcl
provider "vault" {
  # Reads VAULT_ADDR from env
  # Reads token from ~/.vault-token
}
```

## Decisions & Rationale

### Why Vault over alternatives (AWS Secrets Manager, K8s Secrets, env files)?

**Centralized management**: Single source of truth for all secrets across infrastructure, applications, and CI/CD.

**Dynamic credentials**: Database and Kubernetes credentials rotated automatically, reducing blast radius of credential leaks.

**Audit logging**: Every secret access logged for security compliance.

**OIDC integration**: Secure human authentication via Authentik SSO (no static tokens for humans).

**Encryption at rest**: Secrets encrypted in Vault's storage backend.

### Why ESO over direct Vault injection (vault-agent, CSI driver)?

**Terraform compatibility**: `data "kubernetes_secret"` allows plan-time access without Vault provider dependency.

**Simpler pod configuration**: No sidecar containers or init containers required.

**Declarative sync**: ExternalSecret CRD describes desired state, ESO handles synchronization.

**Namespace isolation**: Each namespace can have its own ExternalSecrets without cluster-admin access to Vault.

### Why Sealed Secrets for users?

**No Vault access needed**: Users can encrypt secrets without Vault credentials.

**Git-friendly**: Encrypted YAML files can be committed safely to version control.

**Self-service**: Users manage their own secrets without admin intervention.

**Cluster-scoped encryption**: Encrypted for specific cluster, can't be decrypted elsewhere.

### Why OpenTofu encryption for Stack state?

**State contains secrets**: a state saves every attribute a provider returns. ADR-0046 moves Secret values out of state; the Residual secrets stay, so the state is encrypted too.

**One mechanism for both tiers**: before, Tier-0 used SOPS and Tier-1 sat in Postgres as plaintext JSON. Now a copy of the state database, a dump or the git history opens only with the key.

**Tier-0 opens without Vault**: OpenTofu writes with the primary key only, so a fallback cannot open a transit-encrypted state. Tier-0 uses the passphrase key, which the emergency kit holds.

**Transparent workflow**: `scripts/tg` hands OpenTofu the key and commits Tier-0 state.

### Why Vault DB engine over static credentials?

**Automatic rotation**: 7-day TTL reduces credential exposure window.

**Audit trail**: Every credential generation logged in Vault.

**Revocation**: Credentials automatically revoked at TTL expiration.

**Least privilege**: Each app gets unique credentials, not shared root password.

### Why exclude platform stack from Vault dependency?

**Circular dependency**: Vault runs on platform (storage, networking), platform can't wait for Vault.

**Bootstrap order**: Platform must deploy first, then Vault, then app stacks.

**Resilience**: Platform stack can be re-applied even if Vault is down.

## Troubleshooting

### ExternalSecret shows "SecretSyncedError"

1. Check Vault auth: `kubectl logs -n external-secrets deployment/external-secrets`
2. Verify Vault path exists: `vault kv get secret/viktor`
3. Check RBAC: ESO service account needs Vault role binding
4. Verify network: ESO pod can reach Vault service

### Rotated database credentials not working

1. Check Vault DB connection: `vault read database/config/my-db`
2. Verify role TTL: `vault read database/roles/my-app`
3. Check ESO refresh interval: ExternalSecret may not have synced yet
4. Verify app is reading latest secret: `kubectl get secret my-db-creds -o yaml`

### Terraform plan fails with "secret not found"

First-apply issue:
1. Apply ExternalSecret first: `homelab tf apply <stack> -target=kubernetes_manifest.external_secret`
2. Wait for ESO to create K8s Secret: `kubectl wait --for=condition=Ready externalsecret/my-secret`
3. Apply rest of stack: `homelab tf apply <stack>`

### CI/CD cannot access Vault

1. Check Woodpecker SA token: `kubectl get sa -n woodpecker woodpecker-runner -o yaml`
2. Verify Vault K8s auth config: `vault read auth/kubernetes/config`
3. Check Vault role binding: `vault read auth/kubernetes/role/ci-deployer`
4. Review Vault audit logs: `vault audit list`

### Sealed Secret won't decrypt

1. Verify controller is running: `kubectl get pods -n sealed-secrets -l app.kubernetes.io/name=sealed-secrets`
2. Check encryption was for correct cluster: `kubeseal --fetch-cert` matches cert used for encryption
3. Review controller logs: `kubectl logs -n sealed-secrets deployment/sealed-secrets`
4. Ensure `sealed-*.yaml` hasn't been manually edited (breaks signature)

### A state fails to decrypt

- `Unable to fetch encryption key data ... key_provider.external.transit failed` (Tier 1): Vault is unreachable, or the token cannot use transit `tofu-state`. Check `vault token lookup` and `vault write -f transit/datakey/plaintext/tofu-state >/dev/null`. Only admins, `ci` and `terraform-state` have the grant.
- `Reference to undeclared key provider` (Tier 0): `TF_ENCRYPTION` is not set, so the command did not run through `scripts/tg`. Run it through `scripts/tg`.
- `cannot read secret/tofu-state#tier0_passphrase` (Tier 0, from `scripts/tg`): Vault is down or the token cannot read the path. Export `TOFU_TIER0_PASSPHRASE` from the emergency kit or Vaultwarden and run again.
- `encountered unencrypted payload without unencrypted method configured`: the state or plan is plaintext, and encryption is enforced. Every state was encrypted on 2026-12-07; a plaintext one comes from a restore of an older dump. Encrypt it once with the migration fallback (ADR-0046 plan, step 4), never by turning `enforced` off on master.

### Complex type (map/list) not parsing from Vault

Ensure value in Vault is valid JSON:
```bash
vault kv get -field=my_config secret/viktor | jq .
```

If invalid JSON, update in Vault:
```bash
vault kv put secret/viktor my_config='{"key": "value"}'
```

In Terraform:
```hcl
config = jsondecode(data.vault_kv_secret_v2.app.data["my_config"])
```

## Related

- [Vault Deployment](../../stacks/vault/README.md) - Vault Terraform configuration
- [External Secrets Stack](../../stacks/external-secrets/README.md) - ESO deployment and ExternalSecret definitions
- [Backup & DR](./backup-dr.md) - Vault backup strategy
- [Monitoring](./monitoring.md) - Grafana OIDC via Authentik (Vault-stored client secret)
- [CI/CD Runbook](../runbooks/ci-cd.md) - Woodpecker Vault authentication
