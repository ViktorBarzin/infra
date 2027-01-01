# Wardrobe

Wardrobe is the household's digital wardrobe at `https://wardrobe.viktorbarzin.me`. A person photographs a garment and the app tags its type, colours, pattern and season. A Remove background button, per item or in bulk, cuts out the garment; upload does not do it. It suggests outfits for the day's weather and an occasion. It runs the unmodified Wardrowbe images, signs people in through Authentik, and sends tagging and suggestions to claude-agent-restricted. Stack: `stacks/wardrobe`. Spec: `specs/013-wardrobe/`. Upstream: [Anyesh/wardrowbe](https://github.com/Anyesh/wardrowbe).

## Shape

```text
iPhone app ──PKCE, client wardrobe-mobile──┐        ┌─► Authentik (issuer mode global, Home Users + Home Server Admins)
browser ───NextAuth, client wardrobe───────┤        │
                                           ▼        │
Cloudflare ─► Traefik  "/"        ─► wardrobe-frontend :3000 (Turnstile)
                       "/api/v1/" ─► wardrobe-backend pod (Recreate)
                                       init: alembic upgrade head
                                       api :8000 · worker (arq:tagging) · image-worker (arq:images, rembg)
                                         │ Postgres wardrobe (pg-wardrobe, Tue 10:43)
                                         │ Redis db 6, ACL user wardrobe
                                         │ NFS /srv/nfs/wardrobe → /data/uploads
                                         └ AI: claude-agent-restricted:8080/v1, model sonnet
```

| Piece | Value |
|---|---|
| Images | `ghcr.io/anyesh/wardrowbe:<version>-backend` and `:<version>-frontend`, pinned by digest. A `renovate.json5` package rule groups both into one commit, so the two always run the same release |
| Namespace | `wardrobe`, tier `4-aux`, `restart-group = 3-nice-to-have` |
| Backend | Deployment `wardrobe-backend`, 1 replica, `Recreate`. Init container `alembic upgrade head`, then `api` (uvicorn :8000, 512Mi), `worker` (`arq app.workers.worker.WorkerSettings`, tagging and suggestions, 1Gi) and `image-worker` (`arq app.workers.image_worker.ImageWorkerSettings`, background removal with the u2net model baked into the image, 1Gi). All run as uid 1000 |
| Frontend | Deployment `wardrobe-frontend` (Next.js with next-auth, :3000, 256Mi) |
| Ingress | Two `ingress_factory` calls, both `auth = "app"` and proxied. `wardrobe`: `/` to the frontend, with Turnstile. `wardrobe-api`: `/api/v1/` to the backend, no Turnstile, no homepage tile. `/api/auth/` stays on the frontend, as upstream routes it. Both use the Middleware `wardrobe-rate-limit` (50 per second, burst 300, per client) instead of the default 10/50, because a grid loads one thumbnail per item at once. `TRUSTED_PROXY_COUNT = 2` (Cloudflare, then Traefik) |
| Database | `wardrobe` on the shared CNPG cluster (`stacks/dbaas` `app_databases`). Password from the Vault static role `pg-wardrobe`, rotated Tuesdays at 10:43 UTC; an ExternalSecret templates the `postgresql+asyncpg://` URL and Reloader restarts the pod |
| Redis | db 6 on the shared instance, as ACL user `wardrobe` (Vault `secret/redis/users#wardrobe`). Holds the arq queues `arq:tagging` and `arq:images` and caches |
| Files | NFS `/srv/nfs/wardrobe` (PV and PVC `wardrobe-uploads`, `nfs-pve`, 20Gi) at `/data/uploads` in all three backend containers: originals, cut-outs, thumbnails. The directory is owned by uid 1000 |
| Secrets | Vault `secret/generated/wardrobe/app`: `secret_key` (signs Wardrowbe's own JWTs) and `nextauth_secret`. Vault `secret/generated/wardrobe/oidc`: `client_secret` of the web client. Vault `secret/claude-agent-service#api_bearer_token`: the AI key, one key copied by an ExternalSecret |
| Monitoring | The cluster-wide alerts on pod readiness and on the 5xx ratio through Traefik; no Uptime Kuma monitor. `stacks/wardrobe/verify.sh` checks the rollout, `/api/v1/health/ready` and the issuer in `/api/v1/auth/config`. Wardrowbe has no metrics endpoint |

Probes: liveness `GET /api/v1/health`, readiness `GET /api/v1/health/ready` (runs `SELECT 1`). `/api/v1/health/ai` is not a probe: it calls `GET /v1/models`, which claude-agent-service does not serve, so it always reports the AI endpoint unhealthy. That check only logs and gates nothing.

## Sign-in and access

Two Authentik OAuth2 providers and applications live in `stacks/wardrobe/authentik.tf`:

| | Web | iPhone app |
|---|---|---|
| Client id and slug | `wardrobe` | `wardrobe-mobile` |
| Client type | confidential, secret from `secret/generated/wardrobe/oidc` | public, PKCE (S256) |
| Redirect URI | `/api/auth/callback/oidc` (next-auth) | `/api/v1/auth/mobile-callback`, which the backend forwards to `wardrowbe://auth/callback` |
| Access | bindings to `Home Server Admins` and `Home Users`, `policy_engine_mode = "any"` | same |

Wardrowbe has no group check: any valid token creates an account on the first sign-in. The Authentik bindings are the only gate, so an account outside both groups is refused at the authorize step and never gets a token. The iPhone app asks for the server address, then reads `GET /api/v1/auth/config` for the issuer and the mobile client id.

A household member who signs in gets a wardrobe of their own. To share a family view, Viktor gives them Wardrowbe's Family invite code; the email invite link needs SMTP, which is not set.

### Why `issuer_mode = "global"`

The backend checks every id token, web and mobile, against the `issuer` of one discovery document (`OIDC_ISSUER_URL = https://authentik.viktorbarzin.me/application/o/wardrobe/`), and accepts either client id as the audience. With Authentik's default per-provider issuer, the mobile token carries `iss = .../application/o/wardrobe-mobile/`, and every iPhone sign-in fails with `AUTH_TOKEN_INVALID`.

Global mode gives both providers the issuer `https://authentik.viktorbarzin.me/`, signed with the same key. Discovery stays at `/application/o/<slug>/`, and Wardrowbe reads discovery from `OIDC_ISSUER_URL`, never from the issuer, so nothing rewrites discovery. Wardrobe is the first stack in this repo with global mode. Check it with:

```sh
curl -s https://authentik.viktorbarzin.me/application/o/wardrobe/.well-known/openid-configuration | jq -r .issuer
# https://authentik.viktorbarzin.me/
```

## Why one backend pod

Upstream ships four Deployments and migrates by hand with `kubectl exec ... alembic upgrade head`, and its README requires that new code lands before the migration, so that old code never runs against a migrated schema. Here the API and both workers are containers of one `Recreate` pod, and the migration is its init container. Every rollout stops all old code, migrates, then starts the new code, with no manual step.

Separate Deployments would let an old worker keep running against the new schema during a rollout, and a migration Job would run while old pods still serve. The cost is that a worker change restarts the API, which is a few seconds of downtime for a household app.

## AI

| Variable | Value |
|---|---|
| `AI_BASE_URL` | `http://claude-agent-restricted.claude-agent.svc.cluster.local:8080/v1` |
| `AI_VISION_MODEL`, `AI_TEXT_MODEL` | `sonnet` |
| `AI_TIMEOUT` | `180` |
| `AI_TAGGING_CONCURRENCY` | `2` |

Wardrowbe sends OpenAI-style `POST /chat/completions` calls. Tagging one photo makes 2 calls: the tags, then a description. A suggestion is one text call with the owned items, the weather and the occasion. Measured on this path: 11.0 s median and 13.2 s p95 per tag call, 42.6 s for the first call after a cold start, 12.6 s per suggestion.

### Why claude-agent-restricted

A garment photo is untrusted input, and claude-agent-service runs each call through the Claude Code CLI with tools. The restricted pod holds no Vault token, git-crypt key, infra token or RBAC (`stacks/claude-agent-service/restricted.tf`), so a prompt hidden in a photo reaches nothing of value. The restricted pod checks `api_bearer_token`; the main pod would answer 401. Wardrobe is in the restricted pod's caller list.

### Cost

claude-agent-service has no per-caller `no_tools` default, and Wardrowbe sends a fixed request body, so every call takes the default path at about $0.05 (measured $0.047) on the agent pool's seat. A tagged item is 2 calls, about $0.10; a suggestion is one call. Viktor accepted this cost. A failed call is retried 3 times per arq try, with 3 tries, so one bad item costs at most 9 calls.

### Per-user AI endpoints: accepted behaviour

Wardrowbe's Settings page lets any signed-in user add AI endpoints of their own. The worker tries them before the default endpoint, and sends `AI_API_KEY`, the shared `api_bearer_token`, to every endpoint. A household member who adds an endpoint therefore sends that token to it. No setting turns this off.

Viktor accepted this on 2026-12-28. The token works only inside the cluster: claude-agent-service has no ingress. Upstream request: [Anyesh/wardrowbe#435](https://github.com/Anyesh/wardrowbe/issues/435). When an upstream release sends the server key only to the server's own endpoint, or lets the server turn off user endpoints, this note goes.

The homelab sets up no other AI provider. Wardrowbe always appends the configured endpoint as the last fallback, and that endpoint is claude-agent-restricted.

## Notifications

`NTFY_SERVER`, `NTFY_TOKEN` and every `SMTP_*` stay unset, so the app sends nothing by itself and suggestions appear only in the app. A user can still add an ntfy or Mattermost channel of their own in Settings; no setting turns that off.

## Tag failures

After the last arq try the worker sets the item to `status = error` with `ai_failed_at` and the reason. The item view shows the reason and offers a retry (`POST /api/v1/items/{id}/analyze`) after a 120 s cooldown. A failed suggestion returns an error to the page, which can ask again.

## Backups and recovery

| Data | Backup | Restore |
|---|---|---|
| Database `wardrobe` | nightly `pg_dump -Fc` to `/backup/per-db/wardrobe/` (14 days), and the `pg-cluster-v18` WAL archive (14 days of point-in-time restore) | `docs/runbooks/restore-postgresql.md` |
| Photos, `/srv/nfs/wardrobe` | nightly `nfs-mirror` to sda, then the Synology `pve-backup/` | copy the tree back, owned by uid 1000 |
| Redis db 6 | none: queues and caches only | after a loss, Wardrowbe's stale-processing sweep marks items whose job is gone as failed, and the user retries them |
| Accounts, items, outfits, settings | in the database | with the database |

The homelab creates no tables and sets no app state through the API; a restore of the database and the photo tree brings everything back.

Rebuild from nothing: create `/srv/nfs/wardrobe` owned by uid 1000 (`docs/runbooks/nfs-prerequisites.md`), apply `redis`, `dbaas`, then `vault` (its static role needs the database user that `dbaas` creates), then `wardrobe`, and run `stacks/wardrobe/verify.sh`.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| iPhone sign-in fails with `AUTH_TOKEN_INVALID` | a provider lost `issuer_mode = "global"`, or the two providers sign with different keys. Check the issuer with the `curl` above and plan `wardrobe` |
| Items stay in `processing` | the worker cannot reach claude-agent-restricted or Redis. `kubectl -n wardrobe logs deploy/wardrobe-backend -c worker`. Once the job is gone, the stale-processing sweep marks the item failed |
| Every AI call gets 401 | `api_bearer_token` rotated and the ExternalSecret has not refreshed (1h), or `AI_BASE_URL` points at the main pod |
| Every AI call gets 503 `queue full` | claude-agent-restricted has 100 calls queued; Wardrowbe retries, then marks the item failed |
| `/api/v1/health/ai` reports unhealthy | expected: claude-agent-service has no `GET /v1/models` |
| Client IPs in the api log are 10.x pod addresses | `TRUSTED_PROXY_COUNT` does not match the proxies in front |
| `wardrobe-backend` in `Init:CrashLoopBackOff` | the `migrate` init container failed: `kubectl -n wardrobe logs deploy/wardrobe-backend -c migrate`. `Can't locate revision identified by` means an older image met a database a newer release migrated; roll forward, or restore the database from the snapshot the Renovate rails took before the bump |

## Upgrades

Renovate opens one commit for both images. On rollout the init container runs the release's migrations, which are forward-only, so `verify.sh` must pass after every bump; going back to an older image needs the database restored from before the upgrade. `renovate/one-way.json` lists `ghcr.io/anyesh/wardrowbe`, so the Renovate rails keep a failed bump and page instead of reverting it, and `EXTRA_SNAPSHOTS` in `scripts/renovate-rails` dumps the `wardrobe` database (`dbaas/postgresql-backup` with `DUMP_DBS=wardrobe`) before each bump is applied. Read the upstream release notes for changes to the `OIDC_*` and `AI_*` variables.
