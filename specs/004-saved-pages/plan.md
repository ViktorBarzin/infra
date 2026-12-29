# Implementation Plan: Saved pages

**Branch**: `wizard/planned-maintenance` | **Date**: 2026-12-21 | **Spec**: [spec.md](./spec.md)

## Summary

The `outage-failover` Worker keeps a **Saved page** of each HTML page load in the Cache API for 30 days and serves it when the origin fails (serve.statuses). Routes come from the live Ingresses and IngressRoutes, not a hand-kept allow-list (coverage.rule). Heavy sync, API and asset paths get routes with no script (coverage.heavy-paths-bypass). Each host gets a class at plan time: anonymous, forward auth or never (save.host-classes). With no copy, the visitor gets the site's own outage page. A 502-504 without the `x-homelab-origin` header that Traefik's `websecure` entrypoint adds (middleware `origin-stamp`) never reached the cluster and counts as unreachable (serve.edge-5xx-unreachable); one with the header passes through unless the **Maintenance window** marker in Workers KV is set (serve.5xx-passthrough). Cloudflare replaces an origin's 502 and 504 before the Worker sees them, so in practice only a cluster 503 passes through. The mx2 `/error.html` subrequest is gone. Decision record: ADR-0053; history in ADR-0020.

## Technical Context

**Language/Version**: HCL (OpenTofu through Terragrunt v0.77.20), Worker ES module JavaScript (`compatibility_date` 2024-01-01)

**Primary Dependencies**: cloudflare provider 5.30.0, kubernetes provider 3.3.0, Cache API (`caches.default`), Workers KV

**Storage**: Cache API entries per colo, 30 days (save.ttl). Workers KV namespace `maintenance-marker`, key `active`, written only by `homelab maintenance` (spec 005). Vault `secret/generated/cloudflared/maintenance-kv` holds the namespace id for the readers in spec 005. None of these hold secrets.

**Testing**: `bun test stacks/cloudflared/modules/cloudflared/worker_failover.test.js` (bun:test, the shape of `stacks/tatkovagradina/files/edge-fallback.test.js`). Each test name holds the requirement ID it covers. Live checks: the `failover-canary` and `test-failover` hosts through the Cloudflare edge.

**Constraints**:

| Limit | Value | How this plan stays inside it |
|---|---|---|
| Worker invocations | 100k a day (Free plan) | Measured worst today 62,540 (2026-12-06). Replayed worst after the change 25,450 (2026-12-18), 25.5% |
| CPU | 10 ms per request | No body rewrite; one SHA-256 per forward-auth request |
| Routes per zone | 1,000 | About 136 host routes plus the apex and about 192 bypass routes on the 2026-12-21 cluster. The replay counted 167 hosts; dropping non-proxied and internal hosts and the opt-outs can only lower the worst day |
| Workers KV reads | 100k a day (Free plan) | Read only on the browsable, no-copy, 502-504 path, with `cacheTtl: 60` (serve.5xx-passthrough) |
| Subrequests | 50 per request | At most one origin fetch, one cache match and one cache put |

**Replay method** (coverage.measured-first): 30 days, 2026-11-21 to 2026-12-21, daily sums of `httpRequestsAdaptiveGroups` by host, eyeball requests only. Replaying today's allow-list matched the measured `outage-failover` invocations within 0.90 to 1.05 on all 30 days. Every public host without bypass routes would reach 171,950 on its worst day, so the bypass routes are required. Five GraphQL calls, all HTTP 200. `worker_opt_out_hosts` leaves three hosts out of the route set on purpose: `wrongmove`, so its launch traffic does not spend the shared quota, and `xray-grpc` and `xray-ws`, which carry VPN transports and no pages.

## Constitution Check

