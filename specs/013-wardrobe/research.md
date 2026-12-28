# Research: Wardrobe

Checked on 2026-12-28 against Wardrowbe at `c7476ab` (release 1.16.0, cited as `wb:<path>:<line>`), claude-agent-service at `37bb724` (`cas:<path>:<line>`), this repo, and the live cluster. Upstream files were read as data only; nothing from them ran.

## R1 Images and upgrades
- **Decision**: `ghcr.io/anyesh/wardrowbe:1.16.0-backend@sha256:8ff89cd9a30f3a027341adb1b14eb375d59b28c4abc5ea7b0c7b82316500e53b` and `:1.16.0-frontend@sha256:c6e6526ce3f20f53b89d6310ebfa1b4bd5a2b26ca8b0e2aff1b0381f7a732869`. Renovate bumps them; a `renovate.json5` package rule groups both into one commit.
- **Rationale**: upstream publishes `<version>-<service>` tags "which Renovate can parse" (`wb:.github/workflows/docker-publish.yml:171-186`). Third-party pins in `.tf` belong to Renovate and the rails (`docs/architecture/automated-upgrades.md:7`). ADR-0002 adds no build: we run the published images. One commit per release keeps the frontend and backend on the same version.
- **Alternatives**: `backend-latest` (the upstream compose default, `wb:docker-compose.prod.yml:84`), which moves under us; a fork, ruled out by the spec.

## R2 Workload shape and migrations
- **Decision**: Deployment `wardrobe-backend`, strategy `Recreate`, one pod: init container `alembic upgrade head`, then containers `api` (uvicorn :8000), `worker` (`arq app.workers.worker.WorkerSettings`) and `image-worker` (`arq app.workers.image_worker.ImageWorkerSettings`), all from the backend image. Deployment `wardrobe-frontend` (:3000).
- **Rationale**: upstream migrates by hand with `kubectl exec ... alembic upgrade head` (`wb:k8s/README.md:128`) and requires "replace the code first, then migrate ... so that old code never runs against the migrated database" (`wb:README.md:262`). An init container in a `Recreate` pod gives that order on every rollout, with no manual step (Constitution I). The workers share the image, settings and upload volume (`wb:docker-compose.prod.yml:7-45,121-171`), so they roll with the API.
- **Memory** (upstream limits): api 512Mi, worker 1Gi, image-worker 1Gi (rembg holds a model), frontend 256Mi (`wb:k8s/backend.yaml:117`, `worker.yaml:88`, `image-worker.yaml:96`, `frontend.yaml:98`). No CPU limits (`docs/agents/resources.md:6`). Namespace tier `4-aux`, `restart-group = 3-nice-to-have`, as homebox and bambuddy.
- **Health**: liveness `GET /api/v1/health`, readiness `GET /api/v1/health/ready` (runs `SELECT 1`) (`wb:backend/app/api/health.py:14,44`). `/api/v1/health/ai` is not a probe: it calls `GET /v1/models`, which claude-agent-service does not serve.
- **Alternatives**: upstream's four Deployments plus a manual migration step; a migration Job, which runs while old pods still serve.

## R3 Sign-in (`access.household-only`, `access.phone-app-sign-in`)
- **Decision**: two Authentik OAuth2 providers in `stacks/wardrobe/authentik.tf`: `wardrobe` (confidential, redirect `/api/auth/callback/oidc`) and `wardrobe-mobile` (public, PKCE, redirect `/api/v1/auth/mobile-callback`). Both use `issuer_mode = "global"` and the same signing key. `OIDC_ISSUER_URL = https://authentik.viktorbarzin.me/application/o/wardrobe/`.
- **Rationale**: the backend validates every id token, web and mobile, against the `issuer` of one discovery document and accepts either client id as audience (`wb:backend/app/utils/oidc.py:52-81`, `wb:backend/app/api/auth.py:205-207`). Authentik's default per-provider issuer would give the mobile token a different `iss` and fail with `AUTH_TOKEN_INVALID`. Global mode gives every provider the issuer `https://authentik.viktorbarzin.me/`, while discovery stays at `/application/o/<slug>/` (Authentik docs, "Issuer mode"). Wardrowbe reads discovery from `OIDC_ISSUER_URL`, never from the issuer itself (`oidc.py:52`, `wb:frontend/lib/auth.ts:28`), so no discovery rewrite is needed. No stack here uses global mode yet.
- **Mobile discovery**: the app asks the user for the server address, then reads `GET /api/v1/auth/config` for the issuer and the mobile client id (`wb:backend/app/api/auth.py:78-95`). The callback forwards to `wardrowbe://auth/callback` (`auth.py:68-75`).
- **Alternatives**: per-provider issuers (mobile fails); one public client for both (reopens a settled decision).

