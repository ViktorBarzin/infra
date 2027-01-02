# Multi-Tenancy

## Overview

The cluster implements namespace-based multi-tenancy where each user receives their own Kubernetes namespace(s), RBAC roles, resource quotas, and CI/CD access. Onboarding is Vault-driven: add user metadata to `secret/platform → k8s_users`, apply Terraform stacks, and all resources (namespace, policies, RBAC, DNS, TLS) are auto-generated. Users access the cluster via OIDC authentication through Authentik and can self-service via k8s-portal.

## Architecture Diagram

```mermaid
graph TB
    A[Admin: Add to Authentik Groups] --> B[Admin: Add to Vault k8s_users]
    B --> C[Apply vault Stack]
    C --> D[Apply platform Stack]
    D --> E[Apply woodpecker Stack]

    C --> C1[Create Namespace]
    C --> C2[Create Vault Policy<br/>namespace-owner-user]
    C --> C3[Create Vault Identity<br/>Entity + OIDC Alias]
    C --> C4[Create K8s Deployer Role<br/>Vault K8s Auth]

    D --> D1[Create RBAC RoleBinding<br/>Namespace Admin]
    D --> D2[Create RBAC ClusterRoleBinding<br/>Cluster Read-Only]
    D --> D3[Create ResourceQuota]
    D --> D4[Create TLS Secret]
    D --> D5[Create Cloudflare DNS]

    E --> E1[Grant Woodpecker Admin]

    F[User: Run Setup Script] --> F1[Install kubectl, kubelogin,<br/>Vault CLI, Terraform]
    F1 --> F2[OIDC Login via Authentik]
    F2 --> G[kubectl Access]

    style A fill:#e74c3c
    style B fill:#e74c3c
    style C fill:#2088ff
    style D fill:#2088ff
    style E fill:#2088ff
    style F fill:#27ae60
```

## Components

| Component | Version | Location | Purpose |
|-----------|---------|----------|---------|
| Authentik | Latest | `authentik` namespace | OIDC provider for K8s + Vault |
| Vault | Latest | `vault` namespace | Identity source, policy engine |
| k8s-portal | SvelteKit | `k8s-portal.viktorbarzin.me` | Self-service onboarding UI |
| Terraform (vault stack) | - | `stacks/vault/` | Namespace, Vault resources |
| Terraform (platform stack) | - | `stacks/platform/` | RBAC, quotas, DNS, TLS |
| Terraform (woodpecker stack) | - | `stacks/woodpecker/` | CI/CD admin access |
| Headscale | Latest | `headscale` namespace | VPN mesh network (user access) |

## How It Works

### Namespace-Owner Model

Each user receives:
1. **Kubernetes Namespace(s)**: Isolated workload environment
2. **Vault Policy**: Read/write access to `secret/data/<namespace>/*`
3. **RBAC Role**: Namespace admin (full control within namespace)
4. **RBAC ClusterRole**: Cluster read-only (view cluster resources)
5. **ResourceQuota**: CPU, memory, storage limits
6. **TLS Secret**: Wildcard cert for `*.<namespace>.viktorbarzin.me`
7. **DNS Records**: Cloudflare A/CNAME for user domains
8. **Woodpecker Admin**: Access to create repos and pipelines
9. **Agent ServiceAccount** (opt-in, `stacks/rbac/modules/rbac/agent-service-accounts.tf`): `<user>-agent` with the same rights as items 3 and 4. The devvm provisioner installs its token as the user's default kubectl context, because the user's own sign-in needs a browser that an agent session does not have.

Not tied to a user: `default/agent-eval` (`stacks/rbac/modules/rbac/agent-eval-sa.tf`) is the read-only account for the agent eval in `viktor/agent-evals`. It has the built-in `view` role cluster-wide (pod logs included; no secrets, exec or port-forward) plus `oidc-namespace-owner-readonly` for nodes. Its runs read Vault with a 24-hour token of policy `agent-eval-readonly` (`stacks/vault/agent_eval.tf`), read and list on `secret/*` only.

### Onboarding Flow (3 Steps, No Code Changes)

#### Step 1: Authentik

**Action**: Admin adds user to groups
- `kubernetes-namespace-owners`
- `Headscale Users`

**Result**: User can authenticate to Vault and K8s via OIDC

#### Step 2: Vault KV

**Action**: Admin adds JSON entry to `secret/platform → k8s_users`

**Example**:
```json
{
  "alice": {
    "role": "namespace-owner",
    "namespaces": ["alice-prod", "alice-dev"],
    "domains": ["alice.viktorbarzin.me", "app.alice.viktorbarzin.me"],
    "quota": {
      "cpu": "4",
      "memory": "8Gi",
      "storage": "20Gi"
    }
  }
}
```

**Fields**:
- `role`: Always `namespace-owner` for standard users
- `namespaces`: List of K8s namespaces to create
- `domains`: Cloudflare DNS records to create
- `quota`: Per-namespace resource limits

#### Step 3: Apply Terraform Stacks

**Order matters** (dependencies):

1. **vault stack**:
   ```bash
   homelab tf apply vault
   ```
   - Creates namespaces
   - Creates Vault policy `namespace-owner-alice`
   - Creates Vault identity entity + OIDC alias
   - Creates K8s deployer role for Woodpecker CI

