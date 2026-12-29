# Feature Specification: Error pages

**Feature Branch**: `wizard/error-page-template`

**Created**: 2026-12-27

**Status**: Approved

**Input**: User description: "can we use the same template for errors everywhere?" Settled in the grilling session of 2026-12-27, after the OPNsense restart showed Cloudflare's own error page on tv and the screenshots of every failure case showed two unrelated designs.

Terms in bold are defined in `GLOSSARY.md`, under "Sites and backups". This spec decides how every **Error page** looks and which requests get one. Spec 004 still decides when the Cloudflare Worker serves an **Outage page** or a **Saved page** (serve.outage-page, serve.edge-5xx-unreachable).

## User Scenarios & Testing *(mandatory)*

### User Story 1 - A visitor whose page fails sees one clear page (Priority: P1)

A visitor opens a page on one of our sites and the app answers 500, 502, 503 or 504. The visitor sees an **Error page** in the shared design that names the site and says what went wrong in plain words, whether they came through Cloudflare or from home.

**Why this priority**: Today the same failure shows a random-theme page, Cloudflare's page, or the app's raw error, depending on the site and the path.

**Independent Test**: Make the canary host answer 500, 502, 503 and 504 on a page load, from home and through Cloudflare, and screenshot each page.

**Acceptance Scenarios**:

