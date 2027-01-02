# Cloud

Cloud is the homelab's self-hosted cloud for invited Users: they connect App
and Postgres Services in Projects, and agents do the same through an API. The
code is Forgejo `viktor/cloud` (plan `docs/plans/2026-11-12-cloud-v1-and-operator.md`,
vocabulary `GLOSSARY.md` there). This page covers what this repo runs for it.
Operations are in [docs/runbooks/cloud.md](../runbooks/cloud.md).

Scope: Project namespaces (`p-*`), Project Postgres roles and databases, and
`secret/cloud/<namespace>/*` belong to Cloud's database, not this repo
(AGENTS.md, "Cloud-owned objects"; [docs/agents/terraform.md](../agents/terraform.md)).

## What runs where

```mermaid
flowchart LR
  U["Users, Operators, agents"] -->|https| T[Traefik]
  T --> C["Deployment cloud<br/>console + API<br/>ns cloud"]
  C -->|Projects, jobs| DB[("Postgres db cloud<br/>role cloud")]
  C -->|list Ingresses,<br/>IngressRoutes, namespaces| K[Kubernetes API]
  R["Deployment cloud-reconciler<br/>ns cloud"] -->|claim jobs| DB
  R -->|OpenTofu state| ST[("db cloud_state<br/>role cloud_state")]
  R -->|roles, databases| PG[("pg-cluster-v18<br/>role cloud_provisioner")]
  R -->|login cloud-reconciler,<br/>write secret/cloud/p-*| V[Vault]
  R -->|apply| P["p-* namespaces<br/>(Cloud-owned)"]
  R -->|M5: dispatch builds,<br/>read repos| GH["api.github.com,<br/>ghcr.io, Forgejo"]
  R -->|B04: email, 587 STARTTLS| MS["mail.viktorbarzin.me<br/>(pfSense HAProxy, mailserver)"]
  R -->|B04: signed webhooks, 443;<br/>DNS over HTTPS at 1.1.1.1| WH["Users' webhook URLs"]
  C -->|M5: Metrics, logs| M["Prometheus, Loki<br/>ns monitoring"]
  A[Authentik] -. sign-in .- C
  P -. oauth2-proxy .- A
```

