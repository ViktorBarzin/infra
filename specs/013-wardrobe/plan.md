# Implementation Plan: Wardrobe

**Branch**: `wizard/wardrobe` | **Date**: 2026-12-28 | **Spec**: [spec.md](spec.md)

## Summary

Viktor wants a digital wardrobe that tags clothes from photos and suggests outfits, on the iPhone and the web. A new stack `stacks/wardrobe` runs the unmodified Wardrowbe 1.16.0 images at wardrobe.viktorbarzin.me, signs in through Authentik for the household, and sends tagging and suggestions to claude-agent-restricted.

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

## Technical Context

**Language/Version**: OpenTofu HCL through `scripts/tg`; Bash for `verify.sh`

**Primary Dependencies**: Wardrowbe 1.16.0 (FastAPI, arq, rembg u2net; Next.js 14 with next-auth 4), Authentik Terraform provider, `ingress_factory`, `nfs_volume`, `modules/vault/generated_secret`, ESO

**Storage**: shared CNPG Postgres 18, database `wardrobe`; shared Redis db 6; NFS `/srv/nfs/wardrobe`; Vault `secret/generated/wardrobe/{app,oidc}`

**Testing**: `homelab tf plan wardrobe`, `stacks/wardrobe/verify.sh`, then [quickstart.md](quickstart.md) on the live site and the iPhone

**Target Platform**: Kubernetes, namespace `wardrobe`, tier `4-aux`, `restart-group = 3-nice-to-have`

**Project Type**: new infrastructure stack for a third-party app

**Performance Goals**: `outcome.add-item-under-30s`, `outcome.suggestion-under-30s` (bake-off: 11.0 s per tag call, 12.6 s per suggestion)

**Constraints**: unmodified upstream images; one AI provider (`ai.single-provider`); no push or email (`suggest.in-app-only`); about $0.05 per AI call

**Scale/Scope**: 1 to 4 household members, a few hundred items each

## Constitution Check

| Principle | Status |
|---|---|
| I. Declared state only | Pass. Every object is HCL; migrations run in an init container, not by `kubectl exec`. One host step outside Terraform: `/srv/nfs/wardrobe` is created owned by uid 1000, as `docs/runbooks/nfs-prerequisites.md` prescribes for every `nfs_volume`. |
| II. Public repo | Pass. Secrets are generated into Vault or read from Vault by ExternalSecrets. The web client secret stays in state as a Residual secret, registered in `docs/agents/residual-secrets.md`. Household members appear only as the existing `Home Users` group. |
| III. Docs move with the system | Pass. New `docs/architecture/wardrobe.md`; rows in the service catalog and residual-secrets; the Vault slot table, the restricted-pod caller list and the NFS known-consumers list. |
| IV. Test first | Exempt: OpenTofu and config. `verify.sh` and quickstart.md check the live result. |
| V. Budget outside calls | Pass. AI calls go to our in-cluster service but are metered: one quickstart run is about 40 calls, about $2. Wardrowbe retries a failed call up to 3 times per arq try, 3 tries, so one bad item costs at most 9 calls. Open-Meteo and Nominatim are free, keyless, and cached by Wardrowbe. |

## Project Structure

### Documentation (this feature)

```text
specs/013-wardrobe/
├── spec.md
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
├── contracts/
│   ├── oidc-clients.md
│   └── ai-endpoint.md
└── checklists/requirements.md
```

### Source Code (repository root)

```text
stacks/wardrobe/                              # new
├── terragrunt.hcl     # deps: platform, vault, external-secrets
├── main.tf            # namespace; ExternalSecrets (db, redis, AI key); generated_secret app; nfs_volume;
│                      # Deployments wardrobe-backend (init migrate + api, worker, image-worker) and
│                      # wardrobe-frontend; Services; ingress_factory "wardrobe" (/) and "wardrobe-api" (/api/v1/)
├── authentik.tf       # providers wardrobe + wardrobe-mobile (issuer_mode global), 2 applications,
│                      # 4 policy bindings, generated_secret oidc
└── verify.sh          # rollout ready, /api/v1/health/ready, /api/v1/auth/config issuer
stacks/dbaas/modules/dbaas/app_databases.tf   # wardrobe = {}
stacks/vault/app_db_roles.tf                  # wardrobe role, "43 10 * * TUE"
stacks/vault/main.tf                          # slot table: 10:43 pg-wardrobe
stacks/redis/modules/redis/acl_users.json     # "wardrobe": "~* &* +@all"
stacks/redis/modules/redis/main.tf            # redis_client_namespaces += "wardrobe" (db 6)
stacks/claude-agent-service/restricted.tf     # caller list += wardrobe
renovate.json5                                # group ghcr.io/anyesh/wardrowbe backend + frontend
docs/architecture/wardrobe.md                 # new
docs/agents/residual-secrets.md               # wardrobe row
docs/runbooks/nfs-prerequisites.md            # known consumers += wardrobe (uid 1000)
.claude/reference/service-catalog.md          # wardrobe row, Active Use
```

**Structure Decision**: one stack, shaped like `stacks/bambuddy` (FastAPI and asyncpg, NFS, Authentik OIDC, generated client secret). Apply order: `redis`, `dbaas`, `vault`, then `wardrobe`. `vault` must follow `dbaas`: the static role `pg-wardrobe` fails with a 500 until the database user exists.

## Complexity Tracking

| Deviation | Why needed | Simpler alternative rejected because |
|---|---|---|
| `issuer_mode = "global"` on both Authentik providers, the first in this repo | Wardrowbe checks web and mobile tokens against one issuer | Per-provider issuers make every iPhone sign-in fail with `AUTH_TOKEN_INVALID` |
| Three containers in one backend pod | Migrations must run after new code lands and before any old code reads the database | Separate Deployments let an old worker run against a migrated schema |
