# Authentik Current State

> Snapshot of applications, groups, users, and flows. Use `authentik` skill for management tasks.

## Applications (14)
| Application | Provider Type | Auth Flow |
|-------------|--------------|-----------|
| Cloudflare Access | OAuth2/OIDC | implicit consent |
| Domain wide catch all | Proxy (forward auth) | implicit consent |
| TV (slug `tv`) | OAuth2/OIDC (confidential, TF: `stacks/tv/members.tf`) | implicit consent |
| Forgejo | OAuth2/OIDC | implicit consent |
| Grafana | OAuth2/OIDC | implicit consent |
| Headscale | OAuth2/OIDC | implicit consent |
| Immich | OAuth2/OIDC | implicit consent |
| Kubernetes | OAuth2/OIDC (public) | implicit consent |
| Kubernetes (agent sessions) | OAuth2/OIDC (public) | implicit consent |
| Kubernetes Dashboard | OAuth2/OIDC (confidential) | implicit consent |
| linkwarden | OAuth2/OIDC | implicit consent |
| Tasks | OAuth2/OIDC (confidential, TF: `stacks/tasks` via `modules/kubernetes/tanstack_app`) | implicit consent |
| Vault | OAuth2/OIDC | implicit consent |
| wrongmove | OAuth2/OIDC (public, provider pk 15, TF: `stacks/real-estate-crawler/authentik.tf`, adopted from the UI 2026-11-14) | implicit consent |

### Access bindings

Since 2026-10-16 `core_default_app_access` is off
(`stacks/authentik/system-settings.tf`, ADR-0001): an application with no
policy binding admits nobody. Before that it admitted any signed-in account.
Every application carries group bindings that decide who may open it. Audited
2026-10-16 (39 applications live, including the per-host `(forward auth)`
applications): all had at least one enabled binding, and all were gated by
group bindings except `Public`, which is bound to the allow-all policy
`public-allow-all` (`stacks/authentik/guest.tf`) because it is the anonymous
`auth = "public"` tier.

System settings (`flags`, token duration, avatars and the rest) are
Terraform-owned in `system-settings.tf`, every attribute set to its live
value, because the provider's full update resets anything left out to the
provider default.

| Where the binding is declared | Applications |
|---|---|
| `stacks/authentik/app-access-bindings.tf` | Kubernetes, Kubernetes Dashboard, Kubernetes (agent sessions), TripIt App, and since 2026-10-16 Cloudflare Access, Grafana, Headscale, wrongmove, Forgejo, plus the Home Server Admins bindings on Immich and linkwarden (these were UI-only until then) |
| `stacks/authentik/home-users.tf` | Home Users on Immich and linkwarden |
| `stacks/authentik/vault-authz-binding.tf` | Vault (Allow Login Users) |
| `stacks/authentik/catchall-access-binding.tf` | Domain wide catch all |
| `stacks/authentik/forward-auth-apps.tf` | every `(forward auth)` application |
| `stacks/authentik/postgres-ldap.tf`, `rac.tf` | Postgres LDAP, Remote Access |
| `stacks/tv/members.tf` | TV (slug `tv`) |
| `modules/kubernetes/tanstack_app/authentik.tf` (from `stacks/tasks`) | Tasks (Tasks Users, Tasks Admins, Home Server Admins) |
| `stacks/authentik/guest.tf` | Public (allow-all policy `public-allow-all`) |

`stacks/authentik/app-access-guard.tf` reads every application and binding
from the API and fails the authentik plan or apply when an application has no
enabled group or user binding, or uses policy_engine_mode `any` with a policy
or negated binding beside its groups. The daily drift-detection plan runs it
too, which is how an application created in the UI or in another stack is
noticed. Exceptions are listed with a reason in `local.app_access_exempt`
(today only `public`).

The API returns at most 100 rows per page whatever `page_size` asks for, so
the guard reads pages 1 to 5 of each listing (`local.authentik_list_pages`,
room for 500 applications and 500 bindings; 38 and 94 on 2026-10-16). It
fails with "incomplete listing" when a listing holds more rows than those
pages, which is the signal to add pages.

> **2026-06-10 — every provider now uses implicit consent.** Cloudflare
> Access (pk 9), Forgejo (20), Immich (1), Headscale (13), linkwarden (8)
> and Vault (53) were switched from
> `default-provider-authorization-explicit-consent` via the API (these
> providers are UI-managed, not in TF). All are first-party apps; the
> expiring consent screen (re-shown every 4 weeks per app) only slowed
> first-time signin.