## R4 Which group gates it
- **Decision**: bind both applications to `Home Server Admins` and `Home Users`, `policy_engine_mode = "any"`.
- **Rationale**: "Household access = the `Home Users` group"; "OIDC apps opt in with a policy binding" (`stacks/authentik/home-users.tf:4-9`, `docs/agents/ingress.md:13`). Viktor is in Home Server Admins. Wardrowbe has no group check: any valid token creates an account (`wb:backend/app/api/auth.py:192-261`), so the Authentik binding is the only gate. `app-access-guard.tf` fails the plan for an unbound application (`stacks/authentik/app-access-guard.tf:1-20`).
- **Invites** (`access.invite-household`): signing in creates the member's own wardrobe. Wardrowbe's Family feature joins by invite code (`wb:backend/app/api/families.py:209`); the email link needs SMTP and a verified email (`families.py:241-277`), so the plan uses the code.

## R5 Ingress
- **Decision**: two `ingress_factory` calls, both `auth = "app"`, `dns_type = "proxied"`. `wardrobe`: `/` to `wardrobe-frontend:3000`, Turnstile on by default. `wardrobe-api`: `ingress_path = ["/api/v1/"]` to `wardrobe-backend:8000`, `homepage_enabled = false`.
- **Rationale**: upstream sends `/api/auth/` to the frontend and the rest of `/api/` to the backend (`wb:nginx/templates/default.conf.template:22,48`). Forward-auth in front would break the iPhone app, which calls the API with a bearer token and no Authentik cookie (`wb:README.md:369-373`; `auth = "app"` per `docs/agents/ingress.md:9`). Turnstile attaches only where `/` is in `ingress_path` (`modules/kubernetes/ingress_factory/main.tf:199-211`), so the API and the mobile callback never meet it. `proxied` turns on the Uptime Kuma monitor (`main.tf:272-275,380`; `docs/agents/monitoring.md:47`), which covers `ops.uptime-check`.
- **`TRUSTED_PROXY_COUNT = 2`** (inferred: Cloudflare, then Traefik, append to `X-Forwarded-For`); quickstart step 9 checks it.

## R6 Database
- **Decision**: `wardrobe = {}` in `stacks/dbaas/modules/dbaas/app_databases.tf`; Vault static role `pg-wardrobe` at Tuesday 10:43 in `stacks/vault/app_db_roles.tf`; ExternalSecret on `vault-database`, key `static-creds/pg-wardrobe`, templating `postgresql+asyncpg://wardrobe:{{ .password }}@${var.postgresql_host}:5432/wardrobe`; Reloader restarts the pod.
- **Rationale**: the pattern of homebox and bambuddy (`stacks/homebox/main.tf:116-156`, `stacks/bambuddy/main.tf:276`, `docs/runbooks/db-credential-rotation.md:81-99`). Slots in use are minutes 0-27, 29-42, 44, 45; 28 and 43 are free. Wardrowbe needs Postgres 15+; its initial schema creates no extension (`wb:backend/migrations/versions/001_initial_schema.py`), and the shared cluster runs 18.

## R7 Redis
- **Decision**: ACL user `wardrobe` (`acl_users.json` and `local.redis_client_namespaces`), db 6: `redis://wardrobe:{{ .password }}@${var.redis_host}:6379/6`, from Vault `secret/redis/users#wardrobe`.
- **Rationale**: one ACL user per consumer namespace (`docs/runbooks/redis-acl.md:87-95`, as `stacks/tv/main.tf:123-124`). Wardrowbe accepts `user:password@` and a db index (`wb:README.md:347-356`). A db of its own keeps arq's generic keys (`arq:tagging`, `arq:images`, `wb:backend/app/workers/queues.py:3-4`) apart from other apps. Live `redis_db_keys` has 0 keys in db 6, and no file in this repo names it.