| Principle | How this plan meets it |
|---|---|
| I. Declared state only | Routes, bypass routes, the KV namespace, the script binding and the canary are OpenTofu. `request_limit_fail_open` is missing from provider 5.30.0, so a Terragrunt `after_hook` runs `scripts/cf-worker-routes-fail-open` on every apply of `cloudflared`. The KV key is runtime state owned by spec 005. |
| II. Public repo | The Worker holds no secret. Host classes, names and descriptions come from public ingress annotations. The Cloudflare key stays in Vault `secret/platform`. |
| III. Docs move with the system | ADR-0020 gets a dated update. `dns.md`, `networking.md`, `incident-response.md`, `backup-mx.md`, `patterns.md` and the spec change in the same commit. |
| IV. Test first | The Worker's tests come before its code. HCL is exempt. |
| V. Budget outside calls | The replay used 5 GraphQL calls. The canary check is 3 requests. The quota check is 1 GraphQL call. The hook makes 1 GET plus 1 PUT per drifted route, 0.5 s apart. Each stops at the first 401, 403 or 429. |

## Stages

| # | Stage | Requirements | Done when |
|---|---|---|---|
| 1 | Tests, then Worker logic: store, key, serve, outage page, KV read on the 502-504 path | save.html-only, save.no-cookies, save.ttl, save.anonymous-shared, save.forward-auth-keyed, save.allowlist-never, serve.statuses, serve.outage-page, serve.5xx-passthrough, serve.machine-passthrough | `bun test` passes and every requirement ID above names at least one test |
| 2 | `cloudflared` module: host classes and page names from live Ingresses, IngressRoutes and Middlewares; generated script routes; per-host bypass routes; KV namespace and binding; Vault discovery path; fail-open `after_hook`; CI re-applies `cloudflared` when host or ingress lines change in other stacks | coverage.measured-first, coverage.rule, coverage.heavy-paths-bypass, coverage.fail-open, save.host-classes | `tofu fmt -check` passes; CI plan and apply are green; `scripts/cf-worker-routes-fail-open --check` exits 0 |
| 3 | Canary `failover-canary` in `stacks/echo`: a small nginx Deployment with one fixed page at `/saved-canary`, its Service and an ingress with no forward auth; a live check through the edge. The page is fixed so no request can plant HTML as a shared **Saved page** | outcome.canary-proves-serve, outcome.no-private-leak | Pinned to the edge, a primed URL returns 200 with `x-failover: saved` when the origin answers 502; a URL with no copy gets the outage page, because Cloudflare hands the Worker its own 502 page without the origin header (serve.edge-5xx-unreachable); `test-failover` returns the outage page |
| 4 | 7-day quota check | outcome.quota-headroom | `workersInvocationsAdaptive` by `datetimeHour` for 7 full days after rollout shows no day over 70,000. Read the per-hour series, because the rollout day is a mixed day |

## Project Structure

```text
stacks/cloudflared/modules/cloudflared/worker.tf                  script and KV binding, script and bypass routes, opt-out hosts, replay record
stacks/cloudflared/modules/cloudflared/host_classes.tf            route hosts, host classes and page names from live Ingresses, IngressRoutes and Middlewares
stacks/cloudflared/modules/cloudflared/maintenance_kv.tf          KV namespace maintenance-marker and its Vault discovery path
stacks/cloudflared/modules/cloudflared/worker_failover.js         handle(request, deps) and the default export
stacks/cloudflared/modules/cloudflared/worker_failover.test.js    bun:test suite, one ID per test
stacks/cloudflared/modules/cloudflared/error_page.html            outage page template with site placeholders
stacks/cloudflared/modules/cloudflared/cloudflare.tf              test-failover record (unchanged)
stacks/cloudflared/terragrunt.hcl                                 after_hook worker_routes_fail_open
scripts/cf-worker-routes-fail-open                                fail-open reconciler (unchanged)
stacks/echo/main.tf                                               failover-canary nginx, Service and ingress
.woodpecker/default.yml                                           re-apply cloudflared after host or ingress changes
```