| Piece | Where | Defined in |
|---|---|---|
| Console and API | Deployment `cloud` (2 replicas preferring different nodes, RollingUpdate maxSurge 1 maxUnavailable 0, 10 s preStop sleep, init container `migrate`), PodDisruptionBudget `cloud` (minAvailable 1), Kubernetes Service `cloud`, ingress `cloud.viktorbarzin.me` (`auth = "app"`), namespace `cloud` | `stacks/cloud/console.tf`, one `modules/kubernetes/tanstack_app` call |
| Reconciler | Deployment `cloud-reconciler` (1 replica, Recreate, `RECONCILER_WORKERS` workers inside, each on another Project: 1 until B15's `cloud_provisioner` limit of 10 is applied, then 2), Kubernetes Service `cloud-reconciler` (metrics only) | `stacks/cloud/reconciler.tf` |
| Env and credential files of both | locals | `stacks/cloud/deploy_rules.tf` |
| Reconciler identity and limits | service account `cloud-reconciler`, ClusterRoles, admission policies, Calico tier `cloud` | `stacks/cloud/main.tf`, `access_rules.tf` (M2) |
| Console identity | service account `cloud-console` with a token, ClusterRole `cloud-console` (get, list on namespaces, Ingresses, IngressRoutes) | `stacks/cloud/console.tf`, `deploy_rules.tf` |
| Sign-in | Authentik application `cloud` (console, confidential, authorization code and device code), `cloud-cli` (public, device code and refresh token, flow `cloud-cli-authorization` with an always-asked consent stage), groups `Cloud Users` and `Cloud Operators`; both providers send scope mapping `cloud: email (verified when vouched for)` instead of the managed `scope-email` | the module's `authentik.tf`, `stacks/cloud/cli_sign_in.tf`, `stacks/cloud/email_claim.tf` |
| Apps' sign-in | Each App's own Authentik application, public OAuth2 client `cloud-app-<app>-<6 hex>` and groups, made by the reconciler as service account `cloud-reconciler` (cloud spec 002-app-sign-in, D33); the shared `cloud-apps` client (app-kit K1) stays until no App runs on it. See "Apps' own sign-in" below | `stacks/authentik/cloud-reconciler.tf`, `app-signup.tf`, `cloud-apps.tf`, `modules/authentik/sign-in-address.tf`; `stacks/cloud/access_rules.tf`, `deploy_rules.tf` |
| Guest invites and onboarding | Authentik service account `cloud-inviter` (role: `add_invitation`; for `cloud users add`, global `view_user` and `add_user_to_group` plus `view_group` on `Cloud Users` and `Cloud Email Vouched` only), group `Cloud App Guests`, group `Cloud Email Vouched` (an Operator's email vouch, in `stacks/authentik/cloud-apps.tf`), the guard in `validate-invite-code` and a deny stage on `invitation-enrollment`; token in `secret/cloud/inviter`, read by the console as `CLOUD_INVITER_TOKEN` through ExternalSecret `cloud-console-inviter` (app-kit K5) | `stacks/authentik/cloud-inviter.tf`, `invite-flow.tf`, `stacks/cloud/console.tf` |
| The `cloud` CLI on the devvm | `@viktorbarzin/cloud` for every user, pinned (app-kit K4) | `playbooks/devvm.yml`, tag `cloud-cli` |
| Postgres roles | `cloud` (console), `cloud_state`, `cloud_provisioner`, `cloud_projects`. A Project's `p_*` role owns its database and may create only trusted extensions: `vector`, `pg_trgm` and the trusted contrib modules, not PostGIS (`var.pg_cluster_v18_image`; `tests/cloud-postgres.test.sh`) | `stacks/dbaas` |
| Vault | static roles `pg-cloud`, `pg-cloud-state`, `pg-cloud-provisioner`; Kubernetes auth roles `cloud-reconciler`, `cloud-project` | `stacks/vault` |
| Images | `ghcr.io/viktorbarzin/cloud` and `ghcr.io/viktorbarzin/cloud-reconciler`, private; Kyverno copies `ghcr-credentials` into `cloud` | `stacks/kyverno` `ghcr-credentials.tf` |
| Notifications (cloud B04) | The reconciler emails as `cloud@viktorbarzin.me` (an account in Vault `secret/platform` `mailserver_accounts`; password also in `secret/cloud/system` `smtp_password`, carried by `stacks/authentik`, reaching the reconciler as `SMTP_PASSWORD_FILE`) through `mail.viktorbarzin.me:587`, and POSTs signed webhooks on 443. Webhook hosts are resolved through DNS over HTTPS at 1.1.1.1, since the cluster's DNS answers internal addresses for `*.viktorbarzin.me`, and private answers are refused. The `cloud` namespace has no egress policy, so no Calico rule is needed; the paths a future lockdown must keep are in cloud `docs/build/b04-infra.md` | `stacks/cloud/deploy_rules.tf`, `stacks/authentik/cloud-apps.tf` |
| Postgres tasks (cloud B28b, B28c) | Jobs `pg-<kind>-<9 hex>` the reconciler runs in namespace `cloud` for `cloud pg backups`, `backup`, `export` and `restore`, each from the pinned `postgres:18.7-trixie` image as uid 999 (renovate.json5 holds its major at the shared server's, 18), with a credentials Secret `pg-task-<9 hex>` the Job owns. PersistentVolumes and claims `cloud-pg-backups-nightly` (`/srv/nfs/postgresql-backup/cloud-per-db`, `ReadOnlyMany` and `ro`) and `cloud-pg-backups-manual` (`/srv/nfs/postgresql-backup/cloud-manual`, writable only by a backup Job). Role `cloud-reconciler-tasks` (Jobs, pods, logs, Secret create); admission policies `cloud-pg-task` and `cloud-pg-task-secret` pin the shapes and `cloud-reconciler-scope` admits nothing else of the reconciler in `cloud`; NetworkPolicy `cloud-pg-tasks` lets only the console's pods reach a task pod, on 8080, where an export serves its dump once, and lets task pods reach only DNS and the dbaas Postgres pods on 5432. `postgresql-backup` in `stacks/dbaas` writes the `p_*` nightly dumps there and deletes both directories' dumps after 14 days | `stacks/cloud/pg_backups.tf`, `access_rules.tf`; `stacks/dbaas` |
| Bucket store (cloud B25) | Garage in namespace `garage`, cluster-only: S3 `http://garage.garage.svc.cluster.local:3900` (region `garage`), admin API `:3903`. The admin token for the reconciler is in Vault `secret/cloud/garage` (`admin_token`, `admin_url`, `s3_url`), written by `stacks/garage`. Nightly backup of every bucket to `/srv/nfs/cloud-buckets` (`current/` plus 7 dated directories) for `cloud bucket restore`. See `docs/architecture/garage.md` | `stacks/garage` |
| Buckets (cloud B26) | Garage in namespace `garage` (`stacks/garage`, B25) holds one bucket per Bucket Service, alias `p-<project>-<service>-<10 hex>`, with its own key `cloud:<project>/<service>` and a `maxSize` quota from the Size. The reconciler makes them through Garage's admin API (`GARAGE_ADMIN_URL`, port 3903) with the admin token, and writes the key to `secret/cloud/<namespace>/_cloud/bucket-<service>`; Apps get it as `S3_*` env from Secret `s3-<service>`. The console runs `cloud bucket ls`, `cp` and `rm` with that key, read from Vault as role `cloud-console-buckets`. Restores: Jobs `bucket-restore-<9 hex>` in `cloud`, PersistentVolume and claim `cloud-bucket-backups` (`/srv/nfs/cloud-buckets`, read-only), policies `cloud-bucket-task`, `cloud-bucket-task-secret` and `cloud-bucket-backups-mount`, NetworkPolicy `cloud-bucket-tasks`. See "Buckets" below | `stacks/cloud/buckets.tf`, `access_rules.tf`, `deploy_rules.tf`, `reconciler.tf`; `stacks/vault/cloud.tf`; `stacks/garage` |
| Error reports (plan `2026-12-05-zero-setup-error-reports`) | GlitchTip's organization `cloud`, team `apps` and user `cloud-reconciler` (a member of that organization only), and the ingest proxy `glitchtip-ingest` in namespace `glitchtip`. The reconciler makes a `server` and a `browser` project for every App and gives the App `SENTRY_DSN` and `SENTRY_BROWSER_DSN`. See "Error reports" below | `stacks/glitchtip` `cloud_org.tf`, `ingest.tf`; `stacks/cloud/access_rules.tf`, `deploy_rules.tf`; the cloud repo |
| Alerts | group `Cloud` | `stacks/monitoring/modules/monitoring/alert_rules/cloud.yaml` |
| App hosts in internal DNS | No per-App record. Publicly the hosts ride the Cloudflare wildcard, and the internal `viktorbarzin.me` zone carries the same wildcard to Traefik, so a new App resolves on the LAN at once (ADR-0047). See `docs/architecture/dns.md` | `stacks/technitium` `internal_view.tf` |

The console has no Uptime Kuma monitor: the cluster-wide alerts (pod
readiness, the 5xx ratio through Traefik) report its health.

## Credentials

| Credential | Source | Reaches | How |
|---|---|---|---|
| `BETTER_AUTH_SECRET`, `OIDC_CLIENT_ID`, `OIDC_CLIENT_SECRET` | Vault KV `secret/cloud-console`, seeded by hand | console | ExternalSecret `cloud-auth` (env) |
| Console database password (role `cloud`) | Vault static role `pg-cloud` | console, migrate, reconciler | ExternalSecret `cloud-db-creds`, file `/secrets/db/password` |
| Authentik reader and approver tokens | Terraform (`modules/authentik/api_token`) writes each key to Vault `secret/generated/authentik/tokens/svc-cloud-{reader,approver}` | console | ExternalSecrets `cloud-authentik-reader`, `cloud-authentik-approver` (env) |
| Kubernetes API token | service account `cloud-console` | console | projected token |
| `CLOUD_STATE_URL` (role `cloud_state`) | Vault static role `pg-cloud-state` | reconciler | ExternalSecret `cloud-reconciler-postgres`, file `/secrets/postgres/state-url` |
| `POSTGRES_PROVISIONER_PASSWORD` | Vault static role `pg-cloud-provisioner` | reconciler | same ExternalSecret, file `/secrets/postgres/provisioner-password` |
| `REGISTRY_TOKEN` (the ghcr pull token; since 2026-11-17 the narrow `read:packages` token from `secret/cloud/github-narrow`, see the runbook's "Turning builds on") | Vault KV `secret/cloud/system` `ghcr_pull_token` | reconciler, copied into each Project | ExternalSecret `cloud-reconciler-registry`, file `/secrets/registry/token` |
| The same pull token, for the LAN cache (cloud B36) | Vault KV `secret/cloud/github-narrow` `ghcr_pull` | `registry-ghcr-cloud` on the registry VM 10.0.20.10, which serves Cloud App image manifests and blobs, by digest only, to the six k8s nodes only | `playbooks/registry-cache.yml` renders `/opt/registry/config-ghcr-cloud.yml` (0600) at apply time |
| Vault token | Kubernetes auth login, role `cloud-reconciler`, 1 h TTL | reconciler | logs in with its service account token before each job |
| B09: the OpenTofu state encryption passphrase | Vault KV `secret/cloud/state-key` `passphrase`, written once by hand (runbook, "State encryption key"); backed up by `vault-raft-backup`; the broad `secret/data/*` policies deny it (`tests/cloud-state-key.test.sh`) | reconciler only, as `TF_ENCRYPTION` for OpenTofu | the reconciler reads it with its Vault token on every job (policy `cloud-reconciler`); no ExternalSecret, no file |
| Kubernetes API token | service account `cloud-reconciler` | reconciler, OpenTofu | projected token |
| `cloud_apps_client_id`, `cloud_apps_client_secret` | Vault KV `secret/cloud/system` | read by the reconciler's OpenTofu through Vault | Vault policy `cloud-reconciler` |
| M5: `GITHUB_DISPATCH_TOKEN`, `GITHUB_OWNER_READ_TOKEN`, `FORGEJO_READ_TOKEN`, `FORGEJO_ADMIN_TOKEN`, `SECRETS_PRIVATE_KEY` | Vault KV `secret/cloud/system` keys `github_dispatch_token`, `github_owner_read_token`, `forgejo_read_token`, `forgejo_admin_token`, `secrets_private_key`, written by hand | reconciler | ExternalSecret `cloud-reconciler-system`, files `/secrets/system/<key with dashes>`; the reconciler also reads the same keys from Vault itself |
| B05: `BUILD_LOG_KEY` (Cloud's age identity; opens the build logs the public builder seals) | Vault KV `secret/cloud/system` key `build_log_key`, written by hand (runbook, "Builder v2 keys") | reconciler only | ExternalSecret `cloud-reconciler-system`, file `/secrets/system/build-log-key`; carried by `stacks/authentik` (`cloud_system_carried_keys`) |
| B05: the builder's job key | GitHub secret `CLOUD_JOB_KEY` of `ViktorBarzin/cloud-builder`, with a copy in Vault KV `secret/cloud/builder` `job_key` that no workload reads; its public recipient is `var.builder_job_recipient` in `stacks/cloud`, env `BUILD_JOB_RECIPIENT` | the builder workflow only | `scripts/publish-builder.sh --job-key` in the cloud repo |
| M5: `SECRETS_PUBLIC_KEY`, `GITHUB_API_TOKEN` (optional) | Vault KV `secret/cloud/system` keys `secrets_public_key`, `github_api_token`, written by hand | console | ExternalSecret `cloud-console-system` (env, optional) |
| B26: Garage's admin token (buckets, keys, quotas, usage) | Vault KV `secret/cloud/garage` `admin_token`, written by `stacks/garage`; never `secret/cloud/system` | reconciler only | ExternalSecret `cloud-reconciler-garage`, file `/secrets/garage/admin-token` (`GARAGE_ADMIN_TOKEN_FILE`), optional: before the path exists the pod starts without it |
| B26: a Bucket's own key | the reconciler's OpenTofu writes `secret/cloud/<namespace>/_cloud/bucket-<service>` (`endpoint`, `region`, `bucket`, `access_key_id`, `secret_access_key`) | the Project's processes; the console for `cloud bucket ls`, `cp`, `rm`; a restore Job | ExternalSecret `s3-<service>` in the Project; console: Kubernetes auth role `cloud-console-buckets` (policy: read on `secret/data/cloud/+/_cloud/bucket-*` only, 1 h tokens); restore: Secret `bucket-restore-<9 hex>` owned by its Job |
| Error reports: `GLITCHTIP_TOKEN` (GlitchTip user `cloud-reconciler`; reaches organization `cloud` only) | Vault KV `secret/cloud/system` `glitchtip_token`, written by `stacks/glitchtip` `cloud_org.tf` | reconciler only | ExternalSecret `cloud-reconciler-system`, file `/secrets/system/glitchtip-token` (`GLITCHTIP_TOKEN_FILE`); optional, and a file for the reason `cloud_reconciler_system_keys` gives: with every other key a file, the reconciler never asks Vault |
| Grants (cloud spec 001-grants): `HEADSCALE_API_KEY` (mints and deletes one pre-authorized node key per tailnet Grant) | Vault KV `secret/cloud/system` `headscale_api_key`, written by hand by an Operator (runbook, "The Headscale API key") | reconciler only | ExternalSecret `cloud-reconciler-system`, file `/secrets/system/headscale-api-key` (`HEADSCALE_API_KEY_FILE`); optional, and a file for the reason `cloud_reconciler_system_keys` gives; carried by `stacks/authentik` (`cloud_system_carried_keys`) |
| App sign-in (cloud spec 002-app-sign-in, D33): `AUTHENTIK_TOKEN` (the key of Authentik service account `cloud-reconciler`; makes and deletes each App's sign-in objects) | Vault KV `secret/cloud/reconciler-authentik` `token`, written by `stacks/authentik` (`module.cloud_reconciler_token`); never `secret/cloud/system`, which the reconciler image before spec 002 reads into every Project's state | reconciler only | ExternalSecret `cloud-reconciler-authentik`, file `/secrets/authentik/token` (`AUTHENTIK_TOKEN_FILE`), optional: before the path exists the pod starts without it |
| Grants (cloud spec 001-grants, I12): `CLOUDFLARE_DNS_TOKEN` (edits DNS records in the custom zones of `cloud_zones` only, never the base domain zone) | Vault KV `secret/cloud/cloudflare-dns` `token`, written by `stacks/cloudflared`; never `secret/cloud/system` | reconciler only | ExternalSecret `cloud-reconciler-cloudflare-dns`, file `/secrets/cloudflare-dns/token` (`CLOUDFLARE_DNS_TOKEN_FILE`), optional: before the path exists the pod starts without it |
| `TELEMETRY_WRITE_KEY` | Vault KV `secret/rybbit` `write_keys` (key `cloud`) | console | Secret `cloud-telemetry` written by Terraform (`telemetry.tf`, env); product events, cloud ADR-0007 |
| `SENTRY_DSN`, `SENTRY_BROWSER_DSN` | Vault KV `secret/glitchtip` `dsn_cloud_server` and `dsn_cloud` | console | ExternalSecret `cloud-errors` from the tanstack_app module (`error_reports`, env); errors, cloud ADR-0007 |

The two M5 ExternalSecrets read all of `secret/cloud/system` (`dataFrom`
`extract`) and write only their own keys, through a template that uses
`{{ index . "key" }}`. ESO renders templates with `missingkey=error`, so
`{{ .key }}` or a `data` entry would fail the whole sync while one token is
not in Vault yet. A missing key becomes an empty file or an empty variable,
which the cloud code treats as unset; the reconciler then falls back to
reading Vault itself. The console holds no Vault token and gets only the
public key and the GitHub API token, never `secrets_private_key`; since B26
it also logs in to Vault as `cloud-console-buckets`, which reads Bucket keys
and nothing else. The
reconciler's Vault policy has `patch` on `secret/data/cloud/p-*`, because
App secrets are written as KV v2 merge patches; `secret/cloud/system` stays
read-only for it. For a generated secret (`{generate: true}` in a Project
File) it first reads the App's entry with the `read` it already has, and
patches with check-and-set, so it writes a random value only for a key the
entry lacks.

`secret/cloud/system` is written by stacks/authentik (`cloud-apps.tf`), and a
write replaces the whole secret. That stack reads the hand-written M5 keys
back and writes them again (`local.cloud_system_carried_keys`), so changing
`ghcr_pull_token` or rotating the client secret keeps them. A new
hand-written key must be added to that list.

The reconciler holds one Authentik credential: the key of the service
account `cloud-reconciler` (`stacks/authentik/cloud-reconciler.tf`, global
rights per the cloud repo's decision D33), alone at Vault
`secret/cloud/reconciler-authentik` field `token`, never in
`secret/cloud/system`. `module.cloud_reconciler_token` writes it, and only
the reconciler's own ExternalSecret `cloud-reconciler-authentik` reads it,
into `AUTHENTIK_TOKEN_FILE`. To rotate it, first delete the
`cloud-reconciler` token in Authentik
(`DELETE /api/v3/core/tokens/cloud-reconciler/`), then taint
`module.cloud_reconciler_token.terraform_data.token` and apply, with no
`data_json_wo_version` bump. A taint alone keeps the old key:
`modules/authentik/api_token` PATCHes a token that exists (runbook, "The
reconciler's Authentik key"). It makes each App's
sign-in objects with it ("Apps' own sign-in" below). Those objects are
Cloud's: no stack imports or manages them (AGENTS.md, "Cloud-owned
objects"). The console holds the `cloud-inviter` token, from its own path
`secret/cloud/inviter`, so no Project's OpenTofu state and no reconciler
token can read it (`docs/runbooks/cloud.md`, "Guest invites"). The three Postgres passwords
rotate on Tuesdays (10:17 for `pg-cloud`, `pg-cloud-state` and
`pg-cloud-provisioner`). The reconciler reads its files again on every job, and
Reloader restarts it when `cloud-reconciler-postgres`,
`cloud-reconciler-registry` or `cloud-reconciler-system` changes. The M5
files are read once at start, so that restart is what brings in a rotated
token. On such a restart, a pod delete or a CI
rollout the pod finishes its running job first (grace period 3780 s, the
longest a job can run). A node drain or eviction with a shorter grace period
cuts the job (the automated node upgrade drains with `--grace-period=300`);
the job stays `running` until `RECONCILE_STALE_SECONDS` pass, is requeued and
resumes from the OpenTofu state. `cloud-db-creds` restarts
nothing: both processes read the password file on each new connection.

## Data flow of a change

1. A User or an agent saves a Project change in the console or through
   `/api/v1`. The console checks it (Plan): names, Budget, the 80-connection
   Postgres ceiling, each Postgres's Size against the processes that connect
   to it, and taken hosts, which it reads from the cluster with its
   ClusterRole. It writes a new desired version and queues a reconcile job in
   the `cloud` database.
2. The reconciler claims the job (`FOR UPDATE SKIP LOCKED`), reads the
   cluster's taken hosts again, renders the Project as OpenTofu JSON into
   `/tmp`, logs in to Vault, and runs `init`, `plan` and `apply` with state in
   `cloud_state`, schema `p_<project>`. State and saved plans are encrypted
   with the passphrase in `secret/cloud/state-key` (B09).
3. OpenTofu writes the `p-<project>` namespace and its objects through the
   reconciler's RBAC and the admission policies, the Project's Postgres role
   and database as `cloud_provisioner`, and the Project's Vault entries under
   `secret/cloud/p-<project>/`.
4. The reconciler waits for the Project's pods (180 s), records the result,
   duration and a redacted log excerpt on the job, and sets the Project's
   applied version. A failed job is retried up to 3 times with backoff.
5. After that, the reconciler's health watch reads every live App's pods
   every 30 s (every 10 s for an App that is not healthy), with the same
   get and list on pods and events in `p-*` namespaces, and records an
   Event in the `cloud` database (`service_events`, kept 30 days) when an
   App starts crashing, turns unhealthy or recovers. It skips a Project
   with a reconcile job in flight and judges only pods of the App's live
   Deploy. It needs no RBAC beyond the project role. An App with
   `healthCheckPath` in its Project File has `httpGet` readiness, liveness
   and startup probes on that path with no host, which
   `cloud-managed-pod` admits (probes may not name a host).
6. A delete is soft (the cloud repo's B28d). The first apply after it
   stops the Project: every App suspended, no edge, oauth2-proxy or
   Ingress, and its running one-off and cron Jobs deleted, while its
   Postgres, Vault entries and state stay. Its owner can restore it for 7
   days; then the reconciler queues the destroy (the purge). A delete
   with `--purge`, and one of a Project with no Services, destroys at
   once. The runbook, "Deleted Projects: restore and early purge", has
   the Operator steps.
7. A Project can sync its Project File from a file in a Forgejo repo (the
   cloud repo's B33). A reconciler loop of its own (`repo_sync`, beside
   the build loop) reads each synced repo every 60 s, or at once after a
   push webhook an App of the Project signed, with Cloud's Forgejo read token after the owner's read check,
   and plans and applies a changed file itself, writing the `cloud`
   database as step 1 does. A Service the file lacks keeps running until
   its owner confirms the removal. It needs no new credential, RBAC or
   policy, and it is off with builds (`BUILDS_ENABLED=false`). Its pass
   time is `cloud_reconciler_loop_last_success_timestamp_seconds{loop="repo_sync"}`.

## Agent sign-in

Two Authentik clients sign agents in:

| | `cloud` | `cloud-cli` |
|---|---|---|
| Client type | confidential | public |
| Grants | authorization code, device code | device code, refresh token |
| Access token | 15 minutes | 1 hour |
| Refresh token | none (no `offline_access`) | 30 days |
| Issuer | `https://authentik.viktorbarzin.me/application/o/cloud/` | `https://authentik.viktorbarzin.me/application/o/cloud-cli/` |
| Who may sign in | Cloud Users, Cloud Operators, Home Server Admins | the same |

Authentik 2026.8 requires the client secret at the token endpoint for the
device code grant on a confidential client (`authentik/providers/oauth2/token/base.py`),
so only a holder of the console's secret can complete a device sign-in on
`cloud`, and it could not refresh either. A CLI cannot hold that secret, so
agents sign in on `cloud-cli`. Both
clients use `sub_mode = hashed_user_id`, so a person has the same `sub` on both
and is one User.

The console's env carries `API_TOKEN_AUDIENCES=cloud,cloud-cli`,
`AGENT_OIDC_CLIENT_ID=cloud-cli` and `AGENT_OIDC_DISCOVERY_URL` (the
`cloud-cli` discovery document). The API verifies a bearer JWT against two
providers: the console's (`OIDC_DISCOVERY_URL`, audiences from
`API_TOKEN_AUDIENCES`) and the agent's (`AGENT_OIDC_DISCOVERY_URL`, audience
`AGENT_OIDC_CLIENT_ID`). Both map to one User by `sub`. `cloud login` and the
MCP Protected Resource Metadata use the agent client; the CLI asks for
`offline_access` and renews its sign-in with the refresh token.
`tests/cloud-deploy.test.sh` fails if the stack sets an env name the cloud
code does not read.

**Email claim.** Authentik's managed `scope-email` mapping sends
`email_verified: false` for every account. Cloud's owner check (M5) finds a
Project owner's Forgejo account by an email both sides verified, so the
console's provider (module input `email_scope_mapping_id`) and `cloud-cli`
send `cloud: email (verified when vouched for)` instead
(`stacks/cloud/email_claim.tf`). It sends `email_verified: true` only for an
account the `cloud-apps-active-users` policy in `stacks/authentik/cloud-apps.tf`
admits: active, not `guest`, not a service account, not proxy-only, and
enrolled by a social source, on path `users/email-verified`, a direct
member of `Cloud Email Vouched` (an Operator's vouch through `cloud users
add`), or carrying `attributes.cloud_apps_email_vouched: true`. The two expressions are copies;
`tests/cloud-deploy.test.sh` runs both on the same accounts and fails when
they disagree.

**Follow-up: private App sign-in.** `cloud-apps` still uses the managed
`scope-email`, so every App's oauth2-proxy, public or private, runs with
`--insecure-oidc-allow-unverified-email=true` (`stacks/cloud/access_rules.tf`
and the cloud repo's `modules/app/auth.tf`). The gate holds because
`cloud-apps-active-users` admits only vouched-for accounts and users cannot
change their email. The deferred change, in order: give `cloud_apps` the
vouching `email` mapping (a third copy, covered by the same test), check that
a vouched-for account's ID token carries `email_verified: true`, then drop
the flag from both files in one change window. Dropping the flag first locks
every App's sign-in. Steps: the cloud repo's `docs/build/m7-infra.md`,
"Private App sign-in".

**Device-code phishing.** Anyone can start a device authorization on the
public `cloud-cli` client, and Authentik returns a link
(`/device?code=XXXX`) that grants the code to the starter when a signed-in
person opens it. A hostile User could send that link to an Operator. So
`cloud-cli` uses its own authorization flow, `cloud-cli-authorization`, whose
consent stage asks every time (`always_require`) and names "Cloud CLI": the
person must confirm before any token is issued. The stock explicit-consent
flow remembers consent for weeks, so it would not stop a second link.

The consent screen in authentik 2026.8 shows "You're about to sign into Cloud
CLI." and the scopes, but not the user code or who started the sign-in. The
flow title is the heading of that screen, so it carries the warning:
"Continue only if you ran cloud login yourself in the last few minutes.
Whoever started this sign-in gets your Cloud access." The remaining risk is a
person who clicks Allow on a link they did not start: the link fills in the
code, so one click still grants that person's 30-day refresh token to the
sender. To make the code typed by hand, a Traefik middleware could strip the
`code` query parameter from authentik's `/device`; that is not in place.

## Metrics

The reconciler serves `/metrics` on 9090; Kubernetes Service `cloud-reconciler` carries
the `prometheus.io` annotations and `cloud_.+` is on the
`kubernetes-service-endpoints` keep list. The job sets `honor_labels: true`,
so the Postgres series keep their own `service` label, the Cloud Service name.

| Metric | Exported by | Read by |
|---|---|---|
| `cloud_reconcile_total{result}`, `cloud_reconcile_duration_seconds{kind}`, `cloud_reconcile_queue_depth` | reconciler | `CloudReconcileQueueStuck`, `CloudReconcileFailing`, `CloudAppsFailingAcrossProjects` (`applies_failing`: 4 failed jobs in an hour) |
| `kube_deployment_status_replicas_unavailable`, `kube_deployment_spec_replicas` in `p-*` | kube-state-metrics | `CloudAppsFailingAcrossProjects` (`apps_unavailable`: 5 or more Projects and at least half of those with an App, with an App, edge or oauth2-proxy pod unavailable for 15 minutes, then 10 more) |
| `cloud_postgres_database_bytes`, `cloud_postgres_database_limit_bytes`, `cloud_postgres_database_unmeasured` `{project,service}` | reconciler | `CloudPostgresDatabaseNearSize`, `CloudPostgresDatabaseUnmeasured` |
| `cloud_postgres_database_read_only{project,service}` | reconciler: 1 when the role is read-only because the database reached its Size's disk | `CloudPostgresReadOnly` |
| `cloud_postgres_disk_enforcement_failed{project,service}` | reconciler: 1 while the last size pass did not enforce the disk limit | `CloudPostgresDiskEnforcementFailed` |
| `cloud_project_converging_seconds{project}` | reconciler | `CloudProjectStuckConverging` |
| `cloud_build_minutes_used`, `cloud_build_minutes_allowance` | reconciler: set when a build checks the account's minutes, which it does only while the builder repo is private; with the public builder both read 0 | `CloudBuildMinutesHigh` |
| `cloud_notification_oldest_pending_seconds{kind}`, `cloud_notification_pass_last_success_timestamp_seconds`, `cloud_notification_deliveries_failed_total{kind}` | reconciler: the oldest notification delivery still waiting (email or webhook, 0 when none), when a notification pass last succeeded, deliveries that gave up after 24 h | `CloudNotificationsStuck` (email and the pass only) |
| `cloud_postgres_tasks_total{kind,result}` | reconciler: Postgres tasks (backups, backup, export, restore) by how they ended, `done` or a failure code from a fixed list; every pair starts at 0 | `CloudPostgresTasksFailing` (`job_refused`, `reconciler_error`, `task_stale` at once; `task_failed` at 3 in an hour) |
| `cloud_build_failures_total{failure}` | reconciler: failed and refused builds by failure code, each from 0 | `CloudBuildsFailingForCloud` (`dispatch_failed`, `invalid_input`, `image_missing` at once; `runner_unavailable` and `run_failed` at 2 in 2 hours) |
| `cloud_reconciler_loop_last_success_timestamp_seconds{loop}`, `cloud_postgres_size_pass_last_success_timestamp_seconds` | reconciler: when each loop's last pass succeeded (`health_watch`, `cron_watch`, `job_runs`, `toolbox`, `postgres_tasks`, `builds`, `sign_in_sweep`), or when it started; and the size pass's. `sign_in_sweep` (the `allow` drain and the purged Projects' Authentik objects) counts a pass only when it left no work | `CloudReconcilerLoopStalled{loop}` (5 min for the fast loops, 15 min for builds, 30 min for the size pass, 40 min for `sign_in_sweep`, then 5 min more) |
| `cloud_sign_in_problem{project,problem}` | reconciler: 1 while a Project's last job found a sign-in problem an Operator must fix (`authentik_refused`, `owner_not_found`), 0 once a job found it gone (cloud spec 002-app-sign-in) | `CloudSignInProblem` (1h) |
| `up{namespace="cloud",service="cloud-reconciler"}` | Prometheus | `CloudReconcilerDown` |

`cloud_project_converging_seconds` is the seconds since the oldest `queued`
or `running` `reconcile_jobs` row whose `desired_version` is above its
Project's `applied_version`. If a converging Project has no such job, the
count starts at its oldest job above the applied version, else at the
Project's creation. A Project that is not converging has no series.

`cloud_postgres_disk_enforcement_failed` is 1 when the last size pass could
not switch a role to read-only, change its CONNECT or end its sessions.
Postgres refused or timed out, often because a Project's own session holds a
lock on its role row and the 5 s `lock_timeout` expires. If the roles could
not be listed at all, it is 1 for every database over its disk or already
read-only or blocked. The pass runs every 10 minutes, so the alert's
`for: 30m` is three failed passes.

`CloudReconcileFailing` has no `for`: a failed job is not retried, so one
failure fires the warning, which stays up while the failure is inside the
15-minute window. prom-client creates the `result="failed"` series at its
first increment, which `increase()` cannot see. The rule's
`last_over_time(...[1h] offset 15m)` clause counts a series with no sample in
the hour before the window as new, so the first failure after a restart fires
too: a restarted pod has a new `instance` label. A scrape gap shorter than an
hour, such as a Prometheus restart, does not make an old failure look new; a
longer gap can fire one false warning. `CloudReconcileQueueStuck` uses the
same clause for finished jobs. Zero-initialised result labels in
`src/reconciler/metrics.ts` would let both rules drop the clause.

Only `CloudReconcilerDown` and `CloudReconcileQueueStuck` page: then no Project
change applies until an Operator acts. The other alerts are about one Project
or one database: warnings, and `CloudPostgresReadOnly` is info. `CloudProvisionerForeignRole`,
`CloudProjectRoleUnlimited` and `CloudProjectConnectionsOverCeiling` (M2, the
PostgreSQL group) cover the provisioner audit. `tests/cloud-deploy.test.sh`
runs promtool unit tests on the group.

## Builds and network (M5)

Builds and Deploys run in the reconciler; one switch turns them on:
`variable "builds_enabled"` in `stacks/cloud/deploy_rules.tf`, passed as
`BUILDS_ENABLED` to the reconciler and the console. The console answers
`GET /api/v1/builds` from it, so the Deploys tab and the Add Service wizard
say that pushes do not deploy while it is `false`. It is `false` until the GitHub tokens exist (runbook,
"Turn on builds"); `false` is also the M5 rollback. The reconciler also gets
`FORGEJO_URL=http://forgejo.forgejo.svc.cluster.local` and
`FORGEJO_AUTH_SOURCE_ID=1`. `forgejo admin auth list` shows source 1
"Authentik" as disabled (checked 2026-11-13): it makes no new accounts, and
the accounts it made still carry it, which is what the owner check matches
on. The console gets `PROMETHEUS_URL=http://prometheus-server.monitoring.svc.cluster.local`
(Metrics tab) and `LOKI_URL=http://loki.monitoring.svc.cluster.local:3100`
(logs tab). Alloy gives log lines from `p-*` namespaces an `image` label
(`stacks/monitoring/modules/monitoring/alloy.yaml`); the Logs tab uses it to
leave out the "Not deployed yet" placeholder and to tag each line with its
Deploy. It adds no streams, because each container is one stream already.

Dependency updates (cloud B13): the `renovate-cloud-apps` CronJob
(`stacks/renovate`) opens one weekly pull request on each App repo with the
Forgejo topic `cloud-app`, as its own restricted account `cloud-renovate`.
The reconciler builds each `renovate/*` commit as a check build that never
deploys and posts the commit status `cloud/build/<app>` (one per App of
the repo since Cloud spec 003-app-sources; `cloud/build` before) to
Forgejo in-cluster as `cloud-bot`, with `forgejo_status_token` from
`secret/cloud/system`; Renovate merges only when every status of the
commit is success. On a repo whose `cloud.yaml` Cloud syncs, Renovate's
custom regex manager (`CLOUD_YAML_IMAGES` in
`stacks/renovate/files/config-cloud-apps.js` and `config-apps.js`) moves
the digests of its `image:` lines, and Cloud posts `cloud/project-file`
after it checks the file at that commit; the merge reaches Cloud at the
next sync as a Deploy with trigger `file`.
The push webhook's branch filter includes `renovate/*`, so those pushes
reach Cloud at once. Runbook: `docs/runbooks/cloud.md`, "Renovate on App
repos".

Push webhooks and Deploy Hooks (cloud B07): Forgejo posts push events to
`https://cloud.viktorbarzin.me/hooks/forgejo`, and a User's Deploy Hook is a
POST to `https://cloud.viktorbarzin.me/hooks/deploy/<token>`. Both enter
through Traefik like any browser request, so the console's ingress policy
(Traefik only) needs no change. Forgejo's `ALLOWED_HOST_LIST`
(`stacks/forgejo/main.tf`) already admits `*.viktorbarzin.me`, and inside
the cluster that name resolves to the internal Traefik. The routes take no
session: an HMAC signature or the token is the credential, and every
refusal is 404. The console derives each App's webhook secret from
`WEBHOOK_KEY`, Vault `secret/cloud-console` `webhook_key` through the
`cloud-secrets` ExternalSecret (`app_secret_env` in `stacks/cloud/console.tf`),
and a per-App nonce; without the key it falls back to `BETTER_AUTH_SECRET`. The reconciler's branch poll stays the fallback. Traefik's access
log records request paths, and a Deploy Hook's path holds its token: anyone
who reads those logs can start that App's Deploy until the User regenerates
the hook.

Network: neither Deployment has an egress NetworkPolicy, and namespace
`cloud` carries `tier=4-aux`, so Calico's `wave1-egress-observe-tier34`
(order 2000, Allow) passes all its egress. Namespaces `forgejo` and
`monitoring` have no ingress policy. Checked on 2026-11-13 from the running
pods: the reconciler reached Forgejo, Prometheus, Loki, `api.github.com`,
`github.com` and `ghcr.io`; the console reached Prometheus and Loki. If
tier 4-aux egress is ever restricted, namespace `cloud` needs these allowed
first. The Calico tier `cloud` applies to `p-*` namespaces only.

Project egress (B38, 2026-11-16): the floor `cloud.project-egress-floor`
denies TCP 25, 465, 587 and 2525 to every address before any Pass, so Apps
cannot send email directly (Viktor's decision V8); Cloud's Project policy
denies the same ports. Project pods leave through the home WAN, SNATed to
`config.tfvars` `public_ip`, and pod IPv6 is ULA with no NAT66, so Apps
egress over IPv4 only. The console gets that address as
`CLOUD_OUTBOUND_IPV4` (`deploy_rules.tf`) and shows it in `/help/apps`, the
Connect dialog and `cloud help apps`. A new WAN address reaches Cloud with
the next apply of `stacks/cloud`. Since 2027-01-01 CrowdSec never bans the
home address, so it never bans a Project App either; detection still runs
and logs (`docs/runbooks/cloud.md`, "CrowdSec and the home address").

## A request to a Project App, and what admission allows

Since app-kit K1 (the cloud repo's `docs/plans/2026-11-14-cloud-app-kit.md`)
every App, public or private, runs three pods: the App, its edge (pinned
Caddy) and its oauth2-proxy (pinned, on `cloud-apps`). Traefik routes the
App's host to the edge only. The edge deletes forged identity headers
(`X-Cloud-User-*`, `X-Cloud-Edge-Secret`, `X-Auth-Request-*`,
`X-Authentik-*`, both spellings), sends `/oauth2/*` to the oauth2-proxy,
asks it at `/oauth2/auth` who is signed in, and passes that to the App as
`X-Cloud-User-Id`, `-Email` and `-Username` with the App's edge secret
(Secret `edge-<app>` in the Project namespace, made by Cloud's OpenTofu
module). A public App's oauth2-proxy has `--email-domain=*` and no emails
file; a private App's has the email allowlist. Not signed in, a public App
gets the request anonymously and a private App redirects a page load to
sign-in and answers other requests 401. The session cookie is the
host-only `__Host-oauth2_proxy` (no `--cookie-domain`), so script on a
sibling host cannot plant a session for another App. Services `edge-<app>`
and `auth-<app>` select only pods running the current Caddyfile and args
(pod labels `cloud.viktorbarzin.me/edge-config` and `auth-config`), so an
access change answers 503 or 502 until the new pods are ready instead of
serving with the old rules. The Project quota holds a surge pod for every
edge and oauth2-proxy beside the App's own, so the new pods start while
the App's new pod is still getting ready. Cloud's Project policy lets
Traefik reach only edge pods with the `edge-config` label. Every Service
`edge-<app>` names the ServersTransport `cloud/app-edge`
(`stacks/cloud/main.tf`), so Traefik waits 125 s for an App's response
headers, the request timeout `cloud help limits` states, instead of its
global 30 s. `cloud-managed-service` admits no other `traefik.*` Service
annotation. The edge opens one connection to the App per request
(`keepalive off` in its Caddyfile): the App's Kubernetes Service balances
connections, and a kept connection would stay on a stopping pod through
its preStop delay.

```mermaid
flowchart LR
  T[Traefik] -->|Ingress app-app| E["edge-app<br/>Caddy"]
  E -->|"/oauth2/auth, /oauth2/*<br/>TCP 4180"| O["auth-app<br/>oauth2-proxy"]
  E -->|"X-Cloud-User-* +<br/>X-Cloud-Edge-Secret"| A["app-app<br/>App code"]
  O -->|"TCP 9000"| AK[Authentik server]
  R[cloud-reconciler] -->|"once per Deploy,<br/>before the rollout"| J["Job app-app-m&lt;deploy&gt;<br/>container migrate"]
```

`stacks/cloud/access_rules.tf` pins this. `cloud-managed-edge-config`
accepts the public and the private Caddyfile, and the fixed page of a
suspended App or an App in maintenance (`cloud_edge_pages`: every request
answers 503 with that page and nothing is proxied). A suspended App's
Deployment `app-<app>` runs 0 replicas; `cloud-managed-deployment` admits
0 on App and worker Deployments only, so the edge and the oauth2-proxy always run and
the App's address always answers. The rule reads Deployment writes, not
the `deployments/scale` subresource (a Scale object has no pod template to
tell an App from an edge). The reconciler's project role has no
`deployments/scale`, so only an admin can scale that way. No Deployment
runs more than 3 replicas (an App's `instances`, the cloud repo's B21).
An App with 2 or more instances has a PodDisruptionBudget `app-<app>`;
`cloud-managed-pdb` admits only that name, `minAvailable: 1`, no
`maxUnavailable`, `unhealthyPodEvictionPolicy: AlwaysAllow` and a
`matchLabels` selector on one App's `component=app` pods, so no PDB holds
an edge or oauth2-proxy pod and an unready App pod never holds a drain. A
drain does wait on an App's last ready pod while its other instances are
not ready; the drain script's rollout restart (B10) starts a replacement on
another node first, and the wait ends once that pod is ready. App pods
spread over nodes when they can: `cloud-managed-pod` admits exactly one
`topologySpreadConstraints` entry on App pods, `maxSkew` 1 on
`kubernetes.io/hostname`, `ScheduleAnyway`, over the App's own pods. The running
Caddyfile's App leg has three retry lines (`lb_try_duration 5s`,
`lb_try_interval 250ms`, `lb_retry_match expression false`): a refused
connection to a crashed instance is dialled again, and a request that
reached the App is never sent twice. `cloud-managed-edge-config` admits
the file with and without them (`cloud_caddyfile_retry`) until a later
change requires them. `cloud-managed-pod` and
`cloud-managed-deployment` accept the edge with its one `secretKeyRef`
env value (Secret `edge-<app>`, key `secret`) and the oauth2-proxy with
exactly one of the emails file and `--email-domain=*`, and the ingress
floor passes edge pods to oauth2-proxy pods on TCP 4180. App pods may have
one init container, `migrate` (app-kit K3), with the App container's image
and no `restartPolicy`; edge and oauth2-proxy pods may have none, and every
container rule (extended resources, ephemeral limits, probe and hook
hosts) covers init containers too.

A Deploy's migrations (cloud backlog B16) run once per Deploy, before its
rollout, as a Job the reconciler starts through the Kubernetes API (the
cloud repo's `src/reconciler/migrate-job.ts`; the App pod's init container
stays only behind `RECONCILE_MIGRATE_AS=init` for one release). The
project role grants `create`, `get`, `list` and `delete` on `jobs` and
`get` on `pods/log`, and no `create` on pods. `cloud-managed-job` admits a
Job whose pod template passes every pod rule and which runs one pod once
(`backoffLimit` 0, `restartPolicy: Never`, a deadline up to 12 h, a TTL up
to a day). It is a Deploy's migrations, component `migrate`, named
`app-<app>-m<9 hex>`, with no owner; never component `app`, which the App's
Kubernetes Service would select. A Job whose pod is component `cron` (B19's
cron run) is left to its own policy. A `migrate` pod has one container `migrate`
running an image by digest with no command and 1 to 8 args, no port, probe
or hook. Only its Job makes it: `cloud-managed-pod` wants a controlling Job
owner, and `cloud-managed-deployment` refuses the component. The App's
Kubernetes Service selects component `app`, so it never sends the Job a
request. The ingress floor has no rule for `migrate` pods; egress is the
Project's, as for the App.

Worker and cron Services (the cloud repo's B18 and B19) run App code with
no edge, no oauth2-proxy and no Ingress. Their pods carry the label of the
App they run from (`cloud.viktorbarzin.me/app=<app>`), component `worker`
or `cron`, and run one container `app` with the App's image and a command.

| Service | Object in `p-<project>` | What admits it |
|---|---|---|
| Worker | Deployment `worker-<name>`, component `worker`, 0 or 1 replicas, RollingUpdate with `maxSurge: 0` and `maxUnavailable: 1`, no ports, probes or init container | `cloud-managed-deployment`: the pod rules, no init container (App pods only), 0 replicas allowed |
| Cron | CronJob `cron-<name>`, component `cron`, time zone `Etc/UTC`, `concurrencyPolicy: Forbid`, `startingDeadlineSeconds: 60`, Job `backoffLimit: 0`, `activeDeadlineSeconds: 43200`, `ttlSecondsAfterFinished: 86400` | `cloud-managed-cronjob`: every pod rule on the Job template's pod, plus component `cron`, no init container, `restartPolicy` Never or OnFailure, and `activeDeadlineSeconds` set and at most 43200 |
| Scheduled run | Job `cron-<name>-<digits>`, made by the CronJob controller, owned by the CronJob as its controller | `cloud-managed-cron-job`: the same pod and deadline rules, one owner, CronJob `cron-<service>`, and that name |
| Manual run | Job `cron-<name>-m<run id>`, created by the reconciler from the CronJob's `jobTemplate`, label `cloud.viktorbarzin.me/run=<id>`, owned by the CronJob, not as its controller | `cloud-managed-cron-job`, as above; the reconciler's `jobs` create right |

`cloud-managed-cron-job` matches only Jobs whose pod is component `cron`;
`cloud-managed-job` (the cloud repo's B16, migrations) checks every other
Job but a one-off job's (below). The pods of both kinds of run meet `cloud-managed-pod`.

For crons the project role grants `cronjobs` with the full write verbs;
a manual run uses the `jobs` create right that B16 added. A finished Job is removed by its
`ttlSecondsAfterFinished`, and with its CronJob by the owner reference, so
the reconciler never updates or deletes a cron run. `concurrencyPolicy: Forbid`
keeps two scheduled runs apart, and a manual run asked for while a run is
active is skipped. A scheduled start during a manual run still starts,
because the CronJob controller counts only the Jobs it controls, so those
two can overlap.

Network: the egress floor selects every pod in a managed namespace, so
worker and cron pods reach DNS, the Project's Postgres and the internet
like App pods, within Cloud's own Project policy. The ingress floor passes
connections only to edge, oauth2-proxy and App pods, so nothing connects
to a worker or cron pod. The floor passes App-to-App traffic into an internal App only from
component `app` pods, so a worker or cron pod cannot call an internal App.

A one-off job (cloud backlog B20, `cloud run <project> <app> -- <command>`)
is a Job the reconciler starts when a User asks, with the App's live image,
env, secrets and Size and the User's command as the container's command,
never through a shell (the cloud repo's `src/reconciler/job-runs.ts`). The
B16 Job rights cover it. `cloud-managed-job` skips a Job whose pod is
component `job`, and `cloud-managed-one-off-job` admits it: every pod rule,
one pod once (`backoffLimit` 0, `restartPolicy: Never`), a deadline up to
4,260 s (10 min to start, 1 h to run and a minute), a TTL up to a day,
named `job-<app>-<9 hex>`, labelled like its pod, no owner. A `job` pod has
one container `job` running an image by digest with a command of 1 to 64
items of at most 4,096 characters, no args, port, probe, hook or init
container. Only its Job makes it, and no Deployment runs one. No
Kubernetes Service selects component `job`, and the ingress floor has no
rule for it; egress is the Project's. Like a worker or cron pod, a job
pod cannot call an internal App.

Shell and psql sessions (cloud backlog B22, Viktor's decision V4) are the
one path where the console reaches into a Project. The CLI asks the API
for a session (owner only, through `cloud login` or an Access Token made
with `--allow-shell`, never a console cookie) and opens the WebSocket
`/api/exec/<session>` with the one-time ticket the API answered. The
console then runs `pods/exec` as `cloud/cloud-console`. Three layers keep
that narrow. RBAC: ClusterRole `cloud-console-exec` (pods get and list,
pods/exec get and create) is bound only by RoleBinding `cloud-console-exec` in
each `p-*` namespace, which the reconciler may create (`bind` on that
role) and `cloud-reconciler-scope` pins to that name, role and subject.
Admission: `cloud-console-exec` (CONNECT on pods/exec, attach and
portforward, for the console only, in every namespace) admits only exec,
only in managed `p-*` namespaces, and only `sh` in container `app` or
`psql` in container `toolbox`, so never the edge or the oauth2-proxy.
Network: a `psql` toolbox is a Job the reconciler starts per session,
admitted by `cloud-managed-toolbox-job` and the pod rules (one container
`toolbox` running the pinned `postgres:18-alpine` with the command
`sleep <seconds>`, env only plain values and keys of Secret
`pg-<its Postgres>`, no token, a read-only root, no port, probe or envFrom,
only emptyDir volumes, no owner, a deadline up to 3,780 s, only its Job
makes the pod and no Deployment runs one). The egress floor lets toolbox
pods reach DNS and the CNPG primary and then denies them, before any
Pass, so a toolbox reaches neither the internet nor another pod. The
ingress floor has no rule for it. The reconciler gets the image as
`TOOLBOX_POSTGRES_IMAGE` from the same local the policy pins. The
apiserver audit policy logs every exec. Rollback: remove the ClusterRole.

The shapes from before K1 are refused: `cloud-managed-ingress` admits
only `edge-<app>` port `edge` as a backend, never `auth-<app>`; the edge
must carry its edge secret; the oauth2-proxy must use
`--upstream=static://202`, never its edge; and the Caddyfile must hold the
sign-in check, never `respond /oauth2/* 404` alone. The ingress floor
passes nothing from Traefik to oauth2-proxy pods or from oauth2-proxy pods
to edge pods, so a Project policy cannot open the old path either.

Internal Apps (B17, 2026-11-16): an App with `access: internal` runs only
its App Deployment and Kubernetes Service `app-<app>`, with no edge,
oauth2-proxy or Ingress. Its https address answers 404 from the internet
like any unknown host, and on the LAN the wildcard gives the same Traefik
404. Cloud keeps its name held. The Apps of its Project that list it
in `connects` call `http://app-<app>.p-<project>.svc.cluster.local` from
their `CLOUD_URL_<NAME>`. The ingress floor passes App pods to internal App
pods (label `cloud.viktorbarzin.me/access=internal`) on any TCP port
inside managed namespaces only (on TCP 3000 alone before Cloud spec
003-app-sources, when every App listened there), and Cloud's Project
policy admits only its own namespace's callers, on the App's own `port`. The floor
cannot say "the same namespace"; Cloud starts App pods only after the
Project policy exists.
Admission needs no new rule: an App Deployment never needed an edge
sibling, and `tests/cloud-access.test.sh` applies one through every policy.

## App images (Cloud spec 003-app-sources)

An App runs either an image Cloud built from its repo
(`ghcr.io/viktorbarzin/cloud-<project>_<app>`, by digest) or a published
image the Project File names by digest, from a registry in
`IMAGE_REGISTRIES`. A Worker or Cron may run its own image too. Cloud
gives the pull secret `cloud-registry` (the `read:packages` token) only to
its own Project's builds and the placeholder; any other image gets no
`imagePullSecrets` and `imagePullPolicy: Always`.

```mermaid
flowchart LR
  P["App, worker, cron,<br/>migrate, job pod<br/>p-&lt;project&gt;"] -->|"own build<br/>cloud-registry secret"| G["ghcr.io/viktorbarzin/<br/>cloud-&lt;project&gt;_*"]
  P -->|"published image<br/>no secret, Always"| R["docker.io, ghcr.io, quay.io, ...<br/>(IMAGE_REGISTRIES)"]
  P -. "refused at admission" .-> X["another Project's build,<br/>ghcr.io/viktorbarzin/*,<br/>forgejo, registry, 10.0.20.10,<br/>docker.io/viktorbarzin/*"]
```

Three infra pieces hold this:

| Piece | Where | What it does |
|---|---|---|
| Pull policy | Kyverno `set-image-pull-policy`, `pull_policy_namespace_selector` in `stacks/kyverno/modules/kyverno/image-conditions.tf` | skips namespaces labelled `cloud.viktorbarzin.me/managed=true`, so the `Always` Cloud renders stays. With `IfNotPresent` a published image could start from a private image another workload left on the node, without any credential |
| Foreign images | the last `cloud-managed-pod` rule in `stacks/cloud/access_rules.tf` (`cloud_image_owner`) | in app, worker, cron, migrate and job containers, an image under `ghcr.io/viktorbarzin/` is admitted only when it starts with `ghcr.io/viktorbarzin/cloud-<namespace without p->_`; images of `forgejo.viktorbarzin.me`, `registry.viktorbarzin.me` and `10.0.20.10`, and Docker Hub's `viktorbarzin/` under any Docker Hub host or none, are refused. The node cache at 10.0.20.10 signs in to ghcr with Cloud's pull token and to Docker Hub as the homelab's account (`secret/registry-cache`), so without this rule a Project could pull another Project's private build, or a private image of that account, through it. The list assumes the account is in no Docker Hub organization (`dockerhub_namespaces`) |
| Registry list | `cloud_image_registries` in `stacks/cloud/deploy_rules.tf`, env `IMAGE_REGISTRIES` on the console and the reconciler | the registries a Project File may name. `tests/cloud-deploy.test.sh` checks that each host is one Kyverno's `require-trusted-registries` admits (`trusted_registry_prefixes`) and that it names no homelab host |

The cloud repo's `docs/build/app-sources-infra.md` has the apply order
and the live checks.

## Buckets

A Bucket Service (cloud B26) is a bucket in Garage, the S3 store in
namespace `garage` (`stacks/garage`, B25; one pod, S3 on 3900, admin API on
3903, region `garage`). Cloud's reconciler owns every bucket and key it
makes. Garage's key `cloud-backup` belongs to `stacks/garage`, and Cloud
never touches it.

```mermaid
flowchart LR
  A["Project pods<br/>p-*"] -->|"S3 :3900, own key<br/>(floor Pass + Project policy)"| G["Garage<br/>ns garage"]
  C["console<br/>ns cloud"] -->|"S3 :3900, the Bucket's key"| G
  C -->|"role cloud-console-buckets"| V["Vault<br/>_cloud/bucket-*"]
  R["reconciler<br/>ns cloud"] -->|"admin :3903, admin token"| G
  R -->|"writes _cloud/bucket-*"| V
  B["garage-backup CronJob"] -->|"nightly rclone sync"| N[("NFS /srv/nfs/cloud-buckets")]
  J["restore Job<br/>bucket-restore-*"] -->|"read-only mount"| N
  J -->|"S3 :3900, the Project's key"| G
```

| Piece | What it is |
|---|---|
| Names | bucket alias `p-<project>-<service>-<10 hex>`, key `cloud:<project>/<service>` with read and write on that bucket only, quota `maxSize` from the Size's Bucket storage |
| Settings | reconciler: `GARAGE_ADMIN_URL`, `GARAGE_S3_URL`, `GARAGE_ADMIN_TOKEN_FILE`, `BUCKET_TASK_IMAGE`, `BUCKET_TASK_UID` (10001); console: `VAULT_ADDR`, `VAULT_KUBERNETES_MOUNT`, `VAULT_CONSOLE_ROLE` (`deploy_rules.tf`) |
| Network | the egress floor Passes managed namespaces to Garage's pods (`app == 'garage'`) on TCP 3900 only, after the mail-port and toolbox Denies; Cloud's Project policy then allows it only for a Project with a Bucket. Namespace `cloud` has no egress policy (see "Builds and network"), so the console and reconciler need no rule; Garage's own NetworkPolicy admits 3900 from managed namespaces and namespace `cloud`, and 3903 from the console and reconciler pods |
| Restore Job | `bucket-restore-<9 hex>` in `cloud`, labelled with the component `bucket-restore`, the Project and the task id; the pinned rclone image as uid and gid 10001, `/bin/sh -c <script> bucket-restore <bucket> <key> <date>`, no token, read-only root, every capability dropped, 30 min deadline, gone an hour after it ends; its key in Secret `bucket-restore-<9 hex>`, owned by the Job |
| Backup volume | PersistentVolume `cloud-bucket-backups` on `/srv/nfs/cloud-buckets`, `ReadOnlyMany`, mount option `ro` and CSI `read_only`, bound by its claimRef to claim `cloud/cloud-bucket-backups` only |
| Admission | `cloud-bucket-task` pins the Job's shape and its three arguments: a bucket name of Cloud's form, a key with no leading `/`, no `.` or `..` segment and no control character (the mount holds every Project's backups), and a date. `cloud-bucket-task-secret` pins the Secret. The reconciler's Jobs and Secrets in `cloud` split by name: `bucket-restore-*` go to these two, every other one to `cloud-pg-task` and `cloud-pg-task-secret`. `cloud-bucket-backups-mount`, for every pod in every namespace, lets only a restore pod in `cloud`, owned by its Job, mount the claim, read-only and without a subPath, and refuses any inline `nfs` or `csi` volume on the backup share |
| Network of a restore | NetworkPolicy `cloud-bucket-tasks`: no ingress; egress to DNS and Garage's pods on 3900 only |
| Image pin | `local.cloud_bucket_task.image` in `access_rules.tf`, fed to the reconciler as `BUCKET_TASK_IMAGE`; `tests/cloud-deploy.test.sh` checks they match. `stacks/garage` pins the same image for its CronJob; Renovate bumps both |

The restore script and the bucket's own key limit what one restore writes:
Garage refuses the key any bucket but its own. The mount lets a restore pod
read every Project's backup, so the policy keeps the key argument inside
its bucket's directory. `tests/cloud-access.test.sh` checks the Job, Secret
and pod shapes, the refused variants, the floor rule and the console's
Vault role in kind.

## Error reports

Every Cloud App reports its errors to GlitchTip with no setup (plan
`docs/plans/2026-12-05-zero-setup-error-reports.md`, cloud ADR-0008). Cloud's
projects live in GlitchTip's organization `cloud`, apart from Viktor's own
projects in `viktor`: GlitchTip checks only a member's organization role, so
a token with access to both could delete Viktor's projects too.

```mermaid
flowchart LR
  P["App, worker, cron pods<br/>p-*"] -->|"SENTRY_DSN, :8080<br/>(floor Pass + Project policy)"| I["glitchtip-ingest<br/>ns glitchtip"]
  I -->|"envelope, store paths"| G["GlitchTip<br/>org cloud"]
  B["visitor's browser"] -->|"SENTRY_BROWSER_DSN<br/>https://app host/_t/x/"| G
  R["reconciler<br/>ns cloud"] -->|"REST API, token of org cloud"| G
  R -->|"error_projects rows"| D[("Cloud DB")]
```

| Piece | What it is |
|---|---|
| Projects | two per App, `server` and `browser`, slug and name `<project>-<app>-<kind>-<6 hex>`, team `apps`; GlitchTip 7 makes a slug from the name and ignores the slug it is sent. The Cloud DB table `error_projects` records each slug, GlitchTip id and DSN, and is the truth; nothing is looked up by name |
| DSNs | `SENTRY_DSN` = `http://<key>@glitchtip-ingest.glitchtip.svc.cluster.local/<id>`, the key in hex as Sentry SDKs require; `SENTRY_BROWSER_DSN` = `https://<key>@<App host>/_t/x/<id>`, through the Ingest path, whose IngressRoute matches every host. Secret `errors-<app>` in the Project namespace, read as optional env by App, worker and cron containers and by migrate and one-off Jobs |
| Settings | reconciler: `GLITCHTIP_API_URL` (`http://glitchtip.glitchtip.svc.cluster.local`), `GLITCHTIP_ORG` (`cloud`), `GLITCHTIP_TEAM` (`apps`), `GLITCHTIP_INGEST_URL`, `GLITCHTIP_TOKEN_FILE` (`deploy_rules.tf`) |
| Network | the egress floor `cloud.project-egress-floor` Passes managed namespaces to pods `app == 'glitchtip-ingest'` in `glitchtip` on TCP 8080; Cloud's Project policy then allows it for App, worker and cron pods only. No Project pod reaches GlitchTip itself. `glitchtip-ingest` passes only `/api/<id>/{envelope,store,minidump}/` and allows 20 requests a second per pod with a burst of 200, answering 429 beyond that |
| Lifecycle | before each apply the reconciler makes the projects an App lacks; when GlitchTip fails, the apply goes on with the DSNs Cloud has stored, or none, and a later apply makes the rest. A deleted Project held for restore keeps its projects and gets no new ones. After an apply the projects of a removed App are deleted, and a purge deletes all of the Project's |
| Who reads them | Viktor only, in GlitchTip. The error bridge reads only the slugs in its own list, so Cloud's projects never reach the fixer |

## Grants and the Homelab Service list

A Cloud Service reaches past its Project only through a Grant: an entry in
its Project File's `grants` field that an Operator approved (Cloud spec
`specs/001-grants`). Infra decides what a Grant may name, in one list; Cloud
decides who gets it.

| Piece | What it is |
|---|---|
| The list | `modules/cloud_homelab_services/lists.tf`, locals only: `cloud_homelab_services` (each Homelab Service: kind `cluster`, `lan`, `tailnet`, `mail` or `nfs`, destinations, env, optional credentials path), `cloud_grantable_vault_paths`, `cloud_grantable_vault_roles`, `cloud_grantable_cluster_roles`, `cloud_lan`, `cloud_zones`, `cloud_dns_only_hosts`, `cloud_home`, `cloud_gpu`. `outputs.tf` gives each list and the JSON document Cloud reads |
| Who reads it | `stacks/cloud` (`homelab_services.tf`: ConfigMap `cloud-homelab-services`, key `homelab-services.json`, and the floors and admission rules), `stacks/vault` (the reconciler's source reads, the Vault roles), `stacks/metallb` (pool `cloud-lan`), `stacks/cloudflared` (zones, DNS token, DNS-only records), `stacks/authentik` (the `cloud-apps` redirect URIs). Each calls the module from its own `homelab_lists.tf` |
| How Cloud reads it | The ConfigMap is mounted as a directory at `/etc/cloud/homelab-services/` in the console and the reconciler, `HOMELAB_SERVICES_FILE`. Cloud reads it with a 30 s cache and never writes it; a file that does not parse is `homelab_services_unavailable`, never an empty list |
| Credentials | The reconciler reads each approved credential Grant's source (I2: one plain KV path outside `secret/cloud/` each) and writes a copy to `secret/cloud/<ns>/_cloud/grants-<service>`, before each apply and every hour (loop `grant_credentials`; `CloudReconcilerLoopStalled` fires after 3 h). ExternalSecret `grants-<service>` turns the copy into the Service's env. No credential passes through OpenTofu |
| Reach | Egress floor Passes per destination (TCP), Vault on 8200, the tailnet control and API server; ingress floor Pass from `cloud_lan.sources` to pods labelled `cloud.viktorbarzin.me/lan-inbound=true`; admission for ServiceAccount `grant-<service>`, ClusterRoleBindings to listed ClusterRoles only, NFS PersistentVolumes on listed shares only, LoadBalancers on `cloud-lan` addresses only, Pod Security `baseline`, GPU pods, sidecars and the pinned tailnet container |
| Tailnet | The reconciler mints a single-use, 1 hour Headscale pre-auth key per Service with `headscale_api_key` (Vault `secret/cloud/system`, written by hand). The tags a tailnet entry names must be in `stacks/headscale/acl.hujson` `tagOwners` |
| DNS | Cloud writes records only in `cloud_zones`, with the token at `secret/cloud/cloudflare-dns` `token` (written by `stacks/cloudflared`), which has DNS edit on those zones only. A DNS-only record in the base domain zone is infra's: `cloud_dns_only_hosts`, which an Operator edits in the commit that goes with the approval |

Every list that may grow starts small: `cloud_zones` and
`cloud_dns_only_hosts` are empty, `cloud-lan` holds 10.0.20.217 to .220, and
an app's own entries join in the commit of its move. The apply order, the
Operator steps and the entries that wait for a migration are in the cloud
repo's `docs/build/grants-infra.md`. The runbook's "Grants" section says
how to add an entry.

## Apps' own sign-in

Since the cloud repo's spec 002-app-sign-in every Cloud App that is not
internal signs people in on its own Authentik client. The reconciler makes
each App's application, public OAuth2 client (`cloud-app-<app>-<6 hex>`,
PKCE) and groups before tofu, as service account `cloud-reconciler`. An
App's oauth2-proxy runs on that client and admits only the App's groups
(`--allowed-group`); in `signIn: app` and `oidc` modes there is no
oauth2-proxy and the edge passes every request to the App.

Everything the reconciler makes there is Cloud-owned and recorded in
Cloud's `app_sign_ins` table; its groups and agent accounts carry
`attributes.managed_by = "cloud"`. That is each
`cloud-app-<app>-<6 hex>` application and client, the groups
`<app>.<base domain> Users (<6 hex>)`, `Admins (<6 hex>)` and
`Agents (<6 hex>)` and their members, the policy bindings on those
applications, the agent service accounts `svc-cloud-app-<app>-<6 hex>-<agent>`
and their tokens, and the object rights on those groups it grants to
`cloud-inviter`'s role. No stack imports or manages them, and a drift or
cleanup pass leaves them alone (AGENTS.md, "Cloud-owned objects").

| Piece | What it is |
|---|---|
| Authentik's own address | Service `authentik-sign-in` in `authentik`, pinned ClusterIP 10.101.169.237: a Caddy TLS terminator with the public certificate that serves only `authentik.viktorbarzin.me` and proxies to the Authentik server. Pods `app.kubernetes.io/name=authentik-sign-in`, `app.kubernetes.io/component=sign-in-address`, port 8443. Chosen over a Traefik entry point because it opens no Traefik route: Calico matches addresses, and Traefik's address carries every LAN-only route (`stacks/authentik/modules/authentik/sign-in-address.tf`) |
| hostAliases | `cloud-managed-pod` admits no `hostAliases`, or exactly one entry, `authentik.viktorbarzin.me` at 10.101.169.237, on app, oauth2-proxy, migrate and job pods only. That is how those pods reach the public name in-cluster |
| Network | the egress floor `cloud.project-egress-floor` Passes app, oauth2-proxy, migrate and job pods to the terminator's pods on TCP 8443, after the mail-port and toolbox Denies; Cloud's Project policy then allows the same four. Calico sees the pod address after kube-proxy, so the rule names the pods, never the ClusterIP. Traefik's address stays denied. The oauth2-proxy Allow to the Authentik server on 9000 stays for the shared `cloud-apps` shape until the contract step |
| Admission | `cloud-managed-pod` admits both oauth2-proxy shapes: the shared `cloud-apps` client and each App's own client (`--client-id=cloud-app-<its App>-<6 hex>`, the public URLs on `authentik.viktorbarzin.me`, `--email-domain=*`, at most a fixed number of `--allowed-group`). `cloud-managed-edge-config` admits the pass-through Caddyfile of `signIn: app` and `oidc` beside the others |
| The reconciler's env and key | `AUTHENTIK_ADDRESS`, `AUTHENTIK_SIGN_IN_NAMESPACE`, `AUTHENTIK_SIGN_IN_POD_SELECTOR` (both terminator labels) and `AUTHENTIK_SIGN_IN_PORT`, from `local.cloud_authentik_sign_in` in `access_rules.tf`, so the reconciler renders the entry and the Allow admission and the floor pass. `AUTHENTIK_TOKEN_FILE` from Vault `secret/cloud/reconciler-authentik` field `token`, which `stacks/authentik` writes from the `cloud-reconciler` token (`module.cloud_reconciler_token`); only the reconciler's ExternalSecret `cloud-reconciler-authentik` reads it, an optional file (`deploy_rules.tf`, `reconciler.tf`) |

Rollout is expand then contract. Infra admits both oauth2-proxy shapes
before Cloud's release, so Apps on the shared client keep running and a
rollback of Cloud is the previous image alone. A week after every Project
applied on the release, infra drops the shared shape
(`cloud_oauth2_proxy_shared_args`, `args_private`, `args_public`), the
floor's 9000 Allow and Cloud's own 9000 Allow in its `modules/project`.
`cloud-apps` goes when Cloud's operator report shows no App on it. The
apply order and live checks are in the cloud repo's
`docs/build/sign-in-infra.md`; the runbook's "An App's sign-in" covers
finding an App's objects and rotating the reconciler's key.

## Connections on the shared primary

| Holder | Connections |
|---|---|
| console pool, role `cloud` (`APP_POOL_MAX` 4, plus 1 LISTEN) | 5 |
| reconciler pool, role `cloud` | 4 |
| `migrate` init container while it runs | 1 |
| **role `cloud` at most** | **10**, the figure in [docs/agents/databases.md](../agents/databases.md) |
| `cloud_provisioner` | 10 (CONNECTION LIMIT, B15): 2 workers x 4 + the size loop 1 = 9 |
| `cloud_state` | 10 (CONNECTION LIMIT) |

A second replica of either Deployment needs this budget raised first.

## CI

The workflow files are kept here, reviewed with the stack:
[cloud-ci/build.yml](cloud-ci/build.yml) and [cloud-ci/deploy.yml](cloud-ci/deploy.yml).
On 2026-11-13 the cloud repo's master still has its first build.yml (the full
test suite against a Postgres service, the console image only) and a
deploy.yml that sets only `cloud`; the runbook's "Register the repo with CI"
copies these two in. Once they are in place, the cloud repo builds both images
on GitHub Actions from its private mirror: one job on pushes to master,
`bun run check` and `typecheck`, then the console image (the Dockerfile's last
stage) and the reconciler image (target `reconciler`), each with its own build
cache and ghcr retention, with a newer push cancelling a running build. The unit, HTTP
and e2e suites run locally before a change lands, because private Actions
minutes are nearly used up. Woodpecker's deploy pipeline sets both images:
`cloud` (containers `migrate` and `cloud`) first, waiting for its rollout so
the migrations have run, then `cloud-reconciler` (container `reconciler`). It
reports the reconciler's rollout without failing on it, since the old pod may
first finish a job of up to 3780 s. Both Deployments ignore their images in Terraform
(`CI_SETS_IMAGE`). Registration: [docs/runbooks/cloud.md](../runbooks/cloud.md),
"Register the repo with CI".

## How to debug a stuck Project

A Project is stuck when its desired version stays ahead of its applied
version. Work down this list:

1. **Is the reconciler running?** `kubectl -n cloud get pods -l app=cloud-reconciler`.
   Down: runbook "Restart".
2. **Is the Project's job queued, running or failed?** In the `cloud` database:
   `SELECT id, kind, state, attempts, last_error, updated_at FROM reconcile_jobs WHERE project_id = (SELECT id FROM projects WHERE slug = '<project>') ORDER BY id DESC LIMIT 5;`
   A `running` job older than 10 minutes (`RECONCILE_STALE_SECONDS`) is
   requeued by the reconciler itself.
3. **What did OpenTofu say?** The job's `log_excerpt`, then the logs:
   `homelab logs query '{namespace="cloud", container="reconciler"} |= "<project>"'`.
4. **Admission refused an object?** The error names the policy
   (`cloud-reconciler-scope`, `cloud-managed-*`, `cloud-ingress-live-hosts`).
   A host the homelab took after the last `cloud` apply is refused by the live
   host guard; the Project must pick another name.
5. **Credentials?** `Vault login as role cloud-reconciler answered 403`,
   `password authentication failed for user "cloud_state"` or
   `"cloud_provisioner"`: check the ExternalSecrets
   (`kubectl -n cloud get externalsecret`) and runbook "Recover from a failed
   apply".
6. **State lock?** `Error acquiring the state lock` names the lock holder in
   `cloud_state`, schema `p_<project>`. Runbook "Recover from a failed apply".