## R8 Photos
- **Decision**: `nfs_volume` `wardrobe-uploads`, `/srv/nfs/wardrobe`, `nfs-pve`, 20Gi, mounted at `/data/uploads` (`STORAGE_PATH`) in api, worker and image-worker. The directory is created owned by uid 1000 before the first apply (`docs/runbooks/nfs-prerequisites.md:16-41`).
- **Rationale**: the backend runs as uid 1000 (`wb:k8s/backend.yaml:43`). The u2net model is baked into the image (`wb:backend/Dockerfile:27-36`), so no model volume. `data.backed-up`: `/srv/nfs` goes to the nightly mirror and the Synology; the database to the per-database dump and the WAL archive (`docs/agents/storage-backup.md:20-25,162-164`).

## R9 AI (`ai.single-provider`)
- **Decision**: `AI_BASE_URL = http://claude-agent-restricted.claude-agent.svc.cluster.local:8080/v1`, `AI_API_KEY` from Vault `secret/claude-agent-service#api_bearer_token`, `AI_VISION_MODEL = AI_TEXT_MODEL = sonnet`, `AI_TIMEOUT = 180`, `AI_TAGGING_CONCURRENCY = 2`.
- **Rationale**: the restricted pod holds no Vault token, git-crypt key or RBAC (`stacks/claude-agent-service/restricted.tf:1-17`). That matters because a photo is untrusted input and the default path runs the CLI with tools. It checks `api_bearer_token` (`restricted.tf:61`); the admin pod would answer 401. `sonnet` is in `SUPPORTED_MODELS` (`cas:app/main.py:107-118`). The bake-off measured 11.0 s median and 13.2 s p95 per tag call on this path, 42.6 s for the first, so the 120 s default timeout is enough and 180 s covers a cold start.
- **`no_tools`**: a request field only (`cas:app/main.py:182,893`). The service has one shared bearer token (`main.py:196-206`) and no per-caller default, and Wardrowbe sends a fixed body (`wb:backend/app/services/ai_service.py:564-574`). Unknown fields such as `logprobs` and `reasoning_effort` are ignored (`main.py:184`). So Wardrowbe runs the default path at about $0.047 a call, the cost the spec accepts.
- **Fallback**: Wardrowbe always appends the configured endpoint as the last fallback (`ai_service.py:393-403`). That endpoint is claude-agent-service, so we set up no other provider.
- **Gap, outside our config**: Settings lets any signed-in user add AI endpoints (`wb:backend/app/models/preference.py:72-74`, `wb:frontend/app/dashboard/settings/page.tsx:1021`), tried before the default, and the backend sends `AI_API_KEY` to every endpoint (`ai_service.py:412-417`). A household member who adds one sends the shared bearer token there. No setting turns this off.
- **Alternatives**: local Qwen3-VL (rejected in the grilling); a no-tools URL in claude-agent-service (out of scope, see the final report).

## R10 Notifications (`suggest.in-app-only`)
- **Decision**: leave `NTFY_SERVER`, `NTFY_TOKEN` and every `SMTP_*` unset.
- **Rationale**: with no server channel the app sends nothing by itself (`wb:backend/app/config.py:137-146`). A user can still add an ntfy or Mattermost channel of their own in Settings (`wb:backend/app/services/notification_providers.py:135,284`); no setting turns that off.

## R11 Tag failure (`item.tag-failure-visible`)
- **Decision**: nothing to configure.
- **Rationale**: after the last arq try the worker sets the item to `error` with `ai_failed_at` and the failure (`wb:backend/app/workers/tagging.py:215-231,487-495`). The item shows the reason (`frontend/components/analysis-failure-reason.tsx`) and `POST /api/v1/items/{id}/analyze` retries it after a 120 s cooldown (`wb:backend/app/api/items.py:1558`, `config.py:131`).

## R12 Secrets
- **Decision**: `modules/vault/generated_secret` writes `generated/wardrobe/app` (`secret_key`, `nextauth_secret`) and `generated/wardrobe/oidc` (`client_secret`). The OIDC secret is read back by a `data` source with `depends_on`, a Residual secret, as `stacks/bambuddy/authentik.tf:19-31`.
- **Rationale**: `docs/agents/secrets.md:60-81`. The backend refuses to start with the default `SECRET_KEY` once OIDC is set (`wb:.env.example:31-36`).

## R13 Monitoring and verification
- **Decision**: the Uptime Kuma external monitor from R5, and `stacks/wardrobe/verify.sh` with the rollout and `/api/v1/health/ready` checks.
- **Rationale**: Wardrowbe has no metrics endpoint (none in `wb:backend/app/main.py`). `verify.sh` is optional for a stack without a `helm_release` (`scripts/verify/run:29,48-50`), but a Renovate bump runs forward-only migrations, so a bad image must be caught at once.