> **Kubernetes** (public client `kubernetes`, UI-created Feb 2026): what every
> user's kubelogin kubeconfig authenticates with
> (`scripts/t3-provision-users.sh`). **TF-managed since 2026-12-21**
> (`stacks/rbac/authentik-kubernetes.tf`). It has the `offline_access` scope and
> every provisioned kubeconfig requests it, so kubelogin renews with a 30-day
> refresh token that rotates on each use.
>
> **Kubernetes (agent sessions)** (public client `kubernetes-agent`, TF-managed in
> the same file, 2026-09-01): the separate identity for agent contexts, design
> step 4. The apiserver maps its claims under the `agent:` prefix, so an agent
> reaches the API as `agent:<email>` in `agent:kubernetes-*` groups and matches
> only the `agent:*` RBAC bindings. **The apiserver does not trust this issuer
> yet** — that is `agent_oidc_enabled` in `stacks/rbac/modules/rbac/apiserver-oidc.tf`,
> default false, performed per `docs/runbooks/apiserver-oidc-agent-identity.md`.
>
> **Kubernetes Dashboard** (TF-managed in `stacks/k8s-dashboard/authentik.tf`):
> confidential client `k8s-dashboard`, built for seamless dashboard SSO via
> oauth2-proxy. The **"apiserver rejects all OIDC tokens"** note here was true when
> written and is no longer: verified 2026-09-01, the apiserver carries
> `--authentication-config` with BOTH the `kubernetes` and `k8s-dashboard`
> issuers, rendered by Terraform and byte-identical to the node (sha256
> `bdefc260…97e16`, cross-checked against the apiserver's own
> `apiserver_authentication_config_controller_last_config_info` metric). Whether
> oauth2-proxy itself is wired up was not re-checked. Separately, there were zero
> OIDC-authenticated audit events in the 24 h to 2026-09-01, so the path is
> configured and unused.
>
> **admin-services-restriction** policy (TF-managed in
> `stacks/authentik/admin-services-restriction.tf`): since infra#84 / ADR-0023
> (2026-07-26) this is a **generated default-deny host→groups table**, no longer a
> hardcoded admin-host list. It reads every forward-auth ingress's
> `authentik.viktorbarzin.me/allowed-groups` annotation (declared via
> `ingress_factory allowed_groups`, default `["Home Server Admins"]`) and grants iff
> the user is in one of that host's groups; unlisted host / no match → **denied**. A
> **break-glass bypass** admits `authentik Admins` / `Home Server Admins` before the
> table (owner can't lock out). Non-default rows: `proxy`→Proxy Users, `k8s`→
> kubernetes-* groups, `t3`→T3 Users, `chrome`/`chrome-fleet`→Chrome Users,
> `postiz`→Postiz Users. Design:
> `docs/plans/2026-07-26-authentik-forward-auth-group-authorization-design.md`.

## Groups (18)
| Group | Parent | Superuser | Purpose |
|-------|--------|-----------|---------|
| Allow Login Users | -- | No | Parent group for login-permitted users |
| authentik Admins | -- | Yes | Full admin access |
| Headscale Users | Allow Login Users | No | VPN access |
| Home Server Admins | Allow Login Users | No | Server admin access |
| Wrongmove Users | -- | No | Wrongmove members (stacks/real-estate-crawler; parent dropped at the Wrongmove cutover) |
| Wrongmove Admins | -- | No | Approve Wrongmove sign-up requests in the app |
| Wrongmove Agents | -- | No | Wrongmove service accounts for e2e and persona runs |
| kubernetes-admins | -- | No | K8s cluster-admin RBAC (group-keyed binding `oidc-group-kubernetes-admins` since 2026-09-01) |
| kubernetes-power-users | -- | No | K8s power-user RBAC (read-only per ADR-0005) |
| kubernetes-namespace-owners | -- | No | K8s namespace-owner RBAC |
| Task Submitters | -- | No | Task submission access |
| Proxy Users | -- | No | `proxy.viktorbarzin.me` remote browser ONLY (parentless — confined; ADR-0023) |
| T3 Users | -- | No | `t3.viktorbarzin.me` (T3 Code over terminal-lobby sessions) and devvm Workstation access; synced into `roster.yaml` by `t3-membership-sync` |
| TripIt Users | -- | No | TripIt app (OIDC binding, infra#82) |
| Postiz Users | -- | No | `postiz.viktorbarzin.me` |
| Stremio Users | -- | No | `stremio.viktorbarzin.me` web app and streaming server (`stacks/authentik/stremio-users.tf`: Viktor, emo, Anca; TF-authoritative) |
| Chrome Users | -- | No | `chrome`/`chrome-fleet` shared browser (ADR-0023; deliberately tighter than admin) |
| Forgejo Users | -- | No | Forgejo (OIDC binding) |
| TV Users | -- | No | tv households let in from an Access request (tv ADR-0042; the group was F1 Users before the 2026-11-01 rename): `modules/authentik/app_signup` in request mode from `stacks/tv/members.tf`; bound on TV (slug tv) beside Home Users and Home Server Admins; TF declares the group, the app's approver token (`svc-tv-approver`) adds members |
| tv membership readers | -- | No | holds svc-tv only; role `tv membership reader` = view_user + view_group |
| tasks membership readers | -- | No | holds svc-tasks-reader only; role `tasks membership reader` = view_user + view_group on Tasks Users only (`modules/kubernetes/tanstack_app/authentik.tf`, called from `stacks/tasks`); its token is Secret `tasks-authentik-reader` |
| -- | -- | -- | Cloud's reconciler holds no Authentik account (M2 contract, Addendum v2). Private Apps sign in through application `cloud-apps` (`stacks/authentik/cloud-apps.tf`): confidential OAuth2 client `cloud-apps`, regex redirect URI `^https://[a-z][a-z0-9-]{0,29}[a-z0-9]\.viktorbarzin\.me/oauth2/callback$`, RS256, bound to expression policy `cloud-apps-active-users` (active accounts whose email is vouched for: a social source enrolled it, passkey signup path `users/email-verified`, direct membership of group `Cloud Email Vouched` (an Operator's vouch through `cloud users add`, added by `cloud-inviter`), or admin attribute `cloud_apps_email_vouched`; never `guest`, service accounts or `proxy_only` accounts), listed in `app_access_exempt`. Each App's oauth2-proxy admits only its email allowlist. Client id and secret in Vault `secret/cloud/system`. Cloud's own providers `cloud` and `cloud-cli` (`stacks/cloud`) send scope mapping `cloud: email (verified when vouched for)` instead of the managed `scope-email`: `email_verified` is true only for accounts that policy admits |
| Public Guests | -- | No | anonymous `public` outpost auto-bind (`guest`) |

