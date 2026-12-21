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
2. **Given** no **Saved page** exists for the URL, **When** the origin is unreachable (530, 521-523 or fetch fails), **Then** the visitor gets that site's outage page.
3. **Given** no **Saved page** exists, **When** the origin answers 502-504 and no **Maintenance window** is open, **Then** the origin's response passes through unchanged.
4. **Given** no **Saved page** exists, **When** the origin answers 502-504 during a **Maintenance window**, **Then** the visitor gets that site's outage page.

### User Story 2 - Signed-in pages stay private (Priority: P1)

A page behind Authentik forward auth shows one person's data. Its **Saved page** goes back only to the browser that loaded it.

**Why this priority**: A shared copy of a signed-in page would leak it to strangers.

**Independent Test**: Load a forward-auth page with one session cookie, then request it during a failure with a different cookie and with none.

**Acceptance Scenarios**:

1. **Given** a signed-in load on a forward-auth host, **When** the origin fails, **Then** the same `authentik_proxy_*` cookie value gets the copy and any other value or no cookie gets the outage page.
2. **Given** a request carries any cookie or an `Authorization` header on a host without forward auth, **When** the page loads, **Then** nothing is stored from it.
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

## Requirements *(mandatory)*

### Functional Requirements

- **coverage.measured-first**: The route set MUST be chosen by replaying 30 days of hourly Cloudflare traffic against it. The result MUST be recorded in `worker.tf`.
- **coverage.rule**: If the worst replayed day is under 70% of the 100k/day quota, every public ingress host MUST get a route. Otherwise the current allow-list plus every host that serves HTML pages MUST get one.
- **coverage.heavy-paths-bypass**: Sync, API and asset paths of covered hosts that carry heavy traffic MUST get routes with no script.
- **coverage.fail-open**: Every Worker route MUST fail open, and the CI apply of the `cloudflared` stack MUST run `scripts/cf-worker-routes-fail-open`.
- **save.html-only**: The Worker MUST store only responses to GET requests with `Accept` containing `text/html`, no `Range` and no WebSocket upgrade, with status 200, `Content-Type` `text/html` and a body under 10 MB.
- **save.no-cookies**: A stored copy MUST NOT carry `Set-Cookie`.
- **save.ttl**: A stored copy MUST expire after 30 days.
- **save.anonymous-shared**: On a host without forward auth, the Worker MUST store a copy only from a request with no `Cookie` and no `Authorization` header, keyed by URL.
- **save.forward-auth-keyed**: On a forward-auth host, the Worker MUST key each copy on a SHA-256 hash of the `authentik_proxy_*` cookie values, and MUST store nothing when that cookie is absent.
- **save.allowlist-never**: The Worker MUST NOT store a copy for a host with an IP-allowlist middleware.
- **save.host-classes**: Host classes (anonymous, forward auth, never) MUST be generated at apply time from the live ingresses. An unknown host MUST be treated as never.
- **serve.statuses**: A browsable request MUST get the matching **Saved page** when the origin fails to connect or answers 530, 521, 522, 523, 502, 503 or 504.
- **serve.outage-page**: With no **Saved page**, an unreachable origin MUST give the site's own outage page, named from its ingress homepage annotations, or the shared outage page when the site has none.
- **serve.5xx-passthrough**: With no **Saved page**, a 502-504 MUST pass through unchanged unless the maintenance marker in Workers KV is set. The Worker MUST read Workers KV only on that path.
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