2. **platform stack**:
   ```bash
   homelab tf apply platform
   ```
   - Creates RBAC RoleBinding (namespace admin)
   - Creates RBAC ClusterRoleBinding (cluster read-only)
   - Creates ResourceQuota
   - Creates TLS Secret (wildcard cert from Let's Encrypt)
   - Creates Cloudflare DNS A/CNAME records

3. **woodpecker stack**:
   ```bash
   homelab tf apply woodpecker
   ```
   - Grants Woodpecker admin access for user's Forgejo repos

### Auto-Generated Resources Per User

| Resource | Name Pattern | Purpose |
|----------|--------------|---------|
| Namespace | `<username>-prod`, `<username>-dev` | Workload isolation |
| Vault Policy | `namespace-owner-<username>` | Secret access control |
| Vault Identity Entity | `<username>` | OIDC identity mapping |
| Vault OIDC Alias | Authentik sub claim | Link OIDC to entity |
| Vault K8s Role | `<namespace>-deployer` | Woodpecker CI access |
| K8s Role | Auto-generated | Namespace admin permissions |
| RoleBinding | `<username>-admin` | Bind user to namespace admin |
| ClusterRoleBinding | `<username>-read-only` | Cluster-wide read access |
| ResourceQuota | `<namespace>-quota` | CPU/memory/storage limits |
| Secret | `tls-<namespace>` | Wildcard TLS cert |
| Cloudflare DNS | A/CNAME records | Domain routing |

### User Setup (Self-Service)

**k8s-portal**: `k8s-portal.viktorbarzin.me`
1. User logs in with Authentik
2. Downloads setup script
3. Runs script:
   ```bash
   curl https://k8s-portal.viktorbarzin.me/setup.sh | bash
   ```
4. Script installs:
   - `kubectl`
   - `kubelogin` (OIDC plugin)
   - `vault` CLI
   - `terraform`
   - `terragrunt`
5. User runs OIDC login:
   ```bash
   kubectl oidc-login setup \
     --oidc-issuer-url=https://auth.viktorbarzin.me/application/o/kubernetes/ \
     --oidc-client-id=kubernetes
   ```
6. User can now run `kubectl` commands

### Web Dashboard (auto-login, no token paste)

Namespace-owners just log into `https://k8s.viktorbarzin.me` with their Authentik
account and land straight in the dashboard scoped to their namespace — **no token
to paste**. A token-injector (`stacks/k8s-dashboard/dashboard_injector.tf`) maps
their Authentik identity (`X-authentik-username`) to their `dashboard-<user>` SA
token (`admin` on their namespace + read-only on the namespace list & nodes
only — they can't read other tenants' resources) and injects it as
`Authorization: Bearer`. Forward-auth admits the `kubernetes-*` groups for this
host through its own per-host application (`stacks/authentik/forward-auth-apps.json`, ADR-0031).

> **Why not seamless OIDC SSO:** the intended oauth2-proxy OIDC path is built but
> blocked — the apiserver rejects all Authentik OIDC tokens. The injector uses SA
> tokens (which the apiserver accepts) keyed off the forward-auth identity. See
> `docs/architecture/authentication.md` and
> `docs/plans/2026-06-04-k8s-dashboard-sso-design.md` §12.

### RBAC Groups

| Group | ClusterRole | Scope | Members |
|-------|-------------|-------|---------|
| `kubernetes-admins` | `cluster-admin` | Full cluster access | Viktor |
| `kubernetes-power-users` | Custom | Elevated permissions | Senior users |
| `kubernetes-namespace-owners` | `namespace-admin` + `view` | Namespace admin + cluster read | All users |

### User CI/CD (Woodpecker)

**Flow**:
1. User creates repo in Forgejo
2. Forgejo username **must match** Vault `k8s_users` key (e.g., `alice`)
3. Woodpecker authenticates to Vault using K8s SA JWT
4. Vault issues namespace-scoped deployer token
5. Pipeline runs `kubectl` commands within user's namespace(s)

**Vault K8s Role** (auto-created per namespace):
```hcl
vault write auth/kubernetes/role/alice-prod-deployer \
  bound_service_account_names=woodpecker-deployer \
  bound_service_account_namespaces=woodpecker \
  policies=namespace-owner-alice \
  ttl=1h
```

**Pipeline Example**:
```yaml
steps:
  deploy:
    image: bitnami/kubectl:latest
    commands:
      - kubectl apply -f k8s/ -n alice-prod
    secrets: [k8s_token]
```

## Configuration

### Vault k8s_users Entry

**Path**: `secret/platform → k8s_users`

**Full Example**:
```json
{
  "alice": {
    "role": "namespace-owner",
    "namespaces": ["alice-prod", "alice-dev"],
    "domains": [
      "alice.viktorbarzin.me",
      "app.alice.viktorbarzin.me",
      "api.alice.viktorbarzin.me"
    ],
    "quota": {
      "cpu": "4",
      "memory": "8Gi",
      "storage": "20Gi",
      "pods": "20"
    }
  },
  "bob": {
    "role": "namespace-owner",
    "namespaces": ["bob-staging"],
    "domains": ["bob.viktorbarzin.me"],
    "quota": {
      "cpu": "2",
      "memory": "4Gi",
      "storage": "10Gi"
    }
  }
}
```

### Vault Policy Template

**Auto-generated per user**:

```hcl
# Policy: namespace-owner-alice
path "secret/data/alice-prod/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}

path "secret/data/alice-dev/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}

path "secret/metadata/alice-prod/*" {
  capabilities = ["list"]
}

path "secret/metadata/alice-dev/*" {
  capabilities = ["list"]
}
```

### ResourceQuota Example

```yaml
apiVersion: v1
kind: ResourceQuota
metadata:
  name: alice-prod-quota
  namespace: alice-prod
spec:
  hard:
    requests.cpu: "4"
    requests.memory: "8Gi"
    persistentvolumeclaims: "10"
    requests.storage: "20Gi"
    pods: "20"
```

### Factory Pattern for Multi-Instance Services

**Structure**:
```
stacks/
  actualbudget/
    main.tf         # Shared configuration
    factory/
      main.tf       # Per-user module
```

**main.tf** (service definition):
```hcl
# Shared NFS export, Cloudflare routes, etc.
```

**factory/main.tf** (per-user instance):
```hcl
module "alice" {
  source = "../"
  user   = "alice"
  domain = "budget.alice.viktorbarzin.me"
}

module "bob" {
  source = "../"
  user   = "bob"
  domain = "budget.bob.viktorbarzin.me"
}
```

**To add user**:
1. Export NFS share: `/mnt/data/<service>/<user>`
2. Add Cloudflare route: `<user>.<service>.viktorbarzin.me`
3. Add module block in `factory/main.tf`

**Examples**:
- `actualbudget`: Personal budgeting app
- `freedify`: Music streaming service

## Decisions & Rationale

### Why Namespace-Per-User?

**Alternatives considered**:
1. **Shared namespace**: No isolation, quota enforcement difficult
2. **Cluster-per-user**: Too expensive, management overhead
3. **Namespace-per-user (chosen)**: Balance isolation, quotas, RBAC

**Benefits**:
- Strong isolation (network policies, RBAC)
- Easy quota enforcement (ResourceQuota)
- Simple mental model (1 user = N namespaces)
- Scales to hundreds of users

### Why Vault-Driven Onboarding?

**Alternatives considered**:
1. **Manual YAML**: Error-prone, no audit trail
2. **CRD-based operator**: Complex, requires custom controller
3. **Vault + Terraform (chosen)**: Single source of truth, auditable

**Benefits**:
- Vault as identity source (integrates with OIDC)
- Terraform for declarative infrastructure
- Git-tracked changes (audit trail)
- Secrets rotation built-in

### Why Factory Pattern for Multi-Instance Apps?

**Alternatives considered**:
1. **Helm chart per user**: Duplication, drift risk
2. **Single shared instance**: No isolation, security risk
3. **Factory module (chosen)**: DRY, scalable

**Benefits**:
- No code duplication
- Easy to add users (one module block)
- Centralized updates (change `main.tf`, all instances update)

### Why OIDC Instead of Static Tokens?

**Alternatives considered**:
1. **Static ServiceAccount tokens**: Never expire, security risk
2. **X.509 client certs**: Complex rotation
3. **OIDC (chosen)**: Centralized auth, automatic rotation

**Benefits**:
- Tokens auto-expire (1h for deployer, 24h for user)
- Centralized user management (Authentik)
- Integrates with Vault identity engine
- Industry standard (OpenID Connect)

### Why ResourceQuota Over LimitRange?

- **ResourceQuota**: Total namespace consumption (e.g., max 8Gi memory)
- **LimitRange**: Per-pod limits (e.g., max 2Gi per pod)

**Choice**: ResourceQuota only
- Users manage their own pod limits
- Quota prevents runaway consumption
- Simpler mental model

## Troubleshooting

### User Can't Log In: "Unauthorized"

**Cause**: User not in Authentik `kubernetes-namespace-owners` group

**Fix**:
```bash
# Check user groups in Authentik UI
# Add to kubernetes-namespace-owners group
```

### User Has No Namespaces

**Cause**: `vault` stack not applied after adding to `k8s_users`

**Fix**:
```bash
homelab tf apply vault
```

### User Can't Access Secrets in Vault

**Cause**: Vault policy not attached to identity entity

**Fix**:
```bash
# Check entity
vault read identity/entity/name/alice

# Check policy exists
vault policy read namespace-owner-alice

# Manually attach policy to entity
vault write identity/entity/name/alice policies=namespace-owner-alice
```

### Woodpecker Pipeline: "Forbidden"

**Cause**: Forgejo username doesn't match Vault `k8s_users` key

**Fix**:
```bash
# Rename Forgejo user to match Vault key
# OR update k8s_users key to match Forgejo username, then homelab tf apply vault, platform and woodpecker
```

### ResourceQuota: "Forbidden: exceeded quota"

**Cause**: User exceeded namespace quota

**Fix**:
```bash
# Check quota usage
kubectl describe quota -n alice-prod

# User must delete resources or request quota increase
# To increase: update k8s_users in Vault, apply platform stack
```

### DNS Not Resolving

**Cause**: Cloudflare DNS not created by platform stack

**Fix**:
```bash
# Check domains in k8s_users
vault kv get secret/platform | jq -r '.data.data.k8s_users.alice.domains'

# Apply platform stack
homelab tf apply platform

# Verify in Cloudflare dashboard
```

### TLS Secret Missing

**Cause**: cert-manager failed to issue certificate

**Fix**:
```bash
# Check cert-manager logs
kubectl logs -n cert-manager deploy/cert-manager

# Check Certificate resource
kubectl get certificate -n alice-prod

# Check CertificateRequest
kubectl describe certificaterequest -n alice-prod

# If Let's Encrypt rate limited, wait 1 week or use staging
```

### User Can't See Cluster Resources

**Cause**: ClusterRoleBinding not created

**Fix**:
```bash
# Check ClusterRoleBinding exists
kubectl get clusterrolebinding | grep alice

# Apply platform stack
homelab tf apply platform
```

### Factory Pattern: New User Not Created

**Cause**: Module block not added to `factory/main.tf`

**Fix**:
```bash
# Edit factory/main.tf
cat >> stacks/actualbudget/factory/main.tf <<EOF
module "charlie" {
  source = "../"
  user   = "charlie"
  domain = "budget.charlie.viktorbarzin.me"
}
EOF

# Apply
homelab tf apply actualbudget
```

## DevVM Workstation (Claude Code multi-user)

Separate from the in-cluster namespace-owner model above, the **devvm** (`10.0.10.10`, VMID 102) hosts per-user **Claude Code Workstations**, reached through the terminal lobby at `terminal.viktorbarzin.me` and through T3 Code, where each user has their own host in front of their own `t3 serve`: `t3.viktorbarzin.me` for wizard and `t3-<user>.viktorbarzin.me` for everyone else (`t3-emo.viktorbarzin.me` for emo, `t3-ivanpetrov.viktorbarzin.me` for Ivan Petrov, a web-only user since 2026-12-16). It reuses the same identity backbone — the Vault `k8s_users` map and Authentik — but adds a devvm-side layer. Authoritative design + phased plan: `docs/plans/2026-06-07-multi-user-workstation-{design,plan}.md` (PRD: ViktorBarzin/infra#9).

**Single source of truth:** `infra/scripts/workstation/roster.yaml` (`os_user → authentik_user / k8s_user / tier / namespaces`). `roster_engine.py` (pytest-covered pure core) derives desired state; `t3-provision-users` (daily timer, 04:30) applies it — **additive-only** for existing users (never strips a group, replaces a home, or re-locks an account). `/etc/ttyd-user-map` + `/etc/ttyd-admins` + `dispatch.json` are **generated** from the roster (do not hand-edit). **(2026-08-17, two changes in one day. (a) The roster is the ONLY place the identity map is stored — terminal-lobby carried a second copy at `devvm/ttyd-user-map` which its `deploy.sh` installed over the generated file on every run, and by then it had drifted and would have dropped `ancaelena98=ancamilea`; that copy is deleted and terminal-lobby only reads the generated map. (b) **Authentik's `T3 Users` group is now the source of truth for WHO has devvm access**, and `roster.yaml` is the policy table keyed by user: `.woodpecker/t3-membership-sync.yml` (cron, 15 min) reconciles rows to match membership — writing a floor-tier row (`namespace-owner`) for a new member and commenting out the row of anyone who left — and the devvm reconcile applies the account work from the **committed** roster, including the reversible cut (`offboard_plan`: disable the per-user units, lock the login; never `userdel`). Adding or removing someone is one action in Authentik. Two things stay deliberately manual: raising a user above the floor tier (a reviewed roster commit, still cross-checked against Vault `k8s_users`), and terminal-lobby's per-user sudo grant in `devvm/sudoers.d-ttyd-users` — without it a new user reaches the lobby but cannot attach a terminal.)**

**RBAC tiers:** `admin` (Viktor — cluster-admin, unlocked tree, secrets) · `power-user` (cluster-wide read-only, NO Secrets, via a dedicated `oidc-power-user-readonly` ClusterRole) · `namespace-owner` (admin in own namespace only). A power-user may also own a namespace through its own stack: emo is admin in `emo` (`stacks/emo`, Authentik group `kubernetes-namespace-owner-emo`, no quota or LimitRange by Viktor's choice, 2026-12-12). His headless `emo-browser` ServiceAccount holds the same admin there, so his agent runs GPU Jobs in `emo` without a browser sign-in; a `priority-classes` ResourceQuota keeps pods there at `nice-to-have` or `nice-to-have-gpu` (2026-12-27, infra#287). Each session acts as the user's **own** OIDC identity (kubelogin), never the admin's.

**Config inheritance (live, reworked 2026-09-22):** every user has one instruction file of their own, in the AGENTS.md format that Claude Code and Codex both read, and one layer is shared. The shared layer is the org policy, `scripts/workstation/org-policy.md`, which `playbooks/devvm.yml` installs three ways (2026-12-19): a copy at `/etc/claude-code/CLAUDE.md`, Claude Code's managed policy file; the `additional_developer_instructions` of `/etc/codex/requirements.toml`, rendered by `agent-hooks/render.py`, which Codex sends as a developer message, beside `[features] hooks = true`; and a copy at `/etc/pi/org-policy.md`, which terminal-lobby's Pi extension appends to Pi's system prompt on every turn. Each file is validated before it is installed. `managed-settings.json` holds neither the policy nor the hooks, and `agent-hooks/test_playbook_agent_files.py` checks that each harness gets every hook and the policy once (Claude Code 2.1.353 loads both files beside it; Codex 0.179.0 marks `/etc/codex/hooks.json` managed). A rollback is a revert whose commit also removes `/etc/claude-code/CLAUDE.md`, `/etc/claude-code/managed-settings.d/50-agent-hooks.json` and `/etc/codex/hooks.json` (`state: absent`), then an apply: neither the old playbook nor the old provisioner knows these files, and left in place they run every hook and load the policy twice. Until 2026-12-19 the policy was that `claudeMd` string, and the provisioner wrote all three copies (`sync_managed_config`, `sync_codex_requirements`, `sync_pi_org_policy`). The per-user file is `~/.agents/AGENTS.md`, read-only, and reaches the two harnesses through two symlinks, `~/.claude/CLAUDE.md` and `~/.codex/AGENTS.md`; neither harness reads `~/.agents/` on its own. Pi reads it through a third link, `~/.pi/agent/AGENTS.md`, which `install_pi_links` makes for the users `install_user_agents` manages (agents-sync makes wizard's); the same step links terminal-lobby's pi extension into every roster user's `~/.pi/agent/extensions/terminal-lobby.js`, and leaves a file or link the user put there in place. Since 2026-09-26 `install_pi_defaults` also starts every roster user's pi on the model Claude Code starts them on, `anthropic/claude-opus-5-5` at thinking level `medium` (`high` until 2026-12-27), by writing `defaultProvider`, `defaultModel` and `defaultThinkingLevel` into `~/.pi/agent/settings.json` when they are absent. Pi has no machine-wide settings file, and it writes those keys itself when someone saves a choice, so a user's own pick stands; `scripts/test-t3-provision-pi-defaults.sh` checks both. Since 2026-12-23 `install_t3_defaults` does the same for T3: before the user's T3 first starts, it writes the machine's T3 baseline into each T3 user's `~/.t3/userdata/settings.json` (creating it for a new server): thread groups and guest sharing on, new threads on Opus 5.5 at medium effort (high until 2026-12-27), and Pi offered as a provider (Codex is left out because of its shared budget). T3 has no machine-wide settings file either, and it watches this one, so the baseline applies live. Each key is written only when absent, so a choice the user makes in T3's Settings stands, and a later change to the baseline reaches only users who never set that key. To change the baseline, edit `install_t3_defaults` and `scripts/test-t3-provision-t3-defaults.sh`, land it, then run `sudo systemctl start t3-provision-users.service`. Each other user's file is `AGENTS.md` at the root of their own private Forgejo repo, named by their roster row's `agents_repo` (details under "Per-user agent files" below). A user's lasting rules go in their agents repo; since 2026-12-22 the provisioner no longer creates a `~/.claude/rules/99-personal.md` slot, and leaves an existing one alone. wizard's file is `~/.agents/AGENTS.md` itself, edited in place since 2026-11-09 (it was built from `core.md` plus `personal.md` before); `agents-sync`, a 15-minute systemd user timer, saves it to his dotfiles and the provisioner leaves it alone. Since 2026-09-25 `~/.agents` is where he edits: chezmoi manages it from `dot_agents/` in his dotfiles, and agents-sync saves edits made there back to the repo. Every skill he has lives in `~/.agents/skills`, like everyone's (see "One skills folder" below). breakglass gets the org policy only. Claude's local auto-memory is off for everyone (`autoMemoryEnabled: false` and `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1` in managed settings), since memory lives in `homelab memory`. Since 2026-11-12 managed settings also deny the claude.ai Artifact tools (`permissions.deny`: `Artifact`, `ArtifactComments`, `ArtifactData`) for everyone, and the claudeMd routes visual and interactive output to `homelab pages publish`. emo signs in with wizard's claude.ai account, so his Artifacts were published privately under wizard's account and never opened for him. A fresh session no longer lists the tool at all. Session transcripts (`~/.claude/projects/*.jsonl`) are kept 30 days on the devvm for everyone (`cleanupPeriodDays: 30` in managed settings, Claude Code's default). From 2026-11-08 to 2026-12-26 it was 180, which the root disk could not hold (ADR-0039, "Update 2026-12-26"). The long-term copy is the claude-sessions ClickHouse store, which ingests every transcript within 15 minutes and keeps it indefinitely (ADR-0039). From 2026-11-07 to 2026-11-08 the setting was 36500 while that store was built. This replaced three earlier mechanisms: `install_shared_rules`, which copied `docs/agents/shared/*.md` into every `~/.claude/rules/`; `refresh_codex_mirror`, which copied the claudeMd into each `~/.codex/AGENTS.md`; and the `/etc/skel/.claude/{rules,skills}` symlinks into wizard's home, which would have given the next roster user ownership of his rules directory. Design: `docs/agents/2026-09-22-per-user-agent-instructions.md`, written in the ~/code monorepo before it was dissolved. Secrets stay per-user at mode 600, never symlinked. **(2026-06-26: the managed `claudeMd` now defers OS-level file access to the OS/sudo — a user holding broad `sudo` may read other users' files incl. `~/.claude`; the mode-600 / no-symlink posture is unchanged but is no longer reinforced by an agent "never read other homes" rule. See [ADR-0015](../adr/0015-os-is-the-authorization-boundary.md).)** **The managed agent config takes effect at the next playbook apply** (2026-12-19): `playbooks/devvm.yml` is the only writer of `/etc/claude-code`, `/etc/codex`, `/etc/pi` and `/usr/local/libexec/agent-hooks`, so a merged change to the policy, the managed settings or a hook waits for an admin's apply (`--check --diff` first) and reaches each user's next session after it. A pre-task stops the play unless the checkout's HEAD is the commit `origin/master` names (a 60 s `git ls-remote`), so an apply from a stale checkout cannot put older files back, and one from an unlanded branch cannot install files the next apply takes away; `-e devvm_allow_stale_checkout=true` skips it for a fresh clone (devvm-bootstrap passes it) or a Forgejo outage. The play also replaces an installed `t3-provision-users` that still has `sync_managed_config` before it installs these files, since the seed task never overwrites and such a copy, when its own fetch fails, puts its staged files back. From 2026-06-10 to 2026-12-19 the daily reconcile also installed these from `origin/master`, a second writer that could put its copy over the playbook's. The roster and the provisioner script itself still come from `origin/master` in the reconcile. Repo-level guidance (each repo's `AGENTS.md`, with a `CLAUDE.md` symlink beside it, and `CONTEXT.md` in the infra repo) reaches non-admins through their auto-freshened clones — commit + push and every user has it within the hour. **(2026-07-07: the managed Claude hooks (`agent-hooks/hooks.json`) include ones that run `/usr/local/bin/claude-tmux-state` — deployed by the terminal-lobby repo — stamping `@claude_state` on the enclosing tmux session so the web terminal sidebar shows running / awaiting-input / completed per session; the script no-ops outside tmux, so t3-serve and headless sessions are unaffected. See terminal-lobby `docs/adr/0001-claude-state-via-hooks.md`.)**

**Per-user agent files (since 2026-11-03):** each user other than wizard has a private Forgejo repo that holds only their `AGENTS.md`, which they own and Viktor (Forgejo `viktor`) is a collaborator on. Until 2026-11-03 the files sat together under `docs/agents/users/` in the ~/code monorepo, which was dissolved that day; history came along with `git filter-repo`.

| os user | repo | roster |
|---|---|---|
| emo | `ebarzin/agents` | `agents_repo: ebarzin/agents`, also in `repos`, so he has a clone at `~/code/agents` |
| ancamilea | `anca/agents` | installed since her row came back on 2026-12-29 |

Step 5d-bis of the provisioner runs `fetch_user_agents` for every account with an `agents_repo`. It fetches that repo's `master` into a bare repository at `/var/lib/t3-provision/agent-repos/<user>.git`, as the owner of the admin infra checkout (wizard) and with that owner's Forgejo credential, then writes `git show master:AGENTS.md` into the root-only `/var/lib/t3-provision/agents/<user>.md`. `install_user_agents` installs that byte for byte as `~/.agents/AGENTS.md` (mode 0444, written as the user through `runuser`, refusing a symlinked `~/.agents`, `~/.claude` or `~/.claude/rules`). Only committed `master` is read. A failed fetch, or a `master` without `AGENTS.md`, keeps the last good copy and logs a `WARN`; a successful run logs `agent instructions for <user>: <repo> master (<sha>)`. A user whose row loses `agents_repo` stops being managed: `prune_user_agents` drops the cached copy and the fetch, and the home keeps the last file it received.

To change a user's file, push to `master` of their repo (from `~/code/agents` for emo); it reaches them on the next daily run (04:30), or at once with `sudo systemctl start t3-provision-users`. Guidance for writing one: behaviour and preferences rather than an infra manual, one rule in one place, and at most 32 KiB per file that loads into every session (Codex's budget for repo files).

**Seeing and editing it (2026-09-26):** agentmd (`agentmd.viktorbarzin.me`, source github.com/ViktorBarzin/agentmd) shows a user their own instruction files, which harness loads which file in each folder (it probes Claude Code and Codex against a stand-in API, so no model is called), and where the files repeat or contradict each other, with an editor that writes in place and can commit and fast-forward push. The org policy appears as a read-only copy, `/etc/claude-code/CLAUDE.md`, that opens `scripts/workstation/org-policy.md` for editing (`/etc/agentmd/config.toml`). Each user runs their own instance as themselves, `agentmd@<user>` on the devvm behind its own hostname and proxy secret (`stacks/agentmd`, `devvm_agentmd_users` in `playbooks/devvm.yml`); wizard has one so far.

**Model selection lives in ONE place (2026-08-01):** the `model` key in `managed-settings.json` (→ `/etc/claude-code/managed-settings.json`) chooses the default Claude model for **every** user — currently `claude-opus-5-5` (raised from `claude-opus-5` on 2026-09-22, the day Opus 5.5 became entitled to this account). Per-user `model` keys in `~/.claude/settings.json` were all removed (emo's `opus[1m]` was the last) and should not be re-added: managed `model` is a **default, not a lock** (it sets no `availableModels`/`enforceAvailableModels`), so a personal key silently OUTRANKS it and diverges that user from the fleet with no signal — precedence is `--model` flag > per-session `/model` > user `settings.json` > managed > built-in. Per-session `/model` is the intended escape hatch and still works, but on Claude Code 2.1.280 it does **not** stay per-session: choosing a row writes that slug into `~/.claude/settings.json` and says so ("Set model to `claude-opus-5-5` and saved as your default for new sessions"), and it fires even when the picker is opened only to look and the selection does not change (measured 2026-09-22). So a personal pin now arrives by keystroke rather than by hand edit, and clearing it is a deliberate step: delete the `model` key, which the CLI appends last. To read the current model without writing one, use the startup banner, which names the model and its source ("Using `claude-opus-5-5` (from managed settings)"). **Convention, not enforcement** (Viktor, 2026-08-01): nothing strips a re-added personal key, so when a user's model looks wrong, grep their `settings.json` first. Two traps when changing the value: prefer the plain id over an alias (`opus` still resolved to `claude-opus-4-8` for a day after `claude-opus-5` became available), and remember that an unentitled model does NOT error — it silently falls back (requesting `claude-opus-5` on 2026-07-31 served Opus 4.8, which is why that first attempt was reverted). Verify a new default from live data, not the config: the served model is recorded per assistant message in `~/.claude/projects/<slug>/<session>.jsonl` (`"model":"…"`), and `~/.claude.json` → `modelAccessCache` carries per-model `entitled` flags for the account.

**Effort defaults to medium for everyone (2026-12-27):** the same file sets `"effortLevel": "medium"`. From 2026-09-25 it was `high`, at Viktor's request that every user default to Opus 5.5 at high and nobody to max. He moved it to medium after the agent-evals effort eval (`effort-2026-12-26`): on 10 tasks from past sessions, medium passed 73% of runs, the same as high, at $1.19 per run against $1.80. Max is still never a default. Claude Code 2.1.282 saves a user's chosen effort per model under `modelSettings.<model>.effortLevel` (where `/effort` writes it), but for the model the policy pins it reads effort only from the policy and from flags, so a user's own `effortLevel` or `modelSettings` entry for `claude-opus-5-5` is ignored. Measured with a local fake API: before this key existed, a session started without a flag ran at `medium`, the model's own default, whatever the user's `settings.json` said. An explicit `--effort` or `/effort` still sets one session's level, and `max` can only be chosen that way, since `effortLevel` does not accept it. `maxEffortLevel` in the same file would cap every source if a hard limit is ever wanted. Launchers that pass flags bypass the default: Terminal Lobby's per-user new-session choice (`session.newModel` and `session.newEffort` in `/var/lib/tmux-api/prefs/<user>.json`, `default` means no flag), a user's `~/.config/terminal-lobby/commands`, and suspend/resume, which re-runs a session's original command line. Check what a live session really runs with `tr '\0' ' ' < /proc/<pid>/cmdline`, not the settings files.

**Permission rules in the same file (2026-12-18):** `permissions.deny` lists `Artifact`, `ArtifactComments` and `ArtifactData`, because claude.ai Artifacts publish under one shared account. `permissions.allow` holds one rule, `Bash(homelab inbox:*)`, so the agent inbox's commands never ask for permission (agent-inbox spec `001-agent-inbox`, `perm.no-prompts`). The two `mcp__tl-inbox__*` rules it held until 2026-12-19 went with the retired `tl-inbox` MCP server.

**The `/model` picker lists exact slugs, from the same file (2026-09-06):** the `modelPicker` key beside `model` replaces Claude Code's four built-in family rows (Default, Sonnet, Opus, Haiku) with one row per slug — `claude-opus-5-5`, `claude-opus-5`, `claude-opus-5[1m]`, `claude-sonnet-5`, `claude-haiku-4-5-20251001`, `claude-opus-4-8` — because a family word cannot name the thing a person is choosing between: `claude-opus-5`, `claude-opus-5[1m]` and `claude-opus-4-8` are all "opus". The shape is `{ replaceBuiltInOptions, options: [{ model, label, description, behavesAs }] }`, and `behavesAs` is how a slug this build's catalogue does not know is mapped onto one it does. Three things measured on 2026-09-06 against Claude Code 2.1.263, each of which would otherwise cost an afternoon. It is honoured from MANAGED settings only — the same block in a user or project `settings.json` is dropped silently, so this file is the only place to change it. `replaceBuiltInOptions: true` does NOT remove the "Default (recommended)" row, which stays as row 1, so nothing is lost by replacing rather than appending. And a row the account is not entitled to is dropped from the rendered list rather than shown and refused. Only models this account can actually run are declared here (Viktor, 2026-09-06): `claude-fable-5` was in the list for a few hours and came out, because it is not entitled and `--model claude-fable-5` starts a Sonnet 5 session with a warning rather than failing. The account's own answer is the `modelAccessCache` array of `{apiName, entitled}` in `~/.claude.json`; confirm a new row against that and then against the startup banner, never with `claude -p`, which hides the warning. The rows double as terminal-lobby's model list: its chip on a live session drives this very picker and matches a row by its LABEL (`sessionio/setmodel.go`), so the two lists have to stay in step (`frontend-v2/src/lib/models.ts`).

**Auto-mode classifier context (2026-08-16):** `managed-settings.json` also carries an `autoMode` block. Claude Code's auto mode routes each tool call past a classifier, and `claude auto-mode defaults` showed every environment slot as `None configured` — so the classifier judged this homelab with no idea what it is. With nothing describing the place, an operator reading their own Vaultwarden item looks like unexplained credential access and an internal host looks like an exfiltration target: over one week that blocked 25 Bash calls, clustered on exactly the credential steps a camera/router/HA diagnostic needs (`homelab vault kv list secret/<user>`, `homelab vault get <item> --field password`, `homelab ha token`). This is [ADR-0015](../adr/0015-os-is-the-authorization-boundary.md)'s principle one layer up: Vault and Vaultwarden already enforce per-user authorization server-side (creds at `secret/workstation/claude-users/<user>`; kv reads use the caller's own OIDC token), so the classifier was re-litigating a decision the service had already made. The `environment` entries name the org, the `homelab` CLI's read verbs, both secret stores, the internal domains, the RFC1918 LANs, source control, CI/CD, and the IaC scopes. **Prose, not `permissions.allow`, is deliberate:** a prefix rule like `Bash(homelab vault get *)` never matches the compound shapes these actually take (`PW=$(homelab vault get …)` piped into ssh), which is most of them; `autoMode` entries are natural-language and shape-independent. The block is **net tighter than the starting point** — `claude auto-mode critique` flagged that the first draft's two `allow` rules were broad enough to silently clear soft blocks on the firewall, door locks, and DNS, and that describing CI-applies-on-push as context left it unguarded; both were fixed, and six homelab `soft_deny` rules now cover infra auto-apply, network devices, physical access/alarm, public DNS, cluster mutation outside Terraform, and household media deletion (red-lines that previously lived only as prose in the claudeMd). **Every array must keep the literal `"$defaults"`** or it replaces the built-in list wholesale — omitting it from `soft_deny` would discard all 66 built-in rules including force-push and `curl | bash`. Verify any edit with `claude --settings <file> auto-mode config` (expect 32 environment / 19 allow / 72 soft_deny / 1 hard_deny) and review custom rules with `claude auto-mode critique`. It deploys with the rest of the file, at the next playbook apply.

**Agent hooks — one list for Claude Code, Pi and Codex:** each hook script exists once, in `scripts/workstation/agent-hooks/`, installed machine-wide to `/usr/local/libexec/agent-hooks/` by `playbooks/devvm.yml`, their only installer since 2026-12-19, which first tries `agent-shell -c true` on the new copy. `hooks.json` there is the one list of which hook runs on which event (Claude's event names) for which harness; a hook's `harnesses` entry says how: `claude: "hook"` is a native Claude hook, `codex: "hook"` a native Codex hook, `codex: "pending"` is kept off until a real Codex payload has been checked, `pi: "shell"` runs in `agent-shell` before each Pi shell command, and `pi: "extension"` runs from the Pi extension. Every native command is rendered behind a guard that exits 0 when its `requires` file is missing, because a missing hook script would otherwise exit 2, which Claude reads as a block. The command then exports `AGENT_HOOKS_HARNESS` (`claude` or `codex`; `agent-shell` and `pi-extension.js` set `pi`), so one hook script knows which harness called it. `render.py write` writes `agent-hooks/rendered/`, committed and drift-tested (`python3 scripts/workstation/agent-hooks/render.py write` after a change to `hooks.json`, `org-policy.md` or `managed-settings.json`): `claude-hooks.json` (a `managed-settings.d` drop-in), `codex-hooks.json` (`/etc/codex/hooks.json`) and `codex-requirements.toml` (the policy and `[features] hooks = true`). The shell-command guards run `homelab hook <name>` first (`cli/hook.go`, about 4 ms) and their Python script only when it does not answer, since starting Python costs about 70 ms on each of the 4 PreToolUse guards and on fixer-suggest after every Bash call. The Go side only lets through what the guard would let through silently; any doubt, a missing homelab or one too old to know `hook` runs the Python script, which stays the guard that blocks. Its `build-gate` is a full port of `build-gate-hook.py`. `agent-hooks/test_hook_fast_path.py` runs the rendered commands against the plain scripts and requires the same answer, with a missing and an old homelab too.

| Harness | How it runs the list |
|---|---|
| Claude Code | the playbook installs `rendered/claude-hooks.json` as `/etc/claude-code/managed-settings.d/50-agent-hooks.json`, which Claude Code merges into the managed settings; `managed-settings.json` itself holds no hooks. Per-user `settings.json` carries none of these hooks. |
| Codex | the playbook installs `rendered/codex-hooks.json` as `/etc/codex/hooks.json`, the system layer, which Codex marks managed and trusted by policy; `requirements.toml` pins `[features] hooks = true`. The playbook installs `hooks.json` before `requirements.toml`, whose old copy held hooks as tables, so Codex is never without them. Today: scan-guard and rm-guard before each shell command, fixer-suggest after it, presence heartbeat and release, auto-learn and the Langfuse trace (since 2026-12-19; before, the first four were `pending`). The Codex budget gate and turn-end ran here from 2026-12-19 to 2026-12-27. A Codex guard blocks with a `permissionDecision: deny` on stdout, as the rendered command sends stderr to `/dev/null` so a crash never reads as a block. Codex sends only the reply at `Stop`, so auto-learn also runs at `UserPromptSubmit` (hook `auto-learn-prompt`) and saves the prompt in `~/.cache/agent-hooks/auto-learn/<session>.codex-prompt` (0600), which its `Stop` run judges and removes; the rollout transcript is never read. The payloads in `agent-hooks/codex-fixtures/` follow Codex's hooks documentation; the UserPromptSubmit and Stop keys match real Codex 0.179.0 payloads recorded on 2026-12-19, and the tool events are not recorded yet (`test_codex_hooks.py`). |
| Pi | `"shellPath": "/usr/local/libexec/agent-hooks/agent-shell"` in each user's `~/.pi/agent/settings.json` (enforced by `install_pi_agent_hooks`): every Pi shell command, subagents and runs without extensions included, first passes scan-guard and rm-guard (a Claude-format `PreToolUse` payload; exit 2 or a `deny` blocks, a missing, crashing or slow guard lets the command run), then runs in the session's scope, `pi-<PI_SESSION_ID>.scope`, under the same 12G conversation cap, as Claude's `claude-command-scope` does with `claude-<session>.scope` (both call `agent-scope`, "Conversation scopes" below). That scope has `IOWeight=50`, half a person's tmux pane, so under iocost an agent's command yields the disk to a person (`docs/architecture/devvm-io-guard.md`, "iocost"). Both wrappers find the user bus in `$XDG_RUNTIME_DIR`, else `/run/user/<uid>`: T3 Code's service starts agents without `XDG_RUNTIME_DIR`, and until 2026-12-19 their commands ran uncapped. `agent-shell` also adds the user's login-shell environment that Pi lacks (`$SHELL -l -c 'env -0'`, cached in `~/.cache/agent-hooks/login-env.json` until a startup file changes; missing variables added, missing `PATH` entries appended, `ANTHROPIC_*` and `OPENAI_*` never), as Claude's shell snapshot does: without it `VAULT_ADDR` was unset in Pi. pi-fabric's nested `pi.bash` builds its own shell and ignores `shellPath`, so `pi-extension.js` registers Pi's own bash tool with `shellPath` set to `agent-shell` and pi-fabric's bash middleware marker (`Symbol.for("pi-fabric:bash-middleware:v1")`), which hands the same shell to every `fabric_exec` command. `~/.pi/agent/extensions/agent-hooks.js` links to `pi-extension.js`, which maps `PostToolUse` to `tool_result` (fixer reminder, presence heartbeat), `Stop` to `agent_settled` (presence release, and auto-learn; the person's words are the last `input` from the terminal or RPC, never a message an extension injected) and `UserPromptSubmit` to `input` (no Pi hook uses it today; a hook that refuses the prompt tells the user why, as a notice and as a displayed message in the transcript, since T3's Pi adapter can drop a bare notice). pi-subagents' children: a foreground child runs inside the parent Pi and loads none of its extensions, so `install_pi_agent_hooks` adds `pi-subagent-extension.js` to the user's `subagents.defaultSubagentOnlyExtensions`; a background child runs the ambient copy in pi-subagents' runner (`PI_SUBAGENT_CHILD=1`). In a child, `agent_settled` runs the `SubagentStop` hooks instead of `Stop`, as Claude Code does: presence release; auto-learn never judges a task brief. An agent that sets its own `subagentOnlyExtensions`, or a foreground one with its own `extensions` list, runs without them. |

**Agent-tool keys (2026-12-19):** each user's `MEMORY_API_KEY` and `PAGES_API_KEY` live in `~/.config/agents/keys.env`, mode 0600, one `NAME=value` per line, which `install_agent_keys` writes as the user. `homelab` reads the environment first, then that file, and refuses a file others can read, so memory and pages work the same in Claude Code, Pi and Codex with no copy in any harness's environment. `claude-command-scope` and `agent-shell` also export the file into the commands they run (a variable already set wins), for skills that check `$PAGES_API_KEY`. All three take only `MEMORY_API_KEY`, `MEMORY_API_URL`, `PAGES_API_KEY` and `PAGES_API_URL` from the file, so it can never hand a nested harness a name such as `ANTHROPIC_API_KEY`. The keys sat in the `env` block of `~/.claude/settings.json` until 2026-12-19, and Pi and Codex had to copy them or go without: `install_agent_keys` copies each value from there into `keys.env`, reads it back, and only then removes the five names (`MEMORY_API_KEY`, `CLAUDE_MEMORY_API_KEY`, `MEMORY_API_URL`, `CLAUDE_MEMORY_API_URL`, `PAGES_API_KEY`) from `settings.json`; a value that differs keeps them all, with a WARN. On a run with the admin Vault token it fills a key still missing from `secret/claude-memory` or `secret/pages-publish` `api_keys`, minting one when the map has none (`mint_api_key`). The presence hooks key each claim on the session that owns it, and a harness started from another one's shell inherits the outer one's session variables, so each shell wrapper (`agent-shell` for Pi, `claude-command-scope` for Claude Code) sets `AGENT_SESSION_ID` to its own session for the commands it runs, and `presence` reads it first; the heartbeat and release hooks pass their input's session as `PRESENCE_SESSION_ID`, above everything inherited, so a `claude -p` run from Pi's bash never releases the Pi session's claims. Codex has no command wrapper: a Codex started inside another harness files its commands' claims under the outer session, though its own hooks release only its own. Until 2026-12-18 each user had copies of the scripts in `~/.claude/hooks/`, wired into their own `settings.json`. On 2026-12-18 the provisioner replaced each copy with a one-line forwarder to the machine-wide script and removed the entries; that code went on 2026-12-19. The 21 forwarders stay: a Claude session started before then still calls them, and each exits 0 when its target is missing. `~/.claude/hooks` itself stays for `gitleaks-pre-commit.sh` and the user's own hooks. auto-learn judges only a person's words: it skips prompts T3 Code relayed from its tools (they start `[T3 Code:`), T3 triage runs, T3 delegated-task threads (`T3CODE_THREAD_ID`), `claude -p` runs (`CLAUDE_CODE_ENTRYPOINT=sdk-cli`) and `codex exec` runs, and the judge finds nothing in an agent-written brief. Each candidate is checked with `homelab memory recall` first; a recall that fails (the memory API's 503 or 504, a timeout, an unreadable answer) stores nothing and logs `auto-learn: recall failed` to `~/.claude/tmp/memory-recall-errors.log`, since a store without that check writes duplicates (2026-12-19). Tests: `python3 -m pytest -q scripts/workstation/agent-hooks`, `node --test scripts/workstation/agent-hooks/test_pi_extension.mjs`, `bash scripts/test-t3-provision-agent-hooks.sh`.

**MCP servers — one list per user:** a user's MCP servers are `~/.agents/mcp.json`, in Pi's `mcp.json` format, mode 600. `~/.pi/agent/mcp.json` is a symlink to it, and the user-scope `mcpServers` of `~/.claude.json` and the `[mcp_servers.*]` tables of `~/.codex/config.toml` are copies, written by `/usr/local/libexec/agent-hooks/mcp_sync.py` as the user under `flock ~/.agents/.mcp.lock`: Claude's through `claude mcp remove|add-json --scope user` with the entry on stdin, never a secret on argv; Codex's by editing only those tables (python3-tomlkit), then re-parsing. Pi-only fields are dropped for the other two, `enabled: false` means absent there, and a value Codex cannot express (a `${VAR}` or `!command` in a header) is skipped for Codex with a warning naming the server. `~/.agents/.mcp-synced.json` records what the last sync wrote to each harness, so a server added in Claude or Codex is imported into the list, and one deleted from the list is removed from the harnesses. `agent-hooks/mcp-policy.json` adds `playwright` (terminal-lobby's `tl-browser`) and `context7` to each list once, so a user who deletes one keeps it deleted, and removes its retired names (`tl-inbox`, `ha`, `claude_memory`, `playwright-shared`) everywhere. Its `superseded` map names, per default, url regexes for forms an older setup wrote; a list entry whose url fully matches one is replaced with the default, and the harnesses follow. `playwright` supersedes `http://localhost:<port>/mcp`, the per-user shared server that came before tl-browser. The context7 Claude plugin was turned off in every roster home on 2026-12-18; the code that did it went on 2026-12-19. The sync runs from `agent-mcp-sync@<user>.path` whenever the list changes, hourly from `agent-mcp-sync@<user>.timer` (a server added with `claude mcp add` or `codex mcp add` changes no watched file), and in the daily reconcile (`sync_user_mcp`, which enables both units after the session-store restore and `fill_mcp_secrets`; in a home the restore rebuilt, not before the fill has run). Output names only changes made; a failed `claude` call is one error line with claude's first stderr line, scrubbed of the entry's values, and is retried on the next run. A first sync with no state imports every harness server that is not retired, which is also how a rebuilt box gets the list back: the session store and the `mcp-secrets` Vault backup restore `~/.claude.json` and `~/.codex/config.toml`. Tests: `python3 -m pytest -q scripts/workstation/agent-hooks/test_mcp_sync.py`.

**Shared MCP servers (2026-12-28):** a stdio server in the list runs once per agent session. On 2026-12-28 wizard had 13 copies each of `workspace-mcp` (~145 MB) and the phpipam server (~58 MB), about 2.6 GB taken from the page cache of the shared disk (`docs/research/2026-12-27-devvm-disk/reads.md`, cut 1b), and a new session could time out waiting for their cold start under disk load. So a server that holds one user's account runs once for that user, as a system template unit with `User=%i`: `agent-mcp-google-workspace@<user>` and `agent-mcp-phpipam@<user>` (`playbooks/files/devvm/`), each on streamable HTTP at `127.0.0.1:<port>`, and the user's `~/.agents/mcp.json` names it as `{"url": "http://127.0.0.1:<port>/mcp"}`, which `mcp_sync.py` copies to Claude, Codex and Pi like any URL server. The playbook's `devvm_shared_mcp_ports` assigns the ports (wizard: 8720 and 8721), writes the transport, host and port to `/etc/agent-mcp/<server>-<user>.env`, and enables the instances. The user's own settings and secrets are `~/.config/agents/mcp/<server>.env`, mode 600, read before the pinned file so they cannot move the port, and kept in Vault as credential files (`docs/runbooks/devvm-credentials.md`). A unit whose settings file is absent does not start; `install_mcp_tools` installs the program and starts the unit once the restore has brought the file back. Neither server checks who calls it in this mode, so the `devvm_lobby` output chain resets any connection on `lo` to such a port from a socket not owned by the port's user (`meta skuid`), the same check that guards ttyd and the T3 ports; the servers also reject a foreign `Host` header, which stops a web page from reaching them through the owner's browser. Each unit runs at `Nice=10`, `IOWeight=50`, `CPUWeight=50`, with `MemoryMax` 512M (workspace) and 256M (phpipam), and restarts on failure. Sessions started before a switch keep their stdio copies until they end.

**Memory — homelab CLI hooks (rolled out 2026-06-21, deploy-fixed 2026-06-22):** the per-user `claude_memory` MCP was retired for the **homelab-memory hooks**: `auto-learn.py` (Stop), which runs machine-wide from `agent-hooks/hooks.json` (above). The compaction pair, `pre-compact-backup.sh` and `post-compact-recovery.sh`, was retired on 2026-12-19: it called the memory API with curl, injected the user's newest memories rather than the session's, and without an env key fell back to a June `memory.db`. auto-learn takes the last exchange (`last_user_message`/`last_assistant_message` from the hook input, else the last user and assistant text of Claude's transcript), skips a reply with no new user message, judges it with a bare `pi -p` on Haiku, checks `homelab memory recall` for a near-duplicate, and stores with the tag `auto-learned`. Every harness runs it as a short sync hook (timeout 10 s): it reads the exchange, then hands the judge and the store to a worker it detaches (a double fork into a session of its own, stdio on `/dev/null`) and returns, because `codex exec` kills an async hook when it exits (review of 2026-12-19). It exits at once inside its own judge (`AGENT_HOOKS_CHILD=1`), in a Pi subagent child (`PI_SUBAGENT_CHILD=1`), whose "user message" is a task brief, and in a `codex exec` run (the nearest `codex` process above the hook has `exec` or `e` among its arguments). The exchange reaches the judge on stdin, never on argv, which any user on the box can read with `ps`. The judge signs in with the user's own Claude token: `ANTHROPIC_OAUTH_TOKEN` comes from `CLAUDE_CODE_OAUTH_TOKEN` or `~/.config/claude-auth-sync/claude-oauth.env` when unset, and `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN` and `ANTHROPIC_BASE_URL` are removed, so it never bills an API key. A failed judge is one line in `~/.claude/tmp/memory-recall-errors.log`. The `homelab-memory-recall.py` UserPromptSubmit hook was retired for every user on 2026-11-09: it added about 6.7 KB to every prompt, and agents now recall on their own as their instructions say. **The provisioner binary itself now self-deploys from the repo** (step 0: `bash -n`-gated `install` + re-exec when `scripts/t3-provision-users.sh` differs from `/usr/local/bin/t3-provision-users`, guarded against re-exec loops / DRY_RUN mutation) — added after this very rollout sat committed-but-undeployed for a day (only the manual `setup-devvm.sh` had ever deployed the binary), so the hourly reconcile kept running the pre-memory version and emo/anca silently lost memory (recall + auto-learn never wired). **The homelab CLI rides the same clock (step 0b, 2026-07-10):** the reconcile rebuilds `/usr/local/bin/homelab` from `cli/` whenever the deployed binary's stamped version differs from `cli/VERSION` (since 2026-10-30 it builds origin/master's `cli/`, extracted in step 0a, and compares a hash of the source; see `cli/README.md` → Build / install) — the hooks exec this binary with current flags/verbs (`recall --json`, `store --link`, `get`), so hooks and CLI must deploy together (a pre-v0.13.0 `memory store` silently swallows `--link`'s value into the stored CONTENT); previously only a manual `setup-devvm.sh` run ever rebuilt it. A latent `set -e` abort in `install_memory` (a bare `[[ -d plugin-dir ]] && …` returning non-zero) was also fixed; it had killed the reconcile after the first user the first time it actually ran. auto-learn needs a memory key that `homelab` will find, in the environment or in `~/.config/agents/keys.env` (above) — the `homelab` CLI defaults the API URL, so **the key is the only hard requirement**; `install_agent_keys` reuses an existing key. Since 2026-12-16 a run that holds the admin Vault token mints a missing one into `secret/claude-memory#api_keys` (`mint_api_key`, a check-and-set write; the pages key the same way into `secret/pages-publish#api_keys`), and the service accepts it once the ExternalSecret syncs and Reloader restarts the pod (~80 s for everyone). A run without that token still only WARNs. Keyless (and CLI-less) are SILENT steady states in both hooks — preflights skip without touching `~/.claude/tmp/memory-recall-errors.log`, so a permanently keyless user never accrues per-prompt log noise (the log itself rotates once past ~256KB, and per-session recall seen-files idle >7d are pruned at session start). (`auto-learn.py` stores via the same URL-defaulting `homelab` CLI since 2026-06-22 (2169e0de) — the old direct-API/local-SQLite fallback note no longer applies; the key is the only hard requirement everywhere.)

**Memory — who reads what (2026-12-16):** reads were not filtered before this date, so every key read every memory. claude-memory now filters them per caller (its ADR-0008). A user reads their own memories, the ones shared with them, and the ones shared with `group:<name>` for a group they are in. `MEMORY_GROUPS` on the claude-memory stack lists the groups. Members of `admin` (wizard, muse, codex) read everything. A new devvm user needs no entry: they start with their own memories only.

**Memory — an external key, and provenance in the recall block (2026-09-16):** the memory
API's keys now carry a scope. `API_KEYS` still parses the flat `{"user": "key"}` shape as
`admin`, and additionally accepts `{"muse": {"key": "…", "scope": "external"}}`. An external
key reaches only ten allowlisted operations, cannot call `import`, `migrate-secrets`,
`/api/users` or the per-id secret endpoint, and cannot reach `/mcp/*` at all; every write it
makes is stamped `source:<user_id>` server-side, which the client can neither remove nor
forge. The reason this matters at the workstation layer: recall results reach every session on
the box, so an entry written by an outside assistant is indistinguishable from one Viktor
wrote unless something says so. The per-prompt recall hook rendered that tag inline
(`#13293 [facts] [via muse] (0.20) …`) until it was retired on 2026-11-09; since then `homelab memory
recall` and `get` print the same marker (cli v0.36.0). It is generic in the agent name, so a second external key needs no change
here. Note reads stay GLOBAL — recall, list and get carry no owner predicate, so an external
key reads every user's entries, which is a recorded decision rather than an oversight
(`docs/plans/2026-09-16-muse-memory-connector-design.md`). First consumer is Meta's Muse,
over the public Cloudflare path; it holds no tailnet node.

**Agent shell is bash (2026-12-27):** Claude Code's Bash tool runs `/bin/bash` for every user, set by `CLAUDE_CODE_SHELL` in `managed-settings.json`; people keep their own login shell. Under zsh, 640 agent commands in 30 days failed on zsh's `nomatch` (`grep --include=*.ts`, kubectl `custom-columns=...[0]`, often silently inside a pipe) and on a person's aliases (`time='"time"'`, `h`, `g`). Claude then writes `snapshot-bash-*` shell snapshots, and `claude-command-scope` runs a Bash tool call under the shell its snapshot name says, not `$SHELL`. zsh-guard, below, was retired the same day.

**Conversation scopes (2026-12-28):** an agent's Bash commands run in one systemd scope per conversation, `claude-<CLAUDE_CODE_SESSION_ID>.scope` or `pi-<PI_SESSION_ID>.scope` under the user's `app.slice`, not one `run-*.scope` per command. `agent-scope` (`/usr/local/bin`, called by `claude-command-scope` and `agent-shell`) joins the scope through the user manager's `AttachProcessesToUnit` (the scope has `Delegate=yes`, which that call needs; it also works for a T3 agent in `system.slice`), or creates it when the conversation's first command runs. A holder, `tail --pid=<claude or pi pid>`, keeps the scope between commands and exits with the agent; systemd stops the scope once the agent and its last command are gone. A per-user lock in `$XDG_RUNTIME_DIR/agent-scope.lock` serialises join-or-create, so parallel first commands create it once. Why: the kernel charges a file's page cache to the cgroup that first read it and keeps it there after the cgroup is gone, and a page evicted from a dead cgroup and read again from another one is not counted as a refault, so files every build reads never become working set. Measured on 2026-12-28 (kernel 6.8, MGLRU): 25,600 evicted pages read again from a new scope counted 0 refaults; from the same scope all of them counted and were activated. With a 160 MB cap, a 64 MB file re-read between 128 MB streaming reads was 0-48% resident with a scope per read and 48-66% with one scope. Before the change, 46% of the page cache sat in about 1,900 dead per-command cgroups (`docs/research/2026-12-27-devvm-disk/reads.md`, section 3). The scope keeps `IOWeight=50` and `OOMPolicy=continue`, and the agent process stays outside it, so a command that fills the cap loses its largest process, never the conversation. Its cap is 12G, from the prefix drop-ins `/etc/systemd/user/claude-.scope.d/` and `pi-.scope.d/60-agent-conversation-cap.conf`, which override the 6G that `scope.d/50-devvm-pane-cap.conf` gives every tmux pane. The cap is shared by all of a conversation's commands and the subagents it runs, background dev servers and files they leave in `/tmp` included, where each command had its own 6G before. At 6G, a conversation running 15 subagents' builds sat at its cap and its builds evicted each other's files (2026-12-28); with the build gate allowing 3 heavy jobs on the box, 12G covers 3 builds and the commands around them. Without a session id, or when the scope exists but cannot be joined, a command gets a scope of its own as before. The build gate marks agents by process tree, not cgroup, so it is unaffected; `devvm-io-guard` stops a scanner and its `xargs` parent, never a whole scope. Tests: `playbooks/files/devvm/agent-scope-test.sh`, `playbooks/files/devvm/claude-command-scope-test.sh`, `tests/claude-command-scope/test.sh`, `scripts/workstation/agent-hooks/test_agent_shell.py`.

**sleep guard (2026-12-27):** `agent-hooks/sleep-guard.py`, a Claude `PreToolUse` Bash hook, refuses a foreground command that can sleep more than 60 s in total, or more than 540 s in a subagent (the hook input has an `agent_id`; 2026-12-30, so a subagent waits for its background job in one call instead of polling it with `sleep 30; tail` calls that each re-read its context): `sleep N` counts N, a `while` or `until` loop that sleeps has no bound, a `for` loop multiplies by its item count, and `timeout D` caps what it wraps. A call with `run_in_background` always runs, and so does a Monitor call. Claude Code runs Bash-matched hooks for Monitor with `tool_name` "Bash", so the hook reads the call's real tool name from the transcript. Its message gives the waiting recipe that `org-policy.md` also states. Before it, single turns spent 46 to 137 minutes in `sleep 285; tail <output>` and `timeout 580 bash -c 'until ...'` loops; on the 17,378 foreground commands with `sleep` from the 30 days to 2026-12-27 it refuses 8,743 (2,584 of them unbounded loops).

**zsh guard, a PreToolUse hook for two zsh semantics (2026-08-15, retired 2026-12-27 when the agent shell became bash):** Claude Code's Bash tool runs each user's login shell, which here is zsh, and there is no setting to change that (`defaultShell` only covers input-box `!` commands; the Bash tool follows the passwd shell, visible as the `snapshot-zsh-*` files under `~/.claude/shell-snapshots/`). Agents write bash-idiomatic shell, and two zsh differences fail quietly rather than loudly: zsh does **not word-split** unquoted expansions, so `F='-a -b'; cmd $F` passes ONE argument and the command sees a single malformed flag (this is the git-crypt filter-flag shape that recurred here for months); and zsh **globs** an unquoted `word(...)`, so an unquoted conventional-commit subject like `fix(scope): x` raises "no matches found" and expands to nothing, silently taking the wrong commit subject. Both had been written to memory repeatedly and still recurred, because memory cannot intercept a command. `agent-hooks/zsh-guard.py` runs as a managed Claude `PreToolUse` hook with `matcher: Bash` (Claude only, from `hooks.json`), and exits 2 with the remedy attached. Managed means every Claude user, bash users too (breakglass, persona), so it acts only when `$SHELL` (the shell `claude-command-scope` runs commands with), or the passwd shell when `$SHELL` is unset, is zsh: under bash its `${=VAR}` rewrite is a "bad substitution". It is deliberately narrow — it fires only when a variable holding a whitespace-containing **flag list** is expanded unquoted, or a bare `word(` appears outside quotes — and it skips quoted values, arrays, `${=VAR}`, heredoc bodies (so the repo's own `git commit -F - <<'EOF'` convention is never blocked), arithmetic, command substitution and subshells. Calibration evidence: replaying 202 real Bash commands from one working session blocked exactly one — the command that had actually failed. Any exception inside the guard exits 0, so a bug in it can never block real work. Tests: `agent-hooks/test_zsh_guard.py`.

**zsh guard update (2026-10-16):** the word-splitting case is now fixed in place rather than blocked. When a flag-list variable is expanded unquoted, as in `G="git -c filter.git-crypt.smudge=cat ..."; $G push`, the hook rewrites `$G` to zsh's explicit split `${=G}` and returns the command as `updatedInput` with no permission decision, so Claude Code's own permission checks still run on the rewritten command. A form the rewrite cannot reach, such as `${G:-x}`, is still blocked. The `word(...)` glob case is still blocked. A quoted string inside `"$(...)"` is read as its own quoting level, so `"$(psql -c "select count(*)")"` passes. A process-substitution check added on 2026-10-13 was removed, because zsh runs `<(...)` and `>(...)` the same as bash. Replaying the 2,750 Bash commands of one long session gave 27 blocks before the change, 0 after, and 15 rewrites. Tests: `agent-hooks/test_zsh_guard.py`.

**Disk guard (2026-10-11):** the devvm disk shares a spindle with etcd, and on 2026-10-11 agent scans pushed etcd WAL fsync to 8.2 s. `agent-hooks/scan-guard.py` runs before every shell command of Claude Code (a managed `PreToolUse` hook) and Pi (`agent-shell`), and blocks greps across `~/.claude/projects` and `du`/`find`/recursive `grep` over `/`, `~` or any home before they run, including paths that come from loop variables and scripts the command runs. The root daemon `devvm-io-guard` clamps every user's login slice and T3 unit while IO pressure stays high and then stops the heaviest read-only scanner; builds are throttled, never stopped. Full design, thresholds and how to read its log: `docs/architecture/devvm-io-guard.md`. Since 2026-12-27 the build gate holds heavy builds and tests from every agent's process tree to 3 at once, and `agent-hooks/build-gate-hook.py` (Claude only) moves a heavy Bash call to the background when no slot is free: `docs/architecture/devvm-build-gate.md`. Tests: `agent-hooks/test_scan_guard.py`, `playbooks/files/devvm/devvm-io-guard-test.py`.

**rm guard (2026-10-12):** Claude Code checks `rm -r` for a path that an empty variable would turn into `/` or a top-level directory, and it asks a person about that shape even in a session started with `--dangerously-skip-permissions`. Unattended sessions then waited on an "approve this command" card, first seen for `rm -rf $S/$b` inside a `for` loop. `agent-hooks/rm-guard.py` runs before every shell command of Claude Code (a managed `PreToolUse` hook), Pi (`agent-shell`) and, since 2026-12-19, Codex (`/etc/codex/hooks.json`). It blocks that shape before Claude Code's check sees it and asks the agent to write the path with `${VAR:?}`, which Claude Code runs without asking. It follows what Claude Code 2.1.296 did in a bypass scratch session: inside a loop or an `if`, earlier assignments do not count, and outside one, literal assignments do. It is stricter in one place: `rm -r $UNSET/zz` ran there without asking and is blocked here. Replayed over 10,772 Bash commands from 80 recent transcripts, it blocked 5, all of them that shape. A second Claude Code check gave the same card the same night, with the reason "This command passes a shell -c script that runs rm, and Claude Code could not check the script for dangerous removals", although the script had no `rm` in it. It fires when a command that wraps `sh -c` or `bash -c` takes a variable before the shell (`kubectl exec $P -- sh -c '...'`) and the command line holds `&&` or `||` anywhere. rm-guard blocks that shape too and asks for `set -e` with `;` between the statements, or `if ...; then ...; fi`, both of which Claude Code ran without asking. Of the Bash commands in the same 80 transcripts it flagged 24, most of them test commands; the 4 made after `claude.permission_asked` went live had all been prompted. A third check raised the card four times in one subagent later that morning, for `cd $S && rm -f out/*`, with the reason "This command changes directories before the removal, so the relative glob target cannot be statically resolved". In headless `claude -p --dangerously-skip-permissions` runs it asked, for `rm -f` as well as `rm -r`, when the last part of a relative target was exactly `*` after a `cd` to a variable or a relative path, a `pushd`, or a second `cd`; and for a bare `*` or `"$PWD"/*` with no `cd`. rm-guard blocks those and asks for `"${PWD:?}"/out/*`, which Claude Code ran without asking. Replayed over 8,776 Bash commands from the open sessions' transcripts, it flagged 5, all that shape. The same evening a workflow and the renovate session hit the second reason again, for `bash -c` scripts with no `rm` in them, such as a function running `curl -w "%{http_code}" "$1"`. The rule, read from the 2.1.296 source, asks when the `-c` script may run rm (the word `rm`, a brace expansion, or a `$` straight after `; & | ( ) { }`), cannot be read (over 2,000 characters, `alias` or `IFS`, or `$1`/`$@` together with a single quote, a function definition, `eval`, `source` or a `$VAR` command), and has `rm` or a `$word` in command position after a plain split on `; & | ( ) { }`, which is how `"%{http_code}" "$1"` reads as a command named `$1`. rm-guard blocks that and asks for the same script on stdin, `bash <<'SCRIPT'`, which skips the check; all four scripts ran that way. Over the same 8,776 commands it flagged 4, and the two tested in a headless bypass run both asked. Tests: `agent-hooks/test_rm_guard.py`. Claude Code 2.1.296 has off switches for two of these checks, and managed-settings.json sets both for every user: `CLAUDE_CODE_DISABLE_INLINE_SHELL_RM_PROMPT=1` turns off the shell -c check (both reasons above), and `CLAUDE_CODE_DISABLE_SUBSTITUTION_RM_PROMPT=1` the one for `rm -r $(...)`. The empty-variable and cd-then-glob checks have no switch, so rm-guard stays for those; its shell -c rules are kept as a second line in case a session starts without the env. The prompts were traced with terminal-lobby's `claude.permission_asked` event, which records Claude Code's reason for each prompt the lobby's mod holds. Since 2026-12-19 only the first shape, an `rm -r` path an empty variable turns into `/`, blocks in every harness; the shell -c, cd-then-glob and unreadable `-c` shapes mirror Claude Code's own card, so they apply only when `AGENT_HOOKS_HARNESS` is `claude` or unset. Pi and Codex have no such card, and shape 4 had blocked a Pi `sudo -n bash -c` with no `rm` in it. There the first shape's message names no Claude card.

**Compaction at 300k tokens (2026-12-30):** the same file sets `"autoCompactWindow": 300000`, so every session and subagent compacts at about 300k tokens of context. With the 1M window Opus 5.5 threads ran to 400-960k: in the 90 days to 2026-12-30, requests over 200k of context cost $33k at list price, and only 25 of 126 main threads that passed 400k ever compacted. Each request re-reads the whole context, so a smaller window is cheaper per request. One session can still change it with `/autocompact` (plan `docs/plans/2026-12-30-token-cost-cuts.md`).

**Subagent wait cap (2026-12-18 to 2026-12-22, removed):** Claude Code cached a subagent's prompt for 5 minutes, so a subagent that blocked longer rewrote its whole context at the cache-write price: 6,503 times and $7,588 from 2026-09 to 2026-12-18 (`~/code/docs/reference/claude-token-usage-2026-12-18.md`). `presence-tag-agent` cut a subagent's Bash `timeout` to 270 s, and the managed `claudeMd` told subagents to wait in steps under 4.5 minutes. `managed-settings.json` now sets `subagentPromptCacheTtl: "1h"`; a probe subagent on 2026-12-22 (Claude Code 2.1.355) wrote all 42,169 cache tokens at the 1h TTL and none at 5m. The cap and the rule were removed. `presence-tag-agent` keeps its presence export and stays the last `PreToolUse` Bash hook, because Claude Code keeps only the last hook's `updatedInput` (`test_render.py` checks the order). Tests: `playbooks/files/devvm/presence-test.py`.

**Writing-style check (2026-09-02 to 2026-09-28, removed):** `claude-hooks/unslop-check.py` was a Stop hook that read each finished reply and asked for a rewrite when it found a mechanical style problem (an em dash, a curly quote, one of ~20 banned words, a bold-label bullet, and until 2026-09-28 more than 300 prose words). It was added because the em-dash rule alone had not changed the habit: 6,068 em dashes over 7,302 replies in the week before. It was removed because a Stop hook runs after the reply is already on screen, so every block showed the user the reply twice. By then the share of replies containing an em dash had fallen from 35-66% a week in August to 0.7-1.7% in the last two weeks of September (sampled from one user's sessions), and most remaining blocks came from the length cap. The drop overlaps with other changes, so how much of it the hook caused is not known. The style rules stay in each user's AGENTS.md.

**One skills folder (2026-12-19):** every roster user's skills live in `~/.agents/skills`, which Pi and Codex read natively. Claude Code reads only `~/.claude/skills`, so `link_claude_skills` in the provisioner links each skill there as `~/.claude/skills/<name> -> ../../.agents/skills/<name>`, as the user. A real skill folder found only in `~/.claude/skills` (emo's own, Ivan's upstream set, a lobby install) moves into `~/.agents/skills` and is linked back; when `~/.agents/skills` already has that name, both stay and the run logs a WARN. A link of that shape whose skill is gone is dropped; nothing else is deleted. The skills updater installs upstream skills with `-a claude-code -a codex` for everyone, so the CLI keeps the real copy in `~/.agents/skills` (a `/usr/local/share/claude-skills/<user>/agents` file overrides that; none exists). `skills update` reinstalls for every agent it detects, Pi included, and links `~/.pi/agent/skills/<name>` into `~/.agents/skills`, which Pi then loads twice; the updater removes each such link after its run (`drop_pi_skill_links`). Tests: `bash scripts/test-t3-provision-skills.sh`, `bash playbooks/files/devvm/claude-skills-update-test.sh`. Plan: `docs/plans/2026-12-19-agent-setup-simplify.md` (P5).

**Pi's counterparts of Claude Code's built-ins (2026-12-19):** three things Claude Code has built in reach Pi through the shared setup, for every roster user.

| Claude Code | Pi |
|---|---|
| WebSearch, WebFetch | the `pi-web-access` package, which `install_pi_packages` installs once per user when `~/.pi/agent/settings.json` does not list it (`PI_SHARED_PACKAGES`); `pi-update` keeps it current. Its default search is Exa's keyless MCP endpoint; a session starts with one `web_enable` tool that adds `web_search`, `fetch_content`, `source_check` and `get_search_content` when the model needs them |
| the session scratchpad in the system prompt | `pi-extension.js` makes `/var/tmp/pi-<uid>/<cwd with / as ->/<session id>/scratchpad` (`pi-<uid>` at 0700) and names it in a `scratchpad` prompt section on every run. `TMPDIR` is left alone, as Claude leaves it |
| project skills in `.claude/skills` | a repo keeps its skills in `.agents/skills`, which Pi and Codex read, and links each into `.claude/skills` for Claude (infra does this for cluster-health, home-assistant and lithophane) |

**Agent skills — self-service between users (2026-08-19, replacing the vendored allowlist):** each user's skills live in their own `~/.claude/skills`, and moving one between accounts is now a user action in the lobby's Settings overlay rather than a reconcile step. The **Skills group** (terminal-lobby `docs/adr/0011-skills-move-between-users-by-copy.md`, backed by `skills-api` on `:7688`) lists what an account loads, what every other terminal account has with a `same`/`differs` verdict, and installs a **copy** into `~/.claude/skills/<name>` with its provenance recorded in `.manager.json`. Visibility is total and symmetric, which grants nothing new — `/home/wizard` is `751` with `.claude/skills` at `775`, so those files were already readable, and the admin reads a `0700` home through the sudo they already hold. Because peer homes are `0700` in the other direction, an install runs as **two** users: `skills-api` packs the skill in a privileged child as the owner and unpacks it in another as the recipient, so it works both ways rather than only admin→user.

*What this replaced:* until 2026-08-19 the reconcile's `install_skills` gave users on a `SKILL_USERS` allowlist (`emo`) their own copies of a 17-skill snapshot vendored at `scripts/workstation/claude-skills/`, copied into `~/.agents/skills/<name>` with a relative symlink from `~/.claude/skills/`. That reliably got a starter set onto the box; two things it did not do were refresh a copy after its first install, and let each person choose their own set. The function, the allowlist and the snapshot were removed together; **existing copies on disk were left exactly as they were**, so emo keeps all 21 of his and wizard can install any of them from him. Since 2026-12-19 `~/.agents/skills` is every user's one skills folder ("One skills folder" above), and the manager treats each `~/.claude/skills` link into it as an ordinary skill.

**Onboarding state self-heals (2026-06-15):** `~/.claude.json` is a single file that ALL of a user's concurrent `claude` processes (the ttyd terminal, agent/SDK sessions, and their `t3-serve` instance until terminal-lobby ADR-0045 retires it) read-modify-write, so a stale writer periodically drops top-level keys — including `hasCompletedOnboarding` — which bounces the next *interactive* session back to the first-run "Choose the text style" wizard even though the user is fully logged in (credentials live in the SEPARATE `~/.claude/.credentials.json`, untouched by the race; first observed for emo 2026-06-15). The launcher (`skel/start-claude.sh`) now idempotently re-asserts `hasCompletedOnboarding` (+ `lastOnboardingVersion`) in `~/.claude.json` right before it runs `claude` — merge-only, never clobbers other keys, no-op if jq is missing or the file is empty/corrupt. And since the launcher is a per-user copy that `/etc/skel` only seeds at account creation, the reconcile's new `deploy_user_launcher` step re-copies `skel/start-claude.sh` into every non-admin home (copy-if-changed) so launcher edits now reach EXISTING users within the hour — `.tmux.conf` is deliberately NOT re-copied (terminal-lobby appends its own managed section to it).

**Claude Code runtime — native, per-user (2026-06-15):** `claude` is the **native** install (`~/.local/bin/claude` → `~/.local/share/claude/versions/<v>`, self-updating; `installMethod: native`) — NOT npm-global or npx. It is the runtime for both the ttyd launcher and each user's T3 server. Node is on the box for npm tools such as `npx t3@latest`, which bootstraps a new user's T3 (not claude); per-user native claude is provisioned by the reconcile's `install_user_claude_native` (covers terminal + t3, idempotent, skip-if-present) and self-bootstrapped by `start-claude.sh` on first launch — both via the official `https://claude.ai/install.sh`. The legacy machine-wide `npm install -g @anthropic-ai/claude-code` bootstrap and the launcher's `npx` fallback were removed; existing users had already auto-migrated to native, and the npm-global dir was empty. **PATH (`~/.local/bin`, where the native binary lives):** ensured three ways — `/etc/profile.d/10-local-bin.sh` for login shells (machine-wide, fresh-user-safe), `start-claude.sh` itself (the launcher runs in tmux's non-login env that skips the user's shell rc), and each user's `t3code.service` (`Environment=PATH=%h/.local/bin:…` in `t3code-devvm.conf.j2`).

**The agent pool (2026-12-21, ADR-0052) supersedes the identity half of the next paragraph:** a user with roster `agent_pool: true` reaches Claude through the Pool with their own Client key (`docs/architecture/agent-pool.md`); their setup-token below stays as the rollback path. Every active user's setup-token was already minted from Viktor's one Meta seat, so per-user identity at Anthropic had gone before the Pool; the OS user and the Client key tell users apart.

**Claude authentication — per-user, self-renewing, Vault-recoverable (2026-06-20):** every roster user logs in with their OWN Enterprise identity; shared `CLAUDE_CODE_OAUTH_TOKEN` injection was removed because environment auth outranks local login and collapses identity/audit/quota. Claude owns access-token refresh in `~/.claude/.credentials.json`. A system template timer (`claude-auth-sync@<user>.timer`, every 6h) renews a dedicated 32-day periodic Vault token, validates Claude with real non-persistent Haiku inference (`auth status` can lie during a 401), backs up only `claudeAiOauth` to `secret/workstation/claude-users/<os_user>`, and performs one atomic Vault restore/retry on failure while preserving `mcpOAuth`. Vault policy `workstation-claude-<os_user>` isolates every path; the roster generates policies for present and future users. A hard refresh-token revocation still requires the affected person to complete SSO—there is no supported noninteractive bypass. Loki alert `WorkstationClaudeAuthInvalid` surfaces exhausted recovery. Runbook: `../runbooks/claude-auth-renew-workstation.md`.

**Credentials, Vault renewer and dotfiles on a rebuilt box (2026-11-11):** each user's hand-made credential files (SSH and GPG keys, Git PATs, gh, gcloud, docker, the admin kubeconfig) are KV secrets under `secret/workstation/<user>/files`, written by `scripts/workstation/workstation-creds.sh capture`. The provisioner's `restore_user_credentials` puts back whichever of them are absent, but only when it runs with an admin Vault token, which the daily run does not have; on a rebuild an admin runs it once with one. `install_vault_token_renew` installs `vault-token-renew` and its timer for every user the script has a token scope for, and mints `~/.vault-token` when absent on such a run. A roster `dotfiles: owner/name` row gets `chezmoi init` and an apply once, on a box with no chezmoi source yet (wizard: `viktor/dot_files`, which also carries his user units; emo: `ebarzin/dotfiles`), skipping encrypted entries and every regular file under `~/.claude` and `~/.codex`, which the session store restores. A row's `extra_groups` adds groups beyond the tier's, from an allowlist of one (`docker`; emo has it). `install_agent_keys` writes the user's memory and pages keys into `~/.config/agents/keys.env` (0600, as the user) from `secret/claude-memory` and `secret/pages-publish` when absent. An admin token given to the run stays in a variable the script does not export and reaches only its root-run vault calls, never a `runuser` step. The four wildcard KV reader policies deny `secret/workstation/+/files` and `loose`. The provisioner's other deployed inputs (tmux-persist, the launcher; agent-hooks until 2026-12-19, now the playbook's) come from infra `origin/master` since the same day, on both passes of a self-deploy, when wizard's hourly `git pull` cron on the main checkout was dropped; `k8s-node-drift-check` also runs from an export of `origin/master` since then. Runbook: [devvm-credentials](../runbooks/devvm-credentials.md).

**Per-user browser MCP — playwright, reproducible from git (2026-06-16):** every user (incl. the admin) gets their OWN isolated `@playwright/mcp` server so their concurrent Claude sessions don't fight over tabs (`--isolated` → a fresh browser context per MCP connection), once reached from Claude through a user-scope `playwright → http://localhost:<PLAYWRIGHT_PORT>/mcp` entry; the entry is now tl-browser (below). Mechanism: **system-level template units** `playwright-mcp@<user>.service` + `playwright-snapshot-refresh@<user>.{service,timer}` (`User=%i`, sourced from `scripts/workstation/playwright/`, installed by `setup-devvm.sh` §9e — system manager, so NO systemd --user / linger). `roster_engine.py` allocates a sticky per-user `PLAYWRIGHT_PORT` (`PLAYWRIGHT_BASE_PORT=8931`); the reconcile's `install_playwright()` writes it, installs the person's own hub config `~/.config/chrome-hub/hub.json` (staged from Vault per person by `stage-chrome-hubs.sh`, run from `setup-devvm.sh` §8c, since the daily root reconcile has no Vault token; one hub per person since 2026-11-08, see `chrome-service.md`), and `enable --now`s the instances (idempotent — never restarts a running server). The `@playwright/mcp` version is **pinned** in the unit (the `@latest`-silently-rolls-the-fleet footgun — see `T3_PIN`). Replaced the earlier hand-made `~/.config/systemd/user/playwright-*` units (pre-migration emo/anca had servers running but never wired into their `.claude.json`). **The 2026-06 migration enabled the new instances but did NOT retire the old ones**, and that gap went unnoticed until 2026-08-14: the legacy user units kept running with their own HARDCODED `--port`, so every system instance crash-looped on `EADDRINUSE` from 2026-07-29 onward — `NRestarts` 184,967 (wizard) / 185,181 (emo) / 187,422 (ancamilea), i.e. **all three users had no working browser MCP for ~16 days**. The ports were also cross-wired (wizard's legacy unit held ancamilea's 8931 and hers held wizard's 8933), which makes the symptom read as one user squatting on another's port when in fact each was blocked by the fleet's own leftovers. `install_playwright()` now calls `retire_legacy_playwright_units()` first — stop, disable, and rename each legacy unit to `<unit>.superseded-by-system-unit` (renamed rather than deleted, so the retirement is visible and reversible) — before enabling the template instance; idempotent, so an already-migrated or never-affected user is a no-op. Cookie-warming pipeline + ops: `../runbooks/chrome-service-snapshot.md`.

**Per-session browsers — tl-browser (2026-10-01):** terminal-lobby's package installs `/usr/local/bin/tl-browser`, a stdio MCP launcher that gives each Claude session its own headless Chrome, shown live in the lobby and taken over by the person when they want (terminal-lobby ADR-0035). Chrome starts on the first browser tool call, is frozen after 10 idle minutes and closed after 2 frozen hours or when the agent calls `browser_close`; each one runs in a `systemd-run --user --scope` inside the user's `tl-browser.slice` with `MemoryHigh=1G`, `MemoryMax=1536M` and `CPUQuota=300%`. The `playwright` entry is a default of `agent-hooks/mcp-policy.json` (stdio `/usr/local/bin/tl-browser`), added to each user's MCP list once and copied to all three harnesses by `mcp_sync.py`; there is no http default, since the shared server's port differs per user and the playbook installs terminal-lobby on every devvm. `install_playwright()` only reads the entry: when the user's `~/.claude.json` names tl-browser, it records the switch time once in the root-owned `/var/lib/t3-provision/playwright-stdio-<user>.since`. An old `http://localhost:<port>/mcp` entry, and the `playwright-shared` entry for the same server, are replaced or removed by the policy's `superseded` and `retired` lists on the next sync. An entry the user chose themselves keeps the shared server running. Claude reads `~/.claude.json` at launch, so sessions started earlier still use the shared server; `playwright-mcp@<user>` stays enabled until every running `claude` process of that user started after the recorded time, and is then disabled. `playwright-snapshot-refresh@<user>.timer` stays on, since tl-browser reads the same storage-state file. Parked users are unchanged. `playwright-reaper` covers both kinds of browser. Tests: `bash scripts/test-t3-provision-playwright.sh`, `python3 playbooks/files/devvm/playwright-reaper-test.py`.

**Agent inbox (`homelab inbox`):** every person on the roster has a stored inbox, whatever tool they use (`viktor/agent-inbox` `specs/001-agent-inbox`, ADR-0001 there). The `agent-inbox` daemon, a system service under its own account that needs no Terminal Lobby service, keeps the messages in the `inbox` database on the shared Postgres and serves them on `/run/agent-inbox/inbox.sock`, which names the caller by its peer credentials, so no one can send in another person's name. `homelab inbox` is the only client: it reads attached files as the sender and saves received ones under the reader's `~/inbox/<conversation>/` as the reader. Delivery runs as each person: the user service `agent-inbox-deliver` (`homelab inbox deliver`), which `t3-provision-users` enables for each member whose T3 runs, hands each new message to the member's T3 thread that owns the conversation, or starts an Inbox thread, through the member's own `t3` command, with no token or `sudo` across accounts. The member's switch "Agents answer new conversations" (`homelab inbox auto-answer`, on by default) decides whether an Inbox thread answers with read-only checks or shows the message and waits. A session outside T3 that wants to wait for a reply runs `homelab inbox watch`. The managed settings allow `Bash(homelab inbox:*)` (see the permission rules above). The first version's T3 delivery and its `tl-inbox` MCP server are gone; `tl-inbox` stays a retired name in `agent-hooks/mcp-policy.json`, so `mcp_sync.py` removes any leftover registration. Operation: [agent-inbox runbook](../runbooks/agent-inbox.md).

**Infra access:** non-admins get their own **writable, git-crypt-LOCKED** clone of the (public) infra repo — code/docs plaintext, secret files (`*.tfvars`, `secrets/**`) stay ciphertext. Its location depends on the per-user `code_layout` in `roster.yaml`: `single` (default) puts the clone AT `~/code`; `workspace` makes `~/code` a plain directory of per-project clones — the infra clone at `~/code/infra` plus each roster `repos` entry cloned from Forgejo `viktor/<name>` **as the user** (their PAT authenticates, so private repos work; clone failures WARN and retry next hour). Flipping a user to `workspace` auto-migrates their existing `~/code` clone to `~/code/infra` (local branches/dirty state survive; running processes follow the moved inode). ancamilea = workspace + `tripit` since 2026-06-10. The provisioner clones infra anonymously from the public GitHub mirror; **contribute access is wired per-user on top** (see below). The apply boundary still holds (`scripts/tg apply` needs an admin Vault token + cluster RBAC), but **pushing `master` is NOT inert** — the Forgejo→Woodpecker webhook fires `.woodpecker/default.yml` (`event: push, branch: master`, `require_approval: forks` only), which terragrunt-applies changed stacks. `master` is **branch-protected on Forgejo** (force-push disabled for everyone — history is append-only; push + merge whitelists = `viktor` + explicitly granted users, deploy keys allowed). **Fork pull requests (2026-11-15, enforced-identity plan):** until then `ebarzin` (emo) was on the whitelist and pushed straight to `master` (allow-then-audit, Viktor, 2026-06-10). A push to master is an admin apply, so the push list is now `viktor`, `infra-agent` and `renovate-bot` (`stacks/forgejo-acl`), `ebarzin` reads the repo, and non-admin clones push to a `fork` remote (`<forgejo-user>/infra`, wired by `wire_fork_remote`) and open pull requests, which Woodpecker runs only after Viktor approves them. **Since 2026-12-14 `ebarzin` is back on the push and merge lists** (Viktor: emo lands infra changes without asking): his roster row has `infra_push: true`, so `wire_fork_remote` keeps his `fork` remote but sets no push default, and his pushes land on master. The tracking burden moves to: (a) **commit messages that record what + why** (the agent instructions in AGENTS.md and the managed claudeMd require the body to paraphrase the user's request), (b) the **`notify-nonadmin-push` Slack audit step** in `.woodpecker/default.yml` — every master push by a non-admin author is posted to Slack (admin pushes and the `renovate-bot` account's version bumps are not), and (c) non-admins **never use `[ci skip]`** so every change fires the pipeline (and thus the audit feed). Users NOT on the whitelist fall back to `<user>/<topic>` branches + PRs. **Clones stay fresh automatically** (2026-06-10): the daily `t3-provision-users` reconcile runs `refresh_user_clone` over every managed clone — the infra clone and any workspace repos (fetch all remotes + fast-forward `master`, ONLY when on master with a clean tree and an upstream — dirty trees and local commits are left alone with a WARN) — and also `wire_forgejo_remote`, which idempotently adds the documented `forgejo` remote + `forgejo/master` upstream to infra clones that predate that contract. `start-claude.sh` does the same freshen at session launch (10s fetch cap per repo so an offline remote never stalls the session; workspace layouts freshen each repo under `~/code`).

**Contribute access (per non-admin, manual — the anca/tripit PAT precedent):**
1. Add their Forgejo user as a **write** collaborator on `viktor/infra` (`PUT /api/v1/repos/viktor/infra/collaborators/<login>`).
2. Mint a PAT — the admin REST endpoint 404s here, use the in-pod CLI: `kubectl -n forgejo exec deploy/forgejo -- su -s /bin/sh git -c "forgejo admin user generate-access-token --username <login> --token-name devvm-git --scopes 'write:repository,write:issue,write:user'"`. `write:issue` lets the `file-issue` skill file as the user; `write:user` lets `cloud new` create a repo the user owns (Forgejo checks it for that), and also lets the token change the account's own settings and keys. emo's token was re-minted this way on 2026-11-15.
3. Install it in their `~/.git-credentials` (`https://<login>:<token>@forgejo.viktorbarzin.me`, mode 600) + `git config --global credential.helper store`, set `user.name`/`user.email`.
4. The reconcile wires the clone side automatically (`wire_forgejo_remote`): `forgejo` remote + `master` tracking `forgejo/master` on every non-admin infra clone (origin stays the anonymous GitHub mirror). No manual step since 2026-06-10.
5. (Optional — Viktor's call per user) Grant direct master push: add their login to the `master` branch-protection push + merge whitelists (`PATCH /api/v1/repos/viktor/infra/branch_protections/master`). Done for `ebarzin` 2026-06-10.
6. Verify: branch push succeeds; a `master` push succeeds for whitelisted users and is rejected with `Not allowed to push to protected branch` otherwise.

**Web-terminal session persistence (2026-06-10):** the tmux-based web terminal's named sessions (each running one Claude conversation) survive devvm reboots — `tmux-persist-save.timer` (5-min) snapshots every terminal user's sessions (name, cwd, conversation uuid), and `tmux-persist-restore.service` recreates missing sessions at boot with `claude --resume <uuid>` (per-session idempotent). Since 2026-08-14 the store is a **series** under `/var/lib/tmux-persist/snapshots/<user>/<ts>.tsv` rather than one rewritable manifest, written only when the session set changes and pruned to the newest 200 (~3 weeks at the measured ~10 changes/day); `<user>.tsv` is a symlink to the newest, so the boot path and the manifest cannot disagree. That exists because a **partial** loss — the tmux server alive while the processes inside sessions are killed — used to be overwritten by the next save before anyone could restore from it (2026-08-14 and 2026-07-18). A deliberate kill is now recorded as a tombstone in `<user>.forgotten.tsv` rather than by deleting a row, since deleting one would erase the session from every older snapshot too. The conversation uuid is read straight from the claude process's argv — the `--session-id` that `start-claude.sh` pins on every fresh launch (added 2026-07-26), or the `--resume` a restore carries — so it is correct **per-process**. This replaced a "newest transcript by mtime in the cwd-slug dir" guess that mis-attributed concurrent sessions: since a user's sessions all share ONE project dir (all cwd'd in `~/code`), the guess collapsed many session names onto whichever conversation was most active, so a restore reopened every tab on the SAME conversation (emo, up to 11/13 tabs — root-caused + fixed 2026-07-26; `uuid_of_claude` keeps a name-matching then mtime fallback only for a session started without either flag). The binary self-deploys from the repo each reconcile (`sync_tmux_persist`), like the managed config. The web terminal also exposes an **on-demand "Restore sessions" button** (terminal-lobby: `tmux-api` → the validated root `tmux-restore-user` wrapper → `tmux-persist`): the boot-only restore service never fires when an **OOM kills sessions *without* a reboot** (the common case under multi-user memory pressure), so the button covers that gap. It opens a **picker** (`GET /snapshots`, `GET /snapshots/<ts>`, then `POST /restore` with a `{snapshot, sessions[]}` body) showing which snapshot versions exist, how each compares to what is running, and per session what restoring it would do — recreate it, restore alongside as `<name>-<HHMM>` when the name is taken by a different conversation, or resume in place when a session outlived its Claude. Rows resolve server-side so the vanilla lobby and the v2 SPA cannot drift. Since 2026-09-26 every restored session is stamped `@tl_origin user` in the same tmux call that creates it (before that, restores came back unstamped and the lobby treated them as system sessions), `restore-one` takes an optional first message for the resumed claude and resumes in place when a session survived as a bare shell, and tl-session-watch calls it on its own when the pane memory cap kills a conversation (terminal-lobby ADR-0033). Since 2026-09-27 a suspended session's dead pane is saved with its start folder and its `@claude_transcript` conversation. Since 2026-10-24 a restore that has to start the user's tmux server starts it with `systemd-run --user --scope` under `user@<uid>.service`, so the server no longer joins the caller's cgroup: at boot that was the restore oneshot, which systemd tears down when it exits (emo's 11 restored sessions died 6s after the 2026-10-23 restore), and from the picker it was `tmux-api.service`. The restore waits up to 60s for the user's systemd manager and falls back to a plain spawn with a WARN when it never answers. This is a **tmux/terminal-surface** feature, deliberately outside the t3 namespace: the t3 chat surface persists its own threads (`~/.t3` state, plus the daily `t3-backup-state` dump), and Claude conversations themselves were always durable (`~/.claude/projects/`) — what this adds is the volatile tmux wiring.

**Per-pane memory cap (2026-08-16):** the paragraph above exists because an OOM
can kill sessions *without* a reboot, so the boot-only restore never fires. That
is now much rarer, because each tmux pane runs in its own transient
`tmux-spawn-<uuid>.scope` (tmux 3.4 links libsystemd) and a single top-level
drop-in `/etc/systemd/user/scope.d/50-devvm-pane-cap.conf` caps every one of
them at `MemoryMax=6G` with `OOMPolicy=continue`. At the cap the KERNEL picks
the victim from inside that pane, by raw RSS and with `memory.oom.group=0`, so a
5 GB build a session spawned dies while the ~0.5 GB claude that spawned it keeps
running — and no other user's panes are touched. (That held when one spawned
process outgrew claude; pools of smaller test workers still led to seven claude kills
between 2026-08-30 and 2026-09-25. Since 2026-09-27 the Bash commands Claude runs
go into a scope outside claude's through `CLAUDE_CODE_SHELL_PREFIX` and the same
6G drop-in, so commands no longer share claude's cap; see the addendum in
`docs/plans/2026-08-16-devvm-pane-memory-cap.md`. Since 2026-12-28 that is one
scope per conversation, below.) Before this, the box-wide
`earlyoom` was the only guard that ever fired, and its `--prefer` list contained
`claude`: over the 30 days to 2026-08-16 it made 100 kills, **89 of them
conversations**, at a mean of 600 MiB reclaimed each. `OOMPolicy=continue` is
load-bearing rather than decoration — a scope defaults to `OOMPolicy=stop`, so
systemd tears the whole pane down after a correct single-process kill. The
restore picker is now the fallback for what still gets through (a pane started
before the guard shipped, or a consumer with no pane scope such as a
claude still hosted by `t3-serve`; since terminal-lobby ADR-0045, threads
started from T3 Code are lobby panes), not the first line of defence. Diagnose an unexplained
`Killed` with
`homelab logs query '{job="devvm-journal"} |= "Memory cgroup out of memory"' --since 24h`.
Design + measurements: `../plans/2026-08-16-devvm-pane-memory-cap.md`; history in
addenda 4-5 of `../post-mortems/2026-06-22-devvm-mem-io-overload-containment.md`.

**T3 wedge watchdog (2026-07-09):** `t3-watchdog.timer` (minutely) probes each user's running `t3code.service` on its local `T3_PORT`; three consecutive failures on an `active` unit past its 600s startup grace (120s until 2026-12-12: slow cold starts of up to 388s were being restarted as wedges) restart it through the user's manager (T3's launcher keeps its own update rollback), with a 3-per-30-min flap cap (`WATCHDOG-EXHAUSTED` → critical alert). Exists because `OOMPolicy=continue` can leave a wounded main process holding an `active` unit with a dead or livelocked listener that `Restart=on-failure` never sees (2026-07-08 + 2026-07-02 incidents). It skips a user whose launcher is mid-update, stands aside while `/run/t3-autoupdate.lock` is held for maintenance, and restarts regardless of "active" sessions: a dead port means they're already broken. Alerts `T3WatchdogRestarted` / `T3WatchdogExhausted`; runbook `../runbooks/t3-watchdog.md`.

**Each user's T3 host (2026-11-01):** every lobby user's T3 Code is their own `t3 serve` (`t3code.service` in the user's systemd, `docs/architecture/t3-user-service.md`) behind a host of their own: `t3.viktorbarzin.me` for wizard (`:3773`) and `t3-<user>.viktorbarzin.me` for everyone else (`t3-emo.viktorbarzin.me`, `:3774`). The port and host come from `roster.yaml` (`t3_port`, `t3_host`); `stacks/t3code` builds a host for every row that has both, and `roster_engine.py` pins the port and writes the host into `/etc/t3-serve/dispatch.json`. A host serves its owner only, plus any rows named in that row's `t3_guests` (wizard on `t3-ivanpetrov`, since 2026-12-16, and on `t3-emo`, since 2026-12-21, for the lobby's act-as), who must also be in the host's Authentik users list. A row whose T3 server does not run (`t3_serve: false` or `parked: true`) is left out of `dispatch.json`: the lobby's tmux-api and agent-api take the list of users with a T3 server from that file, and a stopped server listed there fails every poll and fires `T3LobbyCallsFailing`. Its host then answers 403 (no t3 instance on this host), and so do its Authentik-less native routes, which `stacks/t3code` points at t3-dispatch instead of the stopped server (a 502 there fired `IngressUpstreamDown` from the walloff probes). Design: terminal-lobby `docs/plans/2026-10-31-t3-hosts-claude-design.md`.

```mermaid
flowchart LR
  B[Browser] -->|Authentik: host owner only| W[Ingress, tl-proxy-secret]
  W --> D[t3-dispatch :3780]
  D -->|owner of the host only| S[t3code.service of the user :3773-3779]
  A[T3 desktop / phone app] -->|bearer, descriptor, wsTicket, OPTIONS, assets| N[IngressRoute host-native]
  N --> S
  G[Guest share link] -->|/guest, /api/guest/, /assets/| GR[IngressRoute host-guest]
  GR --> S
```

Browsers take the `module.ingress` route: Authentik forward-auth, then `tl-proxy-secret`, then `t3-dispatch` (`10.0.10.10:3780`). The host's Authentik application admits only its owner: it is a users-only entry in `stacks/authentik/forward-auth-apps.json`, with no Home Server Admins binding, because every devvm user is in that group. `t3-dispatch` checks again: it picks the user from the request's host, answers 403 unless `X-authentik-username` is that host's owner, refuses any request without the lobby proxy secret (from `/etc/t3-dispatch.env`, written by the devvm playbook), and strips the secret before proxying. On a user's first visit it mints a pairing code through `t3-mint`, sets the session cookie, and redirects back to the URI the browser asked for (a GET or HEAD; anything else goes to `/`), so an Authentik login lands in their workspace and a lobby deep link `/<environmentId>/<threadId>` lands on its thread. It also re-pairs a lapsed T3 session on a document navigation, which includes the lobby's iframe (`Sec-Fetch-Dest: iframe`).

T3 keeps its sidebar layout, chat width and folder order in each browser's localStorage, with no server copy and no import, so a new browser opens with T3's defaults. Since 2026-12-22 `t3-dispatch` can seed them: `scripts/t3-dispatch/browser-defaults/<os user>.json` names, for each localStorage key, the fields to set (`t3code:client-settings:v1` and `t3code:ui-state:v1` in v0.1.17-nightly.20261218). On that user's host, every HTML page gets an inline script before `</head>`, ahead of T3's own scripts, that merges those fields into the stored values once per browser and records the file's version under `t3-dispatch:browser-defaults`. Fields not in the file are kept, and a later change made in T3 stays; editing the file changes the version, so each browser takes the new values once on its next load. A guest on the host gets the owner's file. The files are built into the binary, so a change reaches browsers at the next playbook apply. emo's file turns on the boring sidebar (folders per T3 project), sets the full chat width and puts his folders in his lobby order. The T3 phone and desktop apps load their own bundled UI through the native route and get none of this.

The lobby's T3 mode (terminal-lobby spec `002-t3-mode`) shows a user's T3 inside the lobby pane, in an iframe. `t3 serve` sends `Content-Security-Policy: frame-ancestors 'none'` and `X-Frame-Options: DENY` on every HTML path. On the browser route, the `t3-frame-headers` middleware replaces that CSP with `frame-ancestors https://terminal.viktorbarzin.me`, so only the lobby can frame the host, and removes `X-Frame-Options`. The ingress sets `skip_default_csp`, so the factory adds no CSP of its own. `t3-probe` reports `t3probe_framing_contract_ok` (T3's own CSP is still exactly `frame-ancestors 'none'`, so the replacement drops nothing) and `t3probe_deep_link_route_ok` (T3's client still has the `/$environmentId/$threadId` route), and `T3PaneContractChanged` fires when either stays at 0 for 15 minutes. When the pane fails to open, the lobby counts it as `tl_t3_open_failures_total{user,cause}`, and `T3PaneOpensFailing` fires at 3 failures for one user and cause in 30 minutes.

T3's desktop and phone apps cannot complete Authentik's SSO redirect, so an Authentik-less IngressRoute on each host (`<host>-native`, priority 1000) sends the requests only a native client makes straight to that user's `t3 serve`, which checks its own credentials: any request carrying `Authorization: Bearer`; the two pre-pairing endpoints (`/.well-known/t3/environment`, `/oauth/token`); `/ws` with a `wsTicket` query parameter (the WS ticket rides the query string, not a header); every `OPTIONS` request, because T3 desktop's renderer preflights its bearer calls and a CORS preflight never carries the `Authorization` header; and `/api/assets/` and `/api/attachments/upload/`, which carry signed tokens in the URL. The pre-pairing rule additionally requires either no `authentik_proxy_` cookie or a `T3Code/` User-Agent, which keeps browsers on the Authentik path; cookie absence alone is not enough, because Authentik's 302 sets that cookie and the phone app's CFNetwork jar keeps it (observed 2026-08-13). The User-Agent match is positive on the app rather than negative on browser-only headers such as `Sec-Fetch-*`, which emo's iPadOS 15.8 Safari does not send. The `/ws` rule keys on the ticket alone: the app's WS upgrade sends no User-Agent while still carrying the Authentik cookie. The `/ws` rule is its own IngressRoute, `<host>-native-ws`, so its Traefik service has a stable name (`t3code-<host>-native-ws-<hash>`) that `IngressUpstreamDown` can exclude as a stream: a working WebSocket is counted as code 0, never 2xx, so a few 499s from dropped upgrades would otherwise fire it. That route also carries the `t3-ws-https` middleware, which sets `X-Forwarded-Proto: https`. The ticket is DPoP-bound, and `t3 serve` reads the proof's URL as https only when that header is exactly `https`. Traefik sets `wss` on a WebSocket it terminates itself, so before 2026-12-10 the app failed with 401 on the home LAN and worked through Cloudflare, which sends `https`. The native rules do not carry `tl-proxy-secret`, which must never reach a user's own process. The default rate-limit middleware stays on the credential rules to slow guessing; the two signed-URL rules skip it. A native app pairs with the user's own server: in the T3 app, add the user's host and a pairing code from `t3 auth pairing create` (or the lobby, once it offers one). A second Authentik-less IngressRoute, `<host>-guest`, serves T3's read-only guest share links (`/guest?share=<id>`) to people with no Authentik account: `Path(/guest)`, `PathPrefix(/api/guest/)` and `PathPrefix(/assets/)` go straight to the owner's `t3 serve` (or to `t3-dispatch` and its 403 when that server is off). T3 checks the share id, its expiry and the guest name on every `/api/guest/*` call; `/guest` and `/assets/*` are T3's public client build. A signed-out browser on T3 v0.1.17 called nothing else: no `/ws`, and an EventSource on `/api/guest/stream`. The page's `/favicon.ico`, `/apple-touch-icon.png` and `/manifest.webmanifest` stay behind Authentik, so a guest sees no icon. `/guest` and `/api/guest/` keep the rate limit against share-id guessing; `/guest` also carries `t3-frame-headers`, so the owner can open a guest link inside the pane. `/api/guest/media` and `/api/guest/attachment` (priority 1001) skip the rate limit, as `/api/assets/` does on the native route: the page fetches one per image or file, and T3 still checks the share on each. `/assets/` skips the rate limit, because a cold load fetches 286 files. That rule now carries the owner's asset requests too, past `t3-dispatch` and its `cache.go`, so its hashed-chunk rule (`/assets/<name>-<8-char hash>.<ext>`, priority 1001) adds the `t3-immutable-assets` middleware, which sets the same `public, max-age=31536000, immutable`. The descriptor and the preflight on each host are guarded against re-walling by the `t3-native-descriptor`, `t3-native-preflight` and `t3-emo-native-*` targets in `stacks/monitoring` (`authentik_walloff_probe.tf`). `/probe` on `t3.viktorbarzin.me` keeps its own Service to `t3-dispatch`, whose echo the `t3-probe` legs and `EgressOnlyDivergence` use; `t3-dispatch` answers `/probe` without the secret and without checking the host.

On the devvm, nftables (`playbooks/devvm.yml`, table `devvm_lobby`) admits 3773-3780 from the Traefik nodes and loopback only, and the `devvm-lobby-ports` ClusterNetworkPolicies (`stacks/terminal/devvm_lobby_anp.tf`) keep every namespace except `traefik` off those ports, and `t3code` (for `t3-probe`'s leg on 3773) off all but 3773. Until 2026-11-01 these ports were open to the LAN and the tunnels, and `t3-dispatch` trusted `X-authentik-username` from any caller. From October 2026 until the same date, `t3.viktorbarzin.me` was served by the lobby sidecar `tl-t3-view` (`10.0.10.10:7690`) as one environment for every user (terminal-lobby ADR-0045). The sidecar and its `t3view.viktorbarzin.me` host are retired: the lobby lists each user's T3 threads over that user's T3 MCP endpoint, and Muse and the WhatsApp bot reach T3 through agent-api's `/mcp` pass-through on `terminal-api.viktorbarzin.me` (terminal-lobby ADR-0046). Prometheus job `agent-api` scrapes agent-api's call counts, and `T3LobbyCallsFailing` fires when a service's calls to one user's T3 all fail for 15 minutes.

**Status (2026-06-20):** built + verified on the live host — capacity (8 GiB swap), config inheritance, roster-driven provisioner, per-user locked clone, per-user OIDC kubeconfig + the `oidc-power-user-readonly` ClusterRole + emo's `k8s_users` entry (applied + impersonation-verified), the Authentik `T3 Users` edge gate, **the emo Phase-5 cutover (own clone + launcher repoint + `code-shared` removal, completed 2026-06-10) and emo's contribute access (`ebarzin` write collaborator + PAT + protected `master`)**, **per-user `code_layout` with the ancamilea workspace cutover**, per-user playwright browser MCP, and per-user Claude OAuth renewal/Vault recovery. The `/etc/skel` symlinks into the admin's `~/.claude/{rules,skills}` were removed on 2026-09-22, when every user got an instruction file of their own (see config inheritance above). **Remaining (held / future):** the offboarding apply-side (Phase 7), per-user beads credential injection, and roster-reconciled `T3 Users` membership. See `../runbooks/offboard-user.md` for deprovisioning.

## Related

- [CI/CD Pipeline](./ci-cd.md) — Per-user Woodpecker pipelines
- [Databases](./databases.md) — Vault DB engine for per-user databases
- Runbook: `../runbooks/onboard-user.md` — Step-by-step onboarding guide
- Runbook: `../runbooks/offboard-user.md` — Remove user and resources
- k8s-portal documentation: Self-service UI
- Vault documentation: Identity secrets engine