## Users (8 real)
| Username | Name | Type | Groups |
|----------|------|------|--------|
| akadmin | authentik Default Admin | internal | authentik Admins, Home Server Admins, Headscale Users |
| vbarzin@gmail.com | Viktor Barzin | internal | authentik Admins, Home Server Admins, Wrongmove Users, Headscale Users |
| emil.barzin@gmail.com | Emil Barzin | internal | Home Server Admins, Headscale Users |
| ancaelena98@gmail.com | Anca Milea | external | Wrongmove Users, Headscale Users |
| vabbit81@gmail.com | GHEORGHE Milea | external | Headscale Users, kubernetes-namespace-owners, sops-vabbit81 |
| valentinakolevabarzina@gmail.com | Valentina | internal | Headscale Users |
| anca.r.cristian10@gmail.com | -- | internal | Wrongmove Users |
| kadir.tugan@gmail.com | Kadir | internal | Wrongmove Users |

## Login Sources
- **Google** (OAuth) -- user matching by identifier. **Enrollment flow = `google-proxy-enrollment`** (TF: `stacks/authentik/google-social-signup.tf`), NOT `invitation-enrollment`. Invite-gated proxy self-signup: a `capture-proxy-invite` policy on the invite landing stashes "valid proxy invite seen" in the session-keyed Postgres cache (`proxy_invite_ok:<session_key>`, the only thing that survives the Google OAuth round-trip — the flow plan / itoken do not); `validate-proxy-invite` on the enrollment write-stage DENIES unless that flag is set, else stamps `attributes.proxy_only=true` + a username (from the Google email) and posts to Slack `#alerts` synchronously. A direct hit on `/source/oauth/login/google/` with no invite is denied. WHY this exists: an Authentik invitation can't ride through the source OAuth redirect, so the original invite-gated social signup never worked (memory #10194 residual). The source→flow linkage is set at runtime (source is not TF-managed).
- **GitHub** (OAuth) -- user matching by email_link
- **Facebook** (OAuth) -- user matching by email_link
- Current shape (2026-10-16): all three sources enrol through `social-signup` (invite-code prompt, write, login, passkey; `stacks/authentik/invite-flow.tf`, `google-social-signup.tf`). People arriving from an app registered with `modules/authentik/app_signup` skip the invite prompt and get a Turnstile captcha instead (`stacks/authentik/app-signup.tf`). Since 2026-11-29 such an app can also send people to `sign-in-with-{google,github,facebook}` (one-source flows that sign the browser out first) or to `signup-passkey?next=` (email + passkey, no invite code); see docs/architecture/authentication.md, "An app's own choice page". The two bullets above and below describe earlier designs.
- GitHub/Facebook still use `invitation-enrollment` as enrollment flow (new users require invitation) — and are subject to the SAME broken-invite-through-OAuth limitation as Google was; only Google has the session-cache bridge so far.