1. **Given** a visitor at home or on the VPN, **When** an app answers 500 to a page load, **Then** they get the **Error page** "<Site> hit an error" with status 500.
2. **Given** a visitor at home, **When** an app answers 503, **Then** they get "<Site> is busy or starting" with status 503 and an amber dot.
3. **Given** a visitor coming through Cloudflare, **When** an app answers 502 or 504 and no **Saved page** exists, **Then** they get the **Outage page** "<Site> can't be reached right now" (Cloudflare replaces an app's 502 and 504, spec 004).
4. **Given** any **Error page** for a 5xx, **When** status.viktorbarzin.me answers, **Then** the page lists each service and whether it is up.

---

### User Story 2 - An app's own code still sees its real errors (Priority: P1)

A site's own JavaScript calls its API, and the API answers an error. The call gets the app's real status, body and headers, so the app can show its own message or retry.

**Why this priority**: The current error swap replaces those answers too and drops their CORS headers, which is why nine ingresses turned it off and show raw errors to people.

**Independent Test**: On a host that turned the swap off today, send a cross-origin `fetch()` that gets a 502, then load a page on the same host that gets a 502.

**Acceptance Scenarios**:

1. **Given** an app API call (no page load), **When** the app answers 500, 502, 503 or 504, **Then** the caller gets the app's status, body and headers unchanged.
2. **Given** the same host, **When** a person loads a page that gets 500, 502, 503 or 504, **Then** they get the **Error page**.
3. **Given** a WebSocket upgrade or a POST, **When** the app answers 502, **Then** the answer is unchanged.

---

### User Story 3 - The Outage page matches and says only what is known (Priority: P1)

The cluster cannot be reached, or an app answers 502 or 504 through Cloudflare. An outside visitor sees the **Outage page** in the same design as every other **Error page**, naming the site, without claiming the whole homelab is down.

**Why this priority**: The Worker cannot tell one broken app from a cluster outage, so its words must hold for both.

**Independent Test**: Load `test-failover.viktorbarzin.me` and a named host whose origin answers 502 through Cloudflare.

**Acceptance Scenarios**:

1. **Given** the tunnel is down, **When** a visitor loads a page with no **Saved page**, **Then** they get "<Site> can't be reached right now" with status 503.
2. **Given** status.viktorbarzin.me on mx2, **When** its own copy of the page is opened, **Then** it shows the same design with the shared name.

---

### User Story 4 - A saved copy says that it is saved (Priority: P2)

A visitor opens a page during an outage and gets a **Saved page**. A small card in the bottom corner says when the copy was made and that the site cannot be reached. The visitor can close it.

**Why this priority**: Today a **Saved page** looks live, so a visitor clicks buttons that cannot work and does not know the site is down.

**Independent Test**: Prime the canary page, make its origin answer 502 through Cloudflare, and load it.

**Acceptance Scenarios**:

1. **Given** a **Saved page** stored at 14:02 on 26 Dec, **When** it is served, **Then** a closable card in the bottom corner says "Saved copy from 26 Dec, 14:02. <Site> can't be reached right now, so this page may be out of date and its buttons may not work." and the rest of the page is unchanged.

---

### User Story 5 - Wrong address and blocked network (Priority: P3)

A visitor types a host that does not exist, or opens a home-only site from outside. They get an **Error page** that says which, with no service list.

**Independent Test**: Load `foo.viktorbarzin.me` and a home-only host from outside the home networks.

**Acceptance Scenarios**:

1. **Given** an unrouted `*.viktorbarzin.me` host, **When** a page loads, **Then** the answer is 404 "No site at <host>" with "Check the address."
2. **Given** a host open only to the home networks, **When** a page loads from elsewhere, **Then** the answer is 403 "<Site> isn't available from your network" with "It opens only from home or over the VPN."
3. **Given** an app that answers its own 403 or 404, **When** a page loads, **Then** the app's own page is shown unchanged.

### Edge Cases

- A HEAD page load gets the **Error page** status and headers with no body.
- A host missing from the site list gets the shared name `viktorbarzin.me` and no description.
- If status.viktorbarzin.me does not answer, the service list stays hidden and the page is otherwise complete.
- A CrowdSec or bot-check 403 is not a network-block 403 and is left unchanged.
- Sablier's scale-to-zero waiting page is not an error and is left unchanged.
- Light and dark follow the browser setting.

## Requirements *(mandatory)*

### Functional Requirements

- **look.one-template**: Every **Error page** (cluster 5xx, network-block 403, unknown-host 404, the **Outage page** and mx2's copy) and the **Saved page** notice MUST come from one template in the repo.
- **look.code-and-time**: Every **Error page** MUST show its status code and the time it was made in small print.
- **words.per-cause**: The headline, body and dot colour MUST follow this table (`<Site>` is the site name):

  | Cause | Status | Headline | Body | Dot |
  |---|---|---|---|---|
  | Outage | 503 | `<Site>` can't be reached right now | Try again in a few minutes. Pages you opened before may still load from a saved copy. | red |
  | App error | 500 | `<Site>` hit an error | Something went wrong inside `<Site>` while loading this page. Try again in a minute. | red |
  | No answer | 502 | `<Site>` isn't answering | `<Site>` isn't responding right now. Try again in a few minutes. | red |
  | Busy | 503 | `<Site>` is busy or starting | `<Site>` can't take this request right now. Try again in a minute. | amber |
  | Timeout | 504 | `<Site>` took too long to answer | The page didn't load in time. Try again in a minute. | red |
  | Network block | 403 | `<Site>` isn't available from your network | It opens only from home or over the VPN. | grey |
  | Unknown host | 404 | No site at `<host>` | Check the address. | grey |

- **words.no-homelab-claim**: An **Error page** MUST NOT say that the homelab, the server or the cluster is down.
- **words.english**: **Error pages** MUST be in English only.
- **site.named**: An **Error page** MUST show the site's name and description from its ingress homepage annotations. The cluster and the Cloudflare Worker MUST use one site list built from the live ingresses.
- **site.fallback**: A host with no name MUST show the shared name `viktorbarzin.me` and no description. The unknown-host page MUST show the host as typed.
- **status.list-on-5xx**: The **Outage page** and every 500, 502, 503 and 504 **Error page** MUST show the live service list from status.viktorbarzin.me. 403 and 404 pages MUST NOT.
- **swap.page-loads-only**: The cluster MUST swap an error for an **Error page** only on a browser page load: GET or HEAD with `Sec-Fetch-Mode: navigate`, or with no `Sec-Fetch-Mode` and `Accept` naming `text/html`. Every other request MUST get the app's status, body and headers unchanged.
- **swap.statuses**: On a page load the cluster MUST swap every 500, 502, 503 and 504, and a 403 only when the home-network allow-list produced it. It MUST NOT swap an app's own 403, 404 or any other status.
- **swap.keeps-status**: A swapped answer MUST keep the original status code and carry `x-homelab-origin` (spec 004 serve.edge-5xx-unreachable).
- **swap.every-host**: The swap MUST cover every host on the websecure entrypoint and MUST NOT have a per-host switch to turn it off.
- **swap.unknown-host**: An unrouted `*.viktorbarzin.me` host MUST answer 404 with the unknown-host **Error page**.
- **saved.bar**: A served **Saved page** MUST show a closable card in a bottom corner that names the site and the time the copy was stored, in the shared design. The card floats over the page and MUST leave the page's own content and layout unchanged; until closed it may cover part of the page's bottom edge.
- **mx2.same-page**: The page mx2 serves at `/error.html` MUST be the **Outage page** with the shared name, from the same template.

### Key Entities

- **Error page**: cause, status code, site name and description, the time it was made, whether it shows the service list.
- **Site entry**: host, name, description; one list built from the live ingresses, shared by the cluster and the Worker.
- **Saved page notice**: site name, the time the **Saved page** was stored.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.one-design**: Screenshots of all nine cases (500, 502, 503, 504, 403, unknown host, **Outage page**, mx2's copy, the **Saved page** notice), from home and through Cloudflare where both apply, show the same design and the words in words.per-cause.
- **outcome.fetch-keeps-errors**: On each of the nine hosts that turned the swap off before, a cross-origin `fetch()` that gets 502 reads the app's own status, body and CORS headers.
- **outcome.no-regression**: Before and after rollout, the same 40 page loads across 20 hosts return the same status codes, and no healthy page changes.

## Assumptions

- Visitors at home or on the VPN reach the cluster directly (split-horizon DNS) and never see the **Outage page** for a single app; outside visitors go through Cloudflare.
- Cloudflare replaces an origin's 502 and 504 with its own page before the Worker sees them (measured 2026-12-27), so outside visitors get the **Outage page** for those.
- The live service list comes from the status page on mx2, which stays reachable when the homelab is not.
- tatkovagradina.com keeps its own outage page in Ivan's Cloudflare account, out of scope.
