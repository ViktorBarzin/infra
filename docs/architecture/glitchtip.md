# GlitchTip

GlitchTip is the error and crash tracker (ADR-0041). Apps report through the Sentry SDKs for browser, Python, Go, Node/Bun and Android. The dashboard is at `https://glitchtip.viktorbarzin.me`. Stack: `stacks/glitchtip`. Design: `docs/plans/2026-11-09-product-analytics-design.md`.

## Shape

```mermaid
flowchart LR
  B[Browser and Android SDKs] -->|"https://app host/_t/x/api/ID/envelope/"| T[Traefik Ingest path route, stacks/rybbit]
  T -->|"strip /_t/x"| S[Service glitchtip:80]
  K[In-cluster backends] -->|"http://glitchtip.glitchtip.svc/api/ID/envelope/"| S
  D[Dashboard and sentry-cli] -->|glitchtip.viktorbarzin.me| S
  S --> P[Pod: web + embedded worker]
  P --> PG[(Shared CNPG Postgres, database glitchtip)]
  P --> U[(PVC glitchtip-uploads-encrypted)]
```

| Piece | Value |
|---|---|
| Image | `docker.io/glitchtip/glitchtip`, an exact pin in `stacks/glitchtip/main.tf` that Renovate bumps |
| Workload | Deployment `glitchtip`, 1 replica, `Recreate`. The web server runs the background worker in the same process (`GLITCHTIP_EMBED_WORKER=true`), as GlitchTip's Helm chart does since 6.x. There is no Celery or beat process |
| Init containers | `migrate` runs `bin/run-migrate.sh` (migrations, cache table, partitions). `oidc-app` writes the allauth SocialApp for Authentik |
| Service | `glitchtip.glitchtip`, port 80 to container port 8000 |
| Database | `glitchtip` on the shared CNPG cluster, owner role `glitchtip` (`stacks/dbaas` `app_databases`). Password from the Vault static role `pg-glitchtip`, rotated Tuesdays at 10:42 UTC |
| Queue, cache, sessions | Postgres. `VALKEY_URL` is empty, which GlitchTip supports, so the stack does not use the shared Redis |
| Uploads | Source maps, ProGuard mappings and debug files on `glitchtip-uploads-encrypted` (`proxmox-lvm-encrypted`, 1Gi, autoresized to 10Gi) at `/code/uploads` |
| Retention | `GLITCHTIP_RETENTION_DAYS=90`. Events, transactions, logs, uptime checks and files inherit it |
| Uptime monitoring | Off since 2026-12-26 (`GLITCHTIP_ENABLE_UPTIME=false`). When on, GlitchTip schedules a check every second even with no monitors, about 27 statements/s and 85% of GlitchTip's WAL with the queue in Postgres. Uptime Kuma and Gatus watch the services |

## Ingest

DSNs point at the app's own host: `https://<key>@tv.viktorbarzin.me/_t/x/<project_id>`. The Sentry SDK posts to `/_t/x/api/<project_id>/envelope/`, the Ingest path route strips `/_t/x`, and GlitchTip serves `/api/<project_id>/envelope/`. GlitchTip finds the project from the path and the key, not from the host, so one GlitchTip serves every app host.

`ALLOWED_HOSTS` is `.viktorbarzin.me` plus the Service names, so requests arriving with an app's Host header are accepted. GlitchTip adds the pod IP itself for the kubelet probes.

The DSN that the GlitchTip UI shows uses `GLITCHTIP_DOMAIN` (`https://<key>@glitchtip.viktorbarzin.me/<project_id>`). Apps rewrite the host and add `/_t/x` when they set their DSN. In-cluster backends use `http://<key>@glitchtip.glitchtip.svc.cluster.local/<project_id>` with their server project's key and skip the public route.

The pod also serves its dashboard, API, `/admin/`, OTLP logs at `/v1/logs` and uptime pages on the same port. The Ingest path route should forward only the ingest paths: `/_t/x/api/<digits>/envelope/`, and `/_t/x/api/<digits>/minidump/` if native crash reports are wanted.

## Server and web projects

Each app that reports from its server has two projects (plan `docs/plans/2026-12-03-error-bridge-and-user-reports.md`):