## Authorization Flows
- **Explicit consent** (`default-provider-authorization-explicit-consent`): Shows consent screen — no provider uses it since 2026-06-10
- **Implicit consent** (`default-provider-authorization-implicit-consent`): Auto-redirects — used by ALL providers

## Authentication Flow (single-screen login, 2026-06-10)

`default-authentication-flow` bindings: identification (order 10) →
mfa-validation (order 30) → user-login (order 100). The identification
stage (`default-authentication-identification`, pk
`32aca5ab-106e-43f4-a4cc-4513d80e57f3`) has `password_stage` set to
`default-authentication-password`, so username + password render on ONE
screen (one round trip instead of two). The previously separate
password-stage binding at order 20 (pk `0fc677db-a23f-4ee7-8648-da342e14573b`)
was DELETED via the API — authentik requires removing it when the
identification stage embeds the password field. `password_stage` is pinned in
Terraform (`authentik_stage_identification.default_identification` in
`stacks/authentik/authentik_provider.tf`); all other stage fields stay
UI-managed via `ignore_changes`. Social-login buttons remain on the same
screen and bypass the password field, so Google/GitHub/Facebook users are
unaffected. If a future authentik upgrade/blueprint re-adds the order-20
binding, users would briefly see a second password prompt — delete the
binding again.

## Invitation Enrollment Flow
Slug: `invitation-enrollment` | PK: `7d667321-2b02-4e16-8161-148078a8dac1`

New users can only sign up via invitation link. Admins generate single-use invite links.

### Stages (in order)
| Order | Stage | Type | Purpose |
|-------|-------|------|---------|
| 10 | invitation-validation | Invitation | Validates `?itoken=` parameter, blocks without valid token |
| 11 | deny-cloud-guest-invite | Deny | Included only for an invitation made by `cloud-inviter` (Terraform, `stacks/authentik/cloud-inviter.tf`) |
| 20 | enrollment-identification | Identification | Shows social login (Google/GitHub/Facebook) + passkey |
| 30 | enrollment-prompt | Prompt | Collects name and email (pre-filled from social login) |
| 40 | enrollment-user-write | User Write | Creates user in `Allow Login Users` group |
| 50 | enrollment-login | User Login | Auto-login after signup (policy: `invitation-group-assignment` adds user to target group from invitation `fixed_data.group`) |

### Invitation Management
Script: `.claude/scripts/authentik-invite.sh`

```bash
# Create invitation (single-use, no expiry)
./authentik-invite.sh create "Headscale Users"

# Create invitation with expiry
./authentik-invite.sh create "Wrongmove Users" --days 7

# Add user to group after enrollment
./authentik-invite.sh assign <username> "Headscale Users"

# List pending invitations
./authentik-invite.sh list
```

Invited users sign up via social login (Google/GitHub/Facebook) or passkey. No username/password enrollment.
The target group (e.g. "Headscale Users") is auto-assigned on enrollment via the `invitation-group-assignment` expression policy. The `assign` command is available for manual post-enrollment group changes.

## Cleanup Log (2026-03-13)
### Deleted Flows
- `enrollment-inviation` (typo) -- previous invitation attempt
- `headscale-authentication` -- not used by any provider
- `headscale-authorization` -- not used by any provider
- `default-enrollment-flow` -- password-based, unused
- `oauth-enrollment` -- replaced by invitation-enrollment

