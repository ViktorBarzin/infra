# Research: Error pages

## R1. Who swaps errors in the cluster

- **Decision**: a local Traefik plugin `error-page` (Yaegi, Go, beside `analytics-inject-plugin` in `stacks/traefik/modules/traefik/`), used as a `websecure` entrypoint middleware after `strip-client-identity` and before `compress`.
- **Rationale**: Traefik's `errors` middleware has no request condition, so it also swaps `fetch()` and API answers and drops their headers. That is why nine ingresses set `skip_error_pages` (swap.page-loads-only). A plugin sees the request and the response, so it swaps page loads only. `analytics-inject` already proves the shape: an entrypoint plugin that buffers chosen responses, with Go tests and the `scripts/yaegi-plugin-gate` check.
- **Placement**: after `crowdsec`, so a CrowdSec ban (403) never reaches the plugin; before `compress`, so the page it writes is compressed like any other. `origin-stamp` stays first, so swapped answers still carry `x-homelab-origin` (swap.keeps-status).
- **Alternatives**: keep tarampampam/error-pages with a custom `HTML_TEMPLATE` (still swaps API calls, keeps the nine opt-outs; rejected by Viktor, Q10); split each opted-out host into page and API routers (per-host work, easy to miss a path).

## R2. Which 403 is a network block

- **Decision**: the site list marks a host `network_only` when a router of the host uses an `ipAllowList` or `ipWhiteList` middleware. The plugin swaps a 403 only on those hosts (swap.statuses).
- **Rationale**: the plugin runs before the router's middlewares and cannot see which middleware answered. `host_classes.tf` already finds these hosts for the `never` class.
- **Known edge**: an app's own 403 on a home-only host gets the network-block page. Those apps are admin UIs reached only from home, where their own 403 is rare.
- **Alternatives**: match the body `Forbidden` (breaks if Traefik changes the text); a separate 403 middleware per host (per-host wiring again).

## R3. One site list, one owner

- **Decision**: `stacks/cloudflared` keeps computing the site list (`host_classes.tf`, renamed in its comments to the site list) and owns both consumers: the Worker script and the `error-page` Middleware in namespace `traefik`. The plugin code stays in `stacks/traefik`.
- **Rationale**: CI already re-applies `cloudflared` after any push that changes routing (`.woodpecker/default.yml`), so the Middleware's site names stay current with no new trigger. Computing the list in `traefik` too would add a `traefik` apply (Helm plus about 4 minutes of planning) to every routing push.
- **Guard**: the Middleware gets `lifecycle { prevent_destroy = true }`, because an entrypoint middleware that does not resolve invalidates every router on `websecure`.
- **Alternatives**: a shared module read by both stacks (two applies per routing push); a ConfigMap read at runtime (Yaegi plugins cannot read the Kubernetes API).

## R4. One template

- **Decision**: module `modules/error_page` holds `error_page.html` and `causes.json` (the words.per-cause table) and outputs both. The Worker (cloudflared), the plugin Middleware (cloudflared) and mx2's `/error.html` (backup-mx) read them from the module.
- **Rationale**: look.one-template; a text change is one edit. Placeholders are plain `{{name}}` tokens, HTML-escaped by each renderer, the form the Worker uses today.
- **mx2**: cloud-init runs once, so the new page reaches mx2 by the documented hand converge (`docs/runbooks/backup-mx.md`).

## R5. The Saved page notice

- **Decision**: the Worker stores the time with each copy (header `x-saved-at`, ISO 8601) and, when serving it, prepends the notice to `<body>` with `HTMLRewriter`. The notice is a closable card fixed to the bottom corner, so it never changes the page's layout; a bar fixed at the top cut its own text on phones and hid the bottom of app-style pages (Viktor's choice, 2026-12-27). A copy stored before the change has no time; its notice says "Saved copy." with the rest of the text.
- **Rationale**: `HTMLRewriter` streams, so it stays inside the 10 ms CPU limit, and it is on the Free plan. The time is shown in the visitor's own time zone by a small inline script, with the UTC time as text before it runs.

## R6. Unknown hosts

- **Decision**: the catch-all IngressRoute gets a second instance of the plugin in `unknown-host` mode, which answers 404 itself, and its service becomes `noop@internal`. `catchall-404-path` stays so `/healthz` on a dead host is still 404.
- **Rationale**: removes the last use of the tarampampam Deployment (swap.unknown-host).

## R7. Retiring the old swap without a 113-stack wave first

- **Decision**: in one push, the `error-pages` and `error-pages-403` Middlewares become empty `headers` middlewares (no effect), tarampampam is deleted, and the plugin covers every host. Later, in one push, `ingress_factory` drops the `error-pages` reference and the `skip_error_pages` variable with its nine uses. That fans out to about 113 stack applies, all annotation-only. The two Middlewares are deleted after `kubectl get ingress -A` shows no reference.
- **Rationale**: a Middleware name that no longer resolves breaks every router that names it, so the names stay until no ingress uses them.

## R8. Rollout

- **Decision**: the plugin has `includeHosts`; first `failover-canary` and `echo` (an opted-out host whose app answers any status asked for), then every host. Same three-apply order as `analytics-inject`: Middleware first, then the entrypoint reference, then widen.