| Project | Who sends | Key |
|---|---|---|
| `<app>` | browsers, through the Ingest path | public: it ships in every page, Vault `secret/glitchtip` `dsn_<app>` |
| `<app>-server` | the app's server, in-cluster | secret: only the cluster holds it, Vault `secret/glitchtip` `dsn_<app>_server` |

Anyone can read a browser key and send any event with it, so an Error in `<app>` may be forged. An Error in `<app>-server` came from the server, and only those start a fix without Viktor. Server projects exist for tv, tripit, health, tasks, vpn-portal, priority-pass, offline-reader, nextcloud-todos, reels, cloud and alexa-assistant (ids 21 to 31), made on 2026-12-03 from the Django shell. Errors from before that date stay in `<app>`.

The TV app has a third project, `tv-android` (id 74, made on 2026-12-09 from the Django shell). Its key is public too, since it ships in every APK, through the Ingest path on `tv.viktorbarzin.me`. The DSN is in Vault `secret/glitchtip` `dsn_tv_android` and `secret/ci/tv-release` `android_sentry_dsn`. GitHub's build takes it from the Actions secret `SENTRY_DSN` on the tv mirror, and `homelab deploy tv` passes it to a devvm build, with the Write key from `secret/ci/tv-release` `android_telemetry_write_key` (a copy of `secret/rybbit` `write_keys.tv`), since the app starts crash reports only with a Write key. Because the key is public, the error bridge files its Errors as `error-web` + `needs-approval` on viktor/tv, as for a web project (changed 2026-12-09), so the fixer waits for Viktor's `approved` label. TV app Errors from before 2026-12-09 stay in `tv`.

Apps on `modules/kubernetes/tanstack_app` get both projects with no manual step (plan `docs/plans/2026-12-05-zero-setup-error-reports.md`). On the stack's first apply, `errors.tf` in the module runs `kubectl exec` into this Deployment once, gets or creates `<app>` and `<app>-server` in org `viktor` with the Django shell, and writes `dsn_<app>` and `dsn_<app>_server` to Vault `secret/glitchtip`. CI's Vault policy can write that one path. The ExternalSecret `<app>-errors` gives the pod `SENTRY_DSN` and `SENTRY_BROWSER_DSN`. Plans never call GlitchTip, so a GlitchTip outage blocks only the first apply of a new app. wrongmove keeps its own wiring (`error_reports = false`). wifi's host is an nginx on its own IP, not Traefik, so `stacks/wifi` forwards `/_t/x/api/<id>/(envelope|store|minidump)/` to GlitchTip itself.

Other apps: each stack's `telemetry.tf` copies `dsn_<app>_server` into the app's `SENTRY_DSN` through an ExternalSecret. A new server project for one of them: run the get-or-create in `docs/runbooks/product-analytics.md` step 3, then point the stack at `dsn_<app>_server`.

