# Secrets Management Architecture

## Overview

Secrets management is centralized in HashiCorp Vault as the single source of truth for all API keys, tokens, passwords, SSH keys, and database credentials. External Secrets Operator (ESO) syncs secrets from Vault KV to Kubernetes Secrets. Vault's database engine handles automatic credential rotation for MySQL and PostgreSQL. CI/CD systems authenticate via Kubernetes service account tokens. Sealed Secrets provide user-managed encrypted secrets without Vault access. SOPS encrypts Terraform state files at rest.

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
| SOPS | Latest | `scripts/state-sync`, `scripts/tg` | Terraform state encryption (Vault Transit + age) |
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

**MySQL databases** (7):
- speedtest
- wrongmove
- codimd
- nextcloud
- shlink
- grafana
- technitium

**PostgreSQL databases** (5):
- health
- linkwarden
- affine
- woodpecker
- claude_memory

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

Since 2026-12-06 (ADR-0046) the same four deny `secret/{data,metadata}/recovery/*`, the Tier-0 SOPS age key and the infra git-crypt key, so only an admin token reads them. The Tier-1 state login, `database/static-creds/pg-terraform-state`, reads and rewrites every stack's state: `ci` and `terraform-state` (the CI and claude-agent apply roles) keep it, and `eso-reader` denies it while it still serves every other static credential to the `vault-database` store. `tests/state-access.test.sh` checks both rules against a dev Vault.

The OpenTofu state keys (ADR-0046) are in `stacks/vault/main.tf`. They exist since 2026-12-06; OpenTofu does not use them until the tool switch. Tier-1 states will use the transit key `tofu-state` (aes256-gcm96, not exportable, `deletion_allowed = false`, `prevent_destroy`) through `scripts/tofu-transit-key`, an OpenTofu external key provider. It asks `transit/datakey/plaintext/tofu-state` for a new data key on each write, and the state keeps only the wrapped copy. Tier-0 states will use a pbkdf2 passphrase, so they open while Vault is down. The vault stack generates it once with an ephemeral `random_password` and writes it with `data_json_wo` and `disable_read`, so no state holds it. Copies: `secret/tofu-state#tier0_passphrase`, `secret/recovery/tofu-tier0-passphrase#tier0_passphrase`, Vaultwarden "homelab tofu Tier-0 state passphrase" and the emergency kit. Only `vault-admin`, `ci` and `terraform-state` can use the transit key or read `secret/tofu-state`; `eso-reader` and `openclaw-k8s` deny that path. `ci-vault-admin` can create and update the transit key but not delete it, and can write the recovery copy but not read it. `tests/state-access.test.sh` checks these grants.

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

### SOPS (State Encryption)

Terraform state files encrypted at rest:
- `.tfstate.enc` files in git
- Vault Transit engine (primary) + age key (fallback)
- Scripts: `scripts/state-sync` (encrypt/decrypt), `scripts/tg` (terragrunt wrapper)
- State decrypted in-memory during plan/apply, re-encrypted before commit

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
- Writes a Raft snapshot weekly (Sunday 02:00) to the NFS share `192.168.1.127:/srv/nfs/vault-backup` on the PVE host (PVC `vault-backup-host`), 30-day retention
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

### Why SOPS for Terraform state?

**State contains secrets**: Terraform state includes sensitive values (DB passwords, API keys).

**Vault Transit integration**: Centralized key management (same as other encryption).

**Age fallback**: Offline decryption possible if Vault unavailable.

**Transparent workflow**: `scripts/tg` wrapper handles encrypt/decrypt automatically.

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
1. Apply ExternalSecret first: `terraform apply -target=kubernetes_manifest.external_secret`
2. Wait for ESO to create K8s Secret: `kubectl wait --for=condition=Ready externalsecret/my-secret`
3. Apply rest of stack: `terraform apply`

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

### SOPS state decryption fails

1. Check Vault access: `vault token lookup`
2. Verify Transit engine: `vault read transit/keys/terraform-state`
3. Check age key fallback: `~/.config/sops/age/keys.txt` exists
4. Run manual decrypt: `scripts/state-sync decrypt path/to/state.tfstate.enc`

**A valid Vault token is not enough, because sops uses the address recorded in
the FILE.** sops writes the Transit key's address at encrypt time and reuses it
verbatim when decrypting, ignoring `$VAULT_ADDR`. A state file last encrypted
from inside the cluster therefore carries
`http://vault-active.vault.svc.cluster.local:8200` and cannot be decrypted from
the devvm at all, which surfaces as `server misbehaving` from the local
resolver rather than as anything about keys. Check which address a file carries
before debugging credentials:

```bash
grep -o 'vault_address[^,}]*' state/stacks/<stack>/terraform.tfstate.enc | head -1
```

**Four of the six Tier-0 states had no age recipient and no second path.
Repaired 2026-09-16.** All six now carry two age recipients and the public
Vault address, and all six were verified to decrypt with Vault unreachable
(`VAULT_ADDR` pointed at a closed port, no token, age key only).

| stack | before | after |
|---|---|---|
| `vault`, `infra` | 2 age recipients, public address | unchanged |
| `platform`, `cnpg`, `dbaas`, `external-secrets` | **0** age recipients, in-cluster address | 2 age recipients, public address |

### The cause, which was a missing Alpine package

`ci/Dockerfile` installed `python3` but not `py3-yaml`, and Alpine's `python3`
does not bundle PyYAML. `state-sync` reads the age recipients out of
`.sops.yaml` with a Python one-liner that ended in `2>/dev/null || echo ""`, so
the `ImportError` was swallowed and `AGE_RECIPIENTS` became the empty string.
`sops -e --age ""` does not complain; it writes a state file with no age key
group at all. Every Tier-0 state CI encrypted therefore lost its age fallback,
and because sops records the Transit **address** at encrypt time and reuses it
in preference to `$VAULT_ADDR`, it also inherited CI's in-cluster address. The
two together made those four readable only from inside the cluster whose
recovery they exist to serve, `dbaas` included.

Both halves are fixed: `py3-yaml` is in the CI image, and `encrypt_state`
refuses an empty recipient list with an explicit message rather than producing
an unrecoverable file. The Python one-liner keeps its stderr now.

### Repairing a state that is already in that condition

No in-cluster access is needed, which was the surprise. The Transit key itself
is reachable at `https://vault.viktorbarzin.me`; only the address recorded in
the file is wrong. Rewrite that one field and sops decrypts normally:

```bash
python3 - state/stacks/<stack>/terraform.tfstate.enc <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for e in d["sops"]["hc_vault"]:
    e["vault_address"] = "https://vault.viktorbarzin.me"
json.dump(d, open(sys.argv[1], "w"))
PY
scripts/state-sync decrypt <stack>   # now succeeds
touch state/stacks/<stack>/terraform.tfstate
scripts/state-sync encrypt <stack>   # re-seals with Transit AND age
```

Verify the result decrypts to byte-identical plaintext before keeping it, and
shred the plaintext afterwards. Note that `sops` matches its creation rules on
the **filename**, so a temporary copy must still be named `*.tfstate` or
re-encryption fails with `no matching creation rules found`.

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