### Deleted Stages
- `enrollment-invitation`, `enrollment-invitation-write` (from old invitation flow)
- `invitation` (unbound)
- `default-enrollment-prompt-first`, `default-enrollment-prompt-second` (from default enrollment)
- `default-enrollment-user-write`, `default-enrollment-email-verification`, `default-enrollment-user-login`

### Deleted Groups
- `authentik Read-only` -- 0 users, unused role

### Deleted Policies
- `map github username to email` -- unbound
- `Map Google Attributes` -- unbound

### Deleted Roles
- `authentik Read-only` -- no group assignment

## Policy Fix (2026-04-06)
### Unbound brute-force-protection Policy
The `brute-force-protection` ReputationPolicy (PK: `ac98cb11-31d3-46ab-8883-bf51e6b09a60`, `check_username=True`, `check_ip=True`, `threshold=-5`) was bound to 3 authentication flows, causing "Flow does not apply to current user" for all unauthenticated users (no username to evaluate → failure_result=false → flow denied).

Removed bindings from:
- `default-authentication-flow` (PK: `34618cf3`) — username/password login
- `webauthn` (PK: `0b60c2a5`) — passkey login
- `default-source-authentication` (PK: via policybindingmodel `1a779f24`) — Google/GitHub/Facebook OAuth

Policy still exists with 0 bindings. If brute-force protection is needed, bind to the **password stage** (not the flow level).

## Session Duration (2026-05-01)

Pinned via Terraform in `stacks/authentik/`:

| Knob | Value | Surface | Effect |
|------|-------|---------|--------|
| `UserLoginStage.session_duration` on `default-authentication-login` | `weeks=4` | `authentik_stage_user_login.default_login` in `authentik_provider.tf` | Authenticated users stay logged in 4 weeks across browser restarts. No sliding refresh — resets on each login. Used by password login (`default-authentication-flow`) AND passkey login (`webauthn` flow — both terminate on this stage). |
| `UserLoginStage.session_duration` on `default-source-authentication-login` | `weeks=4` | `authentik_stage_user_login.default_source_login` in `authentik_provider.tf` (imported 2026-06-20, id `4c6977d2-…`) | **Social logins** (Google/GitHub/Facebook, via `default-source-authentication-flow`). Was the provider default `seconds=0`, which fell back to `UNAUTHENTICATED_AGE=hours=2` — so social logins expired every **2h** while password/passkey lasted 4 weeks. Pinned `weeks=4` on 2026-06-20 to make all login paths consistent. (Surfaced when the 2026-06-18 passkey wipe forced fallback to Google login → "re-login multiple times daily".) |
| `ProxyProvider.access_token_validity` on `Provider for Domain wide catch all` | `weeks=4` | `authentik_provider_proxy.catchall.access_token_validity` in `authentik_provider.tf` | Cookie `Max-Age` on `authentik_proxy_*` and `expires` on rows in `authentik_providers_proxy_proxysession`. Bumped 2026-05-10 from `hours=168`. **Bumping requires restarting whatever hosts the outpost** — the session store binds the value once at outpost startup and the 5-min provider refresh logs `"reusing existing session store"` rather than rebuilding. Since 2026-09-19 that is `kubectl rollout restart deploy/goauthentik-server`, not the standalone outpost Deployment, which no longer exists. |
| `AUTHENTIK_SESSIONS__UNAUTHENTICATED_AGE` (server + worker) | `hours=2` | `server.env` + `worker.env` in `modules/authentik/values.yaml` | Anonymous Django sessions (bots, healthcheckers, partial flows) are reaped within 2h instead of the 1d default. |