The account `error-bridge@viktorbarzin.me` is an Admin of the organization with no password. Its API token `error-bridge-alerts` (scopes `project:read`, `project:write`, `event:read`, `event:write`, `org:read`; `project:write` lets the bridge keep the projects' alerts) is in Vault `secret/error-bridge` as `glitchtip_token`. The fixer's copy in `secret/error-fixer` is the older token `error-bridge`, without `project:write`. Both were made from the Django shell (`APIToken.objects.create(user=..., label=...)`, then `add_permissions([...])`).

## Cloud Apps: org cloud and the ingest proxy

Cloud Apps report to a second organization, `cloud` (plan `docs/plans/2026-12-05-zero-setup-error-reports.md`). Cloud's reconciler creates two projects per App in it, in team `apps`, and deletes them when the App leaves the Project or the Project is purged. The error bridge scans only the slugs in its `projects.json`, so it never files Cloud App Errors.

- `stacks/glitchtip/cloud_org.tf` makes the org, team `apps`, the user `cloud-reconciler@glitchtip.invalid` (Admin of org `cloud` only, no password) and its API token (`project:read`, `project:write`, `project:admin`, `team:read`), all get-or-create. The token goes to Vault `secret/cloud/system` `glitchtip_token`. GlitchTip checks a token against the user's organization role, so the token cannot reach org `viktor`. Every owner of org `viktor` is an owner of org `cloud` too; pick the org in the dashboard's switcher.
- Cloud Apps' servers cannot reach GlitchTip itself. Their DSN names `glitchtip-ingest.glitchtip.svc.cluster.local` (`stacks/glitchtip/ingest.tf`): an nginx that passes only `/api/<id>/(envelope|store|minidump)/` and limits each pod to 20 requests a second with a burst of 200, like the public Ingest path. Everything else gets 404. Cloud's egress floor passes App, Worker and Cron pods to it on port 8080 (`stacks/cloud/access_rules.tf`).
- Browsers of Cloud Apps use the App's own host, `/_t/x/`, as every other app does.

## Error bridge and fixes

Once a day at 06:00 London the CronJob `error-bridge` (namespace `claude-agent`, code `app/error_bridge` in claude-agent-service) files Errors as Forgejo issues, as the account `error-bot`:

| Error | Filed in | Labels | What starts the fix |
|---|---|---|---|
| server project, code fault | the app's repo | `error` | the label itself, from `error-bot` |
| web project, code fault | the app's repo | `error-web`, `needs-approval` | Viktor adds `approved` |
| either, a dependency unreachable (connection refused, DNS, database connect) | viktor/infra | `broken` | issue-responder, as for any `broken` issue |

It files an unresolved production Error with 3 or more events in the last 24 hours, at most 10 a run, highest count first. Outage issues carry only structured fields, never the Error's message, because issue-responder runs with full rights. Each issue's URL goes on the Error as a note; an Error that fires after its issue closed reopens it, and a second regression adds `needs-human` and stops. The repo map and rules are `app/error_bridge/projects.json`.

Each run also keeps one GlitchTip alert on every server project in that map: named `error-bridge burst`, 5 or more events in 10 minutes in production, posted to Slack #alerts through the webhook Alertmanager uses (Vault `secret/platform` `alertmanager_slack_api_url`, env `ERROR_BRIDGE_SLACK_WEBHOOK_URL`). It creates the alert when missing and corrects it when it differs; other alerts on the project are left alone. Web projects get none, since anyone can send their events. `ERROR_BRIDGE_DRY_RUN=true` prints and writes nothing; one run by hand: `kubectl -n claude-agent create job --from=cronjob/error-bridge error-bridge-manual`.

The fixer runs the error playbook on the Deployment `claude-agent-error-runner` (`stacks/claude-agent-service/error_runner.tf`), never on the main pod: no Vault, no cluster rights, and the only pod holding `error-fixer`'s push token. At most 2 fixer runs go at once, each with a 2-hour limit. The run reproduces the fault, adds a failing test, pushes the fix, waits for the deploy, checks the Error has stopped, resolves it and closes the issue. Brakes: the `paused` label on one issue, or removing a repo from `AFK_ALLOWLIST`.

Apps outside the bridge: wrongmove and plotting-book keep their code on GitHub; blog, kms, pages and terminal-lobby send no server Errors.

## Sign-in and access

- Authentik OIDC application `glitchtip` (`stacks/glitchtip/authentik.tf`), confidential client `glitchtip`, bound to Home Server Admins only.
- The `oidc-app` init container upserts the matching allauth SocialApp (provider `openid_connect`, id `authentik`, PKCE on) on every pod start from the client secret in Vault, so nothing is configured by hand in `/admin/`. The callback is `https://glitchtip.viktorbarzin.me/accounts/oidc/authentik/login/callback/`.
- Local sign-up is closed (`ENABLE_USER_REGISTRATION=false`) once the first account exists. OIDC sign-up is open (`ENABLE_SOCIAL_APPS_USER_REGISTRATION=true`), because Authentik admits only Home Server Admins. A new admin gets an account on first login and then needs adding to the organization in GlitchTip.
- An account that belongs to no organization sees an empty dashboard, with no projects and no issues, even though events are arriving. The organization `viktor` holds every app's project. To make an account its owner:

  ```sh
  kubectl -n glitchtip exec deploy/glitchtip -c glitchtip -- ./manage.py shell -c "
  from apps.users.models import User
  from apps.organizations_ext.models import Organization, OrganizationUser, OrganizationOwner
  from apps.organizations_ext.constants import OrganizationUserRole
  u = User.objects.get(email='<email>'); o = Organization.objects.get(slug='viktor')
  ou, _ = OrganizationUser.objects.update_or_create(user=u, organization=o, defaults={'role': OrganizationUserRole.OWNER})
  OrganizationOwner.objects.get_or_create(organization=o, defaults={'organization_user': ou})"
  ```

  An owner can then invite other admins from Organization, Members in the dashboard.
- `ENABLE_ORGANIZATION_CREATION=false`: after the first organization, only superusers create organizations.
- The ingress is `auth = "app"`, so GlitchTip's own login is the gate. Forward auth would block `sentry-cli` and `glitchtip-cli`, which upload source maps and ProGuard mappings from CI with GlitchTip API tokens.

GlitchTip reads neither `SECURE_PROXY_SSL_HEADER` nor `ACCOUNT_DEFAULT_HTTP_PROTOCOL` from the environment, and without them Django treats every request behind Traefik as http, so allauth would send Authentik an http `redirect_uri`. The stack mounts `glitchtip/settings_proxy.py` (`glitchtip.settings` plus those two lines) and sets `DJANGO_SETTINGS_MODULE` to it.

## Secrets

Vault KV `secret/glitchtip`, synced by the `glitchtip-secrets` ExternalSecret:

| Key | Use |
|---|---|
| `secret_key` | Django `SECRET_KEY` |
| `email_url` (optional) | `smtp+tls://<user>:<password>@mail.viktorbarzin.me:587`, with `@` in the user written as `%40`. Without it GlitchTip sends no mail, and alerts can go to webhooks |
| `dsn_<app>`, `dsn_<app>_server` | The DSNs of each Instrumented app (`docs/runbooks/product-analytics.md`) |

The Authentik client secret is in `secret/generated/glitchtip/oidc` (key `client_secret`), written by the `modules/vault/generated_secret` call in `authentik.tf`. The `glitchtip-oidc` ExternalSecret gives it to the `oidc-app` init container and GlitchTip. Terraform reads the same path for the Authentik provider, which has no write-only argument, so the value is a Residual secret in the encrypted state (ADR-0046). To rotate it, increment `wo_version` and apply: one apply writes the new value, sets it on the provider, and Reloader restarts GlitchTip.

## Backups

The events live in Postgres, and the nightly `postgresql-backup` job dumps every database on the shared cluster (`pg_dump -Fc` per database), which reaches the On-site copy on the Synology (`docs/agents/storage-backup.md`). The uploads volume has no backup job: its files are build artifacts that CI uploads again with each release. Losing it means older releases' crashes stay obfuscated until they age out.

## Monitoring

- Uptime Kuma: `[External] glitchtip` is created by `external-monitor-sync`, because the ingress is `dns_type = "proxied"`.
- Kubernetes: pod restarts, OOM kills and replica mismatch come from the cluster-wide alerts.
- GlitchTip's Prometheus endpoint (`ENABLE_OBSERVABILITY_API`) stays off. It serves `/metrics` without authentication on the same port as the dashboard, so it would be public on `glitchtip.viktorbarzin.me` and on every app host through the Ingest path.

## First apply checks

Order: `dbaas` (creates the database and role), `vault` (the `pg-glitchtip` role), then `glitchtip`. The `glitchtip` apply writes the OIDC client secret itself. `secret/glitchtip` needs `secret_key` before the pod starts.

1. `kubectl -n glitchtip logs deploy/glitchtip -c migrate` ends with the partition step, and `-c oidc-app` prints `SocialApp openid_connect/authentik configured`.
2. `https://glitchtip.viktorbarzin.me/login` shows an Authentik button. Signing in lands back on GlitchTip. If Authentik reports a redirect URI mismatch with `http://`, the settings module is not loaded.
3. The first account to sign in creates the first organization. If the organization already exists, for example because projects were made from the shell first, the account joins nothing: make it the owner as in "Sign-in and access". Make it a superuser if `/admin/` is needed: `kubectl -n glitchtip exec deploy/glitchtip -- ./manage.py shell -c "from apps.users.models import User; User.objects.filter(email='<email>').update(is_staff=True, is_superuser=True)"`.
4. Send a test event through the Ingest path once the route in `stacks/rybbit` exists, for example with `sentry-cli send-event` against the `/_t/x/` DSN, and check it appears.
