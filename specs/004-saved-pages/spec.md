# Feature Specification: Saved pages

**Feature Branch**: `wizard/planned-maintenance`

**Created**: 2026-12-21

**Status**: Approved

**Input**: User description: "No no, I want to be able to handle all pages if possible. Not just a handful few." Settled in the grilling session of 2026-12-19 to 2026-12-21 and in `docs/plans/2026-12-21-planned-maintenance-failover-design.md`, section 8. Decision record: ADR-0053.

Terms in bold are defined in `GLOSSARY.md`, under "Sites and backups".

## User Scenarios & Testing *(mandatory)*

### User Story 1 - A visitor sees the last good page during an outage (Priority: P1)

The R730 is off, planned or not. A visitor opens a page they or someone else loaded before. The outage Worker shows the **Saved page** instead of an error.

**Why this priority**: This is the only cover unplanned outages get.

**Independent Test**: Load a page on the canary host, then make its origin fail. The next load shows the **Saved page**.

**Acceptance Scenarios**:

1. **Given** an anonymous visitor loaded `https://<host>/x` while it was up, **When** the origin answers 530, 521, 522, 523, 502, 503 or 504 or cannot be reached, **Then** any browser gets the **Saved page** for `/x` with status 200 and header `x-failover: saved`.
2. **Given** no **Saved page** exists for the URL, **When** the origin is unreachable (530, 521-523, fetch fails, or a 502-504 without the `x-homelab-origin` header), **Then** the visitor gets that site's outage page.
3. **Given** no **Saved page** exists, **When** the cluster answers 502-504 and the answer reaches the Worker with `x-homelab-origin` (in practice a 503, such as Traefik's "no available server") and no **Maintenance window** is open, **Then** the response passes through unchanged.
4. **Given** no **Saved page** exists, **When** the cluster answers 502-504 during a **Maintenance window**, **Then** the visitor gets that site's outage page.
5. **Given** the cluster has lost its internet link and Cloudflare still holds the tunnel's connections, **When** Cloudflare answers 502 itself, **Then** the visitor gets the **Saved page** or the site's outage page, never Cloudflare's own error page.

### User Story 2 - Signed-in pages stay private (Priority: P1)

A page behind Authentik forward auth shows one person's data. Its **Saved page** goes back only to the browser that loaded it.

**Why this priority**: A shared copy of a signed-in page would leak it to strangers.

**Independent Test**: Load a forward-auth page with one session cookie, then request it during a failure with a different cookie and with none.

**Acceptance Scenarios**:

1. **Given** a signed-in load on a forward-auth host, **When** the origin fails, **Then** the same `authentik_proxy_*` cookie value gets the copy and any other value or no cookie gets the outage page.
2. **Given** a request carries an `Authorization` header, or a cookie outside the gate cookies, on a host without forward auth, **When** the page loads, **Then** nothing is stored from it.
3. **Given** a host has an IP-allowlist middleware, **When** any page loads, **Then** nothing is stored.

### User Story 3 - The Worker stays inside the free quota (Priority: P1)

Coverage grows only as far as the 100k/day free quota allows, measured first.

**Independent Test**: Compare the worst day of Worker invocations over 7 days after rollout with the quota.

**Acceptance Scenarios**:

1. **Given** the route set is about to change, **When** it is planned, **Then** 30 days of hourly traffic are replayed against it and the worst day is recorded in `worker.tf`.
2. **Given** the quota runs out, **When** a request arrives, **Then** it passes straight to the origin (fail open), never a 1027 error.

### Edge Cases

- A **Saved page** lives in one Cloudflare colo. A visitor routed to another colo may get the outage page instead.
- Cache API entries may be evicted before 30 days. The outage page is the fallback.
- A page that sets a cookie is stored without its `Set-Cookie`.
- HEAD requests are served from a **Saved page** but never stored.
- A host added after the last apply has no class in the Worker. It gets no **Saved pages** until the next apply of the `cloudflared` stack.
- Gate cookies do not make a request private. Cloudflare sets `__cf_bm`, `_cfuvid` and `cf_clearance`, and the Turnstile gate and Anubis set their pass cookies for the whole domain. Most returning visitors carry at least one, so a rule of "no cookie at all" would store almost nothing. These cookies do not change what the app renders. Any other cookie may hold an app session, so a page loaded with it may show one person's data.
- `authentik_proxy_*` is set for the whole domain (`cookie_domain = viktorbarzin.me`). A signed-in visitor sends it to hosts without forward auth too, so those loads are not stored.
- Cloud-owned hosts in `p-*` namespaces get no route. Cloud creates them at runtime with no push to this repo. A route for each would leave the `cloudflared` stack drifted after every new Cloud app, and the scope rule keeps Cloud's objects out of Terraform.
- `wrongmove.viktorbarzin.me` gets no route, by the earlier decision `edge.off-failover-worker` in the realestate-crawler spec 003: its launch traffic would spend the zone's shared quota. `worker_opt_out_hosts` in `worker.tf` holds such hosts with the reason.
- `xray-grpc` and `xray-ws` get no route. They carry VPN transports, not pages, and a Worker's `fetch()` may not carry gRPC trailers. They are in `worker_opt_out_hosts` too.
- The Turnstile gate answers its challenge with 403. A 403 is never stored, so a challenge page never becomes a **Saved page**.
- A scale-to-zero host answers with the Sablier waiting page while it starts. That page is `no-store`, so it is never kept as a **Saved page**.
- The canary serves one fixed page. A canary whose body came from the request, as the echo app's does, would let anyone plant HTML as the shared **Saved page** of a `viktorbarzin.me` host.
- From the devvm, `*.viktorbarzin.me` resolves to Traefik through the Internal view. A canary check from there must pin the Cloudflare edge address, found with `dig @1.1.1.1`, or it tests Traefik and not the Worker.

## Requirements *(mandatory)*

### Functional Requirements

- **coverage.measured-first**: The route set MUST be chosen by replaying 30 days of hourly Cloudflare traffic against it. The result MUST be recorded in `worker.tf`.
- **coverage.rule**: If the worst replayed day is under 70% of the 100k/day quota, every public ingress host MUST get a route. Otherwise the current allow-list plus every host that serves HTML pages MUST get one.
- **coverage.heavy-paths-bypass**: Sync, API and asset paths of covered hosts that carry heavy traffic MUST get routes with no script.
- **coverage.fail-open**: Every Worker route MUST fail open, and the CI apply of the `cloudflared` stack MUST run `scripts/cf-worker-routes-fail-open`.
- **save.html-only**: The Worker MUST store only responses to GET requests with `Accept` containing `text/html`, no `Range` and no WebSocket upgrade, with status 200, `Content-Type` `text/html` and a body under 10 MB.
- **save.no-cookies**: A stored copy MUST NOT carry `Set-Cookie`.
- **save.ttl**: A stored copy MUST expire after 30 days.
- **save.anonymous-shared**: On a host without forward auth, the Worker MUST store a copy only from an anonymous request, keyed by URL. A request is anonymous when it has no `Authorization` header and every cookie name it carries is a gate cookie: `tsgate`, `tsgate_fb`, `techaro.lol-anubis-auth`, `cf_clearance`, `__cf_bm` or `_cfuvid`. Any other cookie, `authentik_proxy_*` among them, means nothing is stored from that request.
- **save.forward-auth-keyed**: On a forward-auth host, the Worker MUST key each copy on a SHA-256 hash of the `authentik_proxy_*` cookie values, and MUST store nothing when that cookie is absent.
- **save.allowlist-never**: The Worker MUST NOT store a copy for a host with an IP-allowlist middleware.
- **save.host-classes**: Host classes (anonymous, forward auth, never) MUST be generated at apply time from the live ingresses. An unknown host MUST be treated as never.
- **serve.statuses**: A browsable request MUST get the matching **Saved page** when the origin fails to connect or answers 530, 521, 522, 523, 502, 503 or 504. The copy starts with the bar from spec 009 saved.bar.
- **serve.outage-page**: With no **Saved page**, an unreachable origin MUST give the site's own outage page, named from its ingress homepage annotations, or the shared outage page when the site has none. Its design and words are spec 009's.
- **serve.edge-5xx-unreachable**: A 502-504 without the `x-homelab-origin` header never reached the cluster (Cloudflare or cloudflared made it) and MUST count as an unreachable origin. Traefik's `websecure` entrypoint MUST add `x-homelab-origin` to every answer, its own 502-504 included. Cloudflare replaces an origin's 502 and 504 with its own page before the Worker sees them, without the origin's headers (measured 2026-12-27 on `failover-canary`), so an app's 502 or 504 also gets the outage page, which is what the visitor would otherwise see as Cloudflare's page. A cluster 503 keeps the header.
- **serve.5xx-passthrough**: With no **Saved page**, a 502-504 that carries `x-homelab-origin` MUST pass through unchanged unless the maintenance marker in Workers KV is set. The Worker MUST read Workers KV only on that path and on `https://test-failover.viktorbarzin.me/.well-known/maintenance-window`, which answers 200 while the marker is set, 404 when it is absent and 503 when it cannot be read (spec 005 ops.window-alert).
- **serve.machine-passthrough**: Requests that are not browsable MUST behave as today.

### Key Entities

- **Saved page**: URL, the key owner (shared or a cookie hash), body, `Content-Type`, the time it was stored.
- **Host class**: host, class (anonymous, forward auth, never), name and description for its outage page.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.quota-headroom**: For 7 days after rollout, no day uses more than 70% of the 100k Worker quota.
- **outcome.canary-proves-serve**: The canary host shows a **Saved page** after its origin starts failing.
- **outcome.no-private-leak**: A **Saved page** from a forward-auth host is never served to a request without the same cookie value.

## Assumptions

- Workers Free plan: Cache API on zone routes, 100k invocations a day, 10 ms CPU per request.
- tatkovagradina.com keeps its own Worker in Ivan's account, unchanged.
- Mail is covered by the backup MX on mx2.