Notes:
- There is **no** `Brand.session_duration`; `UserLoginStage` is the only correct lever for authenticated session lifetime.
- Embedded outpost session storage: PostgreSQL table `authentik_providers_proxy_proxysession` in authentik 2025.10+ (PR #16628), but **only when `IsEmbedded()` returns true** (i.e. `Outpost.managed == "goauthentik.io/outposts/embedded"`). Our outpost record had `managed=null` until 2026-05-10, which silently kept it on the gorilla `FilesystemStore` at `/dev/shm` (TMPDIR) and re-exposed the 2026-04-18 mismatched-session-ID class on every pod restart. Fix landed 2026-05-10: see `authentik_outpost.embedded` in `authentik_provider.tf` and post-mortem `2026-04-18-authentik-outpost-shm-full.md`.
- **The outpost has run INLINE in the goauthentik-server pods since 2026-09-19** (bead code-osvg), so it has no Deployment, no pods and no images of its own. What made the old standalone arrangement awkward is upstream's design rather than a defect: `src/outpost/event.rs:186` says an embedded outpost reaches the core over a unix socket that only exists when the binary is built with the core feature, which is why `proxy:2026.2.6` was the newest image that ever worked standalone.
- Consequently `kubernetes_json_patches` on the outpost record does nothing. `DeploymentReconciler.noop` returns `self.is_embedded`, so authentik never writes that Deployment and never applies a patch to it. The patches that used to live there (dshm volume, resources, a `component=server` pod label, five `AUTHENTIK_POSTGRESQL__*` env vars, a readinessProbe) were removed on 2026-09-19 once that was understood.
- The Service `ak-outpost-authentik-embedded-outpost` is Terraform-owned (`modules/authentik/outpost-service.tf`) with a pinned `cluster_ip`, selecting `app.kubernetes.io/{name=authentik,component=server}`. `"service"` and `"ingress"` are both in `kubernetes_disabled_components`: the Service reconciler patches with a whole-object merge, which merges its 2-key reference selector over our 5-key live one into a 6-key selector matching zero pods, and the Ingress reconciler used to write a second Ingress for the same host and path that Traefik also picked up, so a middleware on ours fired only on some requests.
- Earlier versions of this file described a goauthentik 2026.2.2 bug at `internal/outpost/controllers/k8s/service.py:52` setting the selector to the server pods. That selector is now the correct one, because the server pods are where the outpost lives.
- `ProxyProvider.remember_me_offset` stays UI-managed via `ignore_changes`.
- The Authentik provider's resource schema does **not** expose the `Outpost.managed` field. We rely on TF's "write only fields it knows about" semantic: the server-set `goauthentik.io/outposts/embedded` value is preserved across applies because Terraform never writes `managed`. Don't change the resource provider schema expectations without verifying this assumption holds.

## WebAuthn / Passkeys (2026-06-20)

- **Passkey devices live in the DB, NOT Terraform** (`WebAuthnDevice` model). They are user-owned; no TF resource or blueprint manages them. Re-enroll via the user settings UI (Authentik → Settings → MFA Devices → register a security key / passkey).
- **2026-06-18 wipe (root cause of the "WebAuthn broke" incident):** all 6 of Viktor's passkeys were deleted (`WebAuthnDevice.objects.count()` → 0) at 19:27 by an **ad-hoc tripit passkey E2E test** run from the devvm (`python-httpx/0.28.1`, as `akadmin`). The test cleanup did `GET /core/users/?search={demo}` (a **fuzzy** search) then `DELETE /api/v3/authenticators/admin/webauthn/{pk}/` for each device of `users[0]` — but `users[0]` resolved to the **real** account, not the intended demo user. **Lesson:** any future passkey-test cleanup MUST exact-match the demo user (`username == demo`), never `users[0]` of a fuzzy `?search=`. It was a one-off ad-hoc script (no committed/scheduled copy), so nothing auto-re-deletes — re-enrollment is safe.
- **Passkey login path itself is intact:** the identification stage's `passwordless_flow` → `webauthn` flow (UI-managed, in `ignore_changes`); the break was purely the missing device records.
- **Provider-schema gotcha:** the pinned authentik TF provider's `authentik_stage_identification` resource exposes **no** `webauthn_stage` or `enable_remember_me` attribute (they exist on the app *model*, not in the provider schema). Do NOT add them to `ignore_changes` — `tg plan` errors `Unsupported attribute`. They are purely UI/app-managed. (Commit `4e882989` removed them for exactly this reason; re-adding breaks every apply.)
- ALL tuned env vars are injected via `server.env` / `worker.env` (not the `authentik.*` values block) because we set `authentik.existingSecret.secretName: goauthentik`, which makes the chart skip rendering its own `AUTHENTIK_*` Secret. The `authentik.*` value block is therefore inert in this stack — anything new under `authentik.*` must use the `*.env` arrays instead. Live base values come from the `goauthentik` Secret, which chart 2025.10.3 created before `existingSecret` was introduced; since 2026-12-06 Terraform owns it (`kubernetes_secret.goauthentik` in `modules/authentik/main.tf`), with `AUTHENTIK_SECRET_KEY` and `AUTHENTIK_POSTGRESQL__PASSWORD` from Vault `secret/platform` (`authentik_secret_key`, `authentik_postgres_password`). Server and worker read it only at start: after a change, delete their pods. A new secret key signs out every session. A new DB password needs `ALTER ROLE authentik` on the CNPG primary first, and the authentik stack plan needs the Authentik API, so while Authentik is down apply with `-target` on `kubernetes_secret.goauthentik` and the pgbouncer config map, Secret and Deployment. **2026-06-10:** the previously-inert tuning (`AUTHENTIK_WEB__WORKERS=3`, `AUTHENTIK_WEB__THREADS=4`, `AUTHENTIK_CACHE__TIMEOUT_FLOWS=1800`, `AUTHENTIK_CACHE__TIMEOUT_POLICIES=900`, `AUTHENTIK_POSTGRESQL__CONN_MAX_AGE=60`, `AUTHENTIK_POSTGRESQL__CONN_HEALTH_CHECKS=true`, worker `AUTHENTIK_WORKER__THREADS=4`) was moved into the env arrays and is now actually live — before that, pods silently ran defaults (2 gunicorn workers, 300s caches, no persistent DB conns).
- **Outpost (2026-06-10):** `log_level=info` (was `trace` — per-request overhead on the forward-auth hot path) and `kubernetes_replicas=2` (was 1 — single-pod hot path; safe since proxy sessions live in Postgres). Both in `authentik_outpost.embedded` config.
- **Image tag comes from the chart (2026-09-18 onward):** `values.yaml` sets no image override, so the `helm_release` chart version in `modules/authentik/main.tf` is the single place the authentik version lives. From June to 2026-09-18 the tag was pinned in `global.image.tag`, because Keel moved the image between chart releases while helm derived the tag from the chart appVersion, and an apply with the two out of step downgraded live pods (the 2026-06-10 boot storm + shared-PG failover; see `docs/post-mortems/2026-06-10-authentik-downgrade-boot-storm.md`). Keel is retired (Keel cutover B15, 2026-10-11); Renovate proposes chart bumps one minor line at a time through the CI rails. Before touching this chart, still check that the live image tag equals the chart appVersion.
- **Liveness budget (2026-06-10):** `server.livenessProbe` = 6×10s, 5s timeout (chart default 3×10s/3s kill-loops pods that queue on the DB migration advisory lock during rolling restarts).
- **PgBouncer (2026-06-10):** `idle_transaction_timeout=300` reaps ghost `idle in transaction` sessions (a killed pod mid-migration otherwise holds the migration advisory lock forever, serializing all boots); the deployment carries a config-checksum annotation so ini changes roll the pods. **Since 2026-12-28 PgBouncer runs in transaction mode** (`server_idle_timeout=60`), and server and worker send LISTEN, advisory locks and the migration lock over the direct path (`AUTHENTIK_POSTGRESQL__DIRECT__HOST`/`PORT` = `var.postgresql_host`:5432, `DISABLE_SERVER_SIDE_CURSORS=true`); `docs/architecture/authentication.md`, "Database path". `AUTHENTIK_POSTGRESQL__CONN_MAX_AGE` stays unset (0), as Authentik documents for a transaction pool.
- **Static assets (2026-06-10):** a second `ingress_factory` (`module.ingress-static`, path `/static` on the authentik host) attaches the `authentik-static-cache-headers` middleware → `Cache-Control: public, max-age=31536000, immutable`. Authentik itself serves no max-age; assets are version-fingerprinted so immutable is safe. Mainly helps split-horizon internal users (no Cloudflare edge cache on the direct path).

## Upgrade Validation Checklist

Run after **any** of these:
- Authentik chart version bump in `stacks/authentik/modules/authentik/main.tf` (the `version = "..."` line on `helm_release.authentik`).
- `goauthentik/authentik` Terraform provider version bump.
- Outpost pod recreation (kured reboot, eviction, manual `rollout restart`, scheduler move).

The fragile surface is the `Outpost.managed` field, which relies on an assumption that can break across upgrades. The checklist exercises the same path the alerts watch, so it doubles as a smoke test for the alerts. Rewritten 2026-09-19: steps 1-4 used to drive `deploy/ak-outpost-authentik-embedded-outpost`, which no longer exists.

```bash
# 1. The Service routes to the goauthentik-server pods, which is where the
#    inline outpost lives. Empty endpoints => the auth-proxy fallback fires
#    and the whole estate gets Emergency Access basic-auth. Expected: THREE
#    pod IPs, all named goauthentik-server-*.
kubectl -n authentik get endpoints ak-outpost-authentik-embedded-outpost

# 2. Selector and ClusterIP. Expected exactly
#    {"app.kubernetes.io/component":"server","app.kubernetes.io/name":"authentik"}
#    and 10.101.169.236. The address is pinned in Terraform because nginx OSS
#    caches it for the life of the worker, so a change here means every
#    forward-auth host is one connect timeout from the basicAuth fallback.
kubectl -n authentik get svc ak-outpost-authentik-embedded-outpost \
  -o jsonpath='{.spec.clusterIP}{"  "}{.spec.selector}{"\n"}'

# 3. `Outpost.managed` survived the last apply. This is the fragile bit: the
#    Terraform provider does not expose the field, and we rely on TF only
#    writing fields it knows about. Expected exactly
#    'goauthentik.io/outposts/embedded' on the embedded record; None means
#    IsEmbedded() is false, the PostgreSQL session backend is not loaded, and
#    sessions have silently fallen back to the filesystem store.
#    (The old grep for '"Outpost mode"' / 'session backend' log lines does NOT
#    work here — those were emitted by the standalone Go outpost's own
#    container, and the inline outpost does not write them to the server log.)
kubectl -n authentik exec deploy/goauthentik-server -- ak shell -c "
from authentik.outposts.models import Outpost
for o in Outpost.objects.all():
    print(f'{o.name!r} managed={o.managed!r}')
"

# 4. Forward-auth answers on a server pod. Expected 302 — the correct answer
#    for a request carrying no session. 000/refused means nothing is
#    listening, 500 means the outpost is up but broken. Redirect-following is
#    disabled on purpose: urllib would otherwise chase the 302 to the login
#    page and report a misleading 200.
kubectl -n authentik exec deploy/goauthentik-server -- python3 -c "
import urllib.request as u
class NR(u.HTTPRedirectHandler):
    def redirect_request(self, *a, **k): return None
try:
    r = u.build_opener(NR).open(u.Request(
        'http://127.0.0.1:9000/outpost.goauthentik.io/auth/traefik',
        headers={'X-Forwarded-Host': 'grafana.viktorbarzin.me',
                 'X-Forwarded-Proto': 'https', 'X-Forwarded-Uri': '/'}), timeout=6)
    print(r.status)
except u.HTTPError as e:
    print(e.code)
"

# 5. Postgres session table is growing with traffic. Expected: rows with
#    `expires` ~28 days out (matches access_token_validity = weeks=4).
kubectl -n authentik exec deploy/goauthentik-server -- ak shell -c "
from django.db import connection; c = connection.cursor()
c.execute('SELECT COUNT(*), MAX(expires) FROM authentik_providers_proxy_proxysession')
print(c.fetchone())"

# 6. Edge auth flow: should be 302 → authentik. NOT 401 with WWW-Authenticate.
curl -sS -o /dev/null -D - 'https://terminal.viktorbarzin.me/' -H 'User-Agent: Mozilla/5.0' \
  | grep -iE '^HTTP|^location|x-auth-fallback|www-authenticate'

# 7. Terraform plan-to-zero on the whole authentik stack.
( cd stacks/authentik && /home/wizard/code/infra/scripts/tg plan ) | grep -E 'No changes|Plan:'
```

Steps 1, 3, 6 cover the failure modes the Prometheus alerts trigger on (`AuthentikForwardAuthFallbackActive`, `AuthentikOutpostForwardAuth400Spike`). Steps 4 and 5 cover the silent-regression case (filesystem fallback) where the alerts don't fire but the system loses its postgres-backed session persistence on the next pod restart.

If step 2 shows the controller restored `app.kubernetes.io/name=authentik`, watch goauthentik/authentik issue tracker for fixes around `internal/outpost/controllers/k8s/service.py:52` — the upstream patch might let us drop our `kubernetes_json_patches.service` workaround.
