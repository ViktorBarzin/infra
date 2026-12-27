# Implementation Plan: Error pages

**Branch**: `wizard/error-page-template` | **Date**: 2026-12-27 | **Spec**: [spec.md](./spec.md)

## Summary

One template module, `modules/error_page`, holds the page and the words for each cause (look.one-template, words.per-cause). A new local Traefik plugin, `error-page`, runs on the `websecure` entrypoint and swaps 500-504, and the network-block 403, for the Error page on browser page loads only (swap.page-loads-only, swap.statuses). It replaces tarampampam/error-pages, the `error-pages` and `error-pages-403` errors middlewares, and every `skip_error_pages` opt-out (swap.every-host). The outage Worker renders its Outage page from the same module and adds the Saved page bar (saved.bar). `stacks/cloudflared` computes the site list once and feeds both the Worker and the plugin's Middleware (site.named). mx2's `/error.html` comes from the same module (mx2.same-page). Research: [research.md](./research.md).

## Technical Context

**Language/Version**: Go 1.24 for the plugin, run by Traefik's Yaegi interpreter (Traefik v3.8); Worker ES module JavaScript; HCL (OpenTofu through Terragrunt)

**Primary Dependencies**: Traefik local plugins (`plugins-local`, as `analytics-inject`), Cloudflare Workers `HTMLRewriter`, cloudflare provider 5.30.0, kubernetes provider 3.3.0

**Storage**: none new. Saved copies already carry an `x-saved-at` header, stored by the Worker since 2026-12-21 (data-model.md).

**Testing**: `go test -race` for the plugin and `scripts/yaegi-plugin-gate` under Yaegi; `bun test` for the Worker. Each test name holds the requirement ID it covers. Live checks: quickstart.md.

**Constraints**:

| Limit | Value | How this plan stays inside it |
|---|---|---|
| Worker CPU | 10 ms per request | The bar is a streamed `HTMLRewriter` prepend, only on the Saved page path |
| Worker invocations | 100k a day | No new routes; the Worker runs on the same requests |
| Traefik latency | every request passes the plugin | The plugin reads only headers on the way in and buffers a body only for a page load that got a swapped status |
| A Middleware that does not resolve | invalidates every router that names it | Create before reference; the old names stay as no-ops until no ingress uses them (research R7); `prevent_destroy` on `error-page` |
| CI fan-out | an `ingress_factory` change applies about 113 stacks | One push, last stage, annotation-only |

## Constitution Check

| Principle | How this plan meets it |
|---|---|
| I. Declared state only | Plugin, Middlewares, catch-all route, Worker and mx2's page are OpenTofu. mx2 gets the page by the hand converge its runbook documents, and its cloud-init carries the same page. |
| II. Public repo | No secret. Site names and descriptions come from public ingress annotations. |
| III. Docs move with the system | `docs/agents/ingress.md` (skip_error_pages gone), `docs/architecture/networking.md`, `docs/architecture/dns.md`, ADR-0020 update, `docs/runbooks/backup-mx.md`, the plugin README, spec 004 cross-links, in the same commits. |
| IV. Test first | Plugin and Worker tests come before their code. HCL is exempt. |
| V. Budget outside calls | Live checks are about 60 requests to our own hosts through Cloudflare. No third-party API. |

## Stages

| # | Stage | Requirements | Done when |
|---|---|---|---|
| 1 | `modules/error_page`: template and causes; the Worker renders the Outage page from it with the new words and adds the Saved bar, tests first | look.one-template, look.code-and-time, words.per-cause, words.no-homelab-claim, words.english, site.fallback, status.list-on-5xx, saved.bar | `bun test` passes with an ID on every test; `test-failover` and a primed canary page show the new page and bar through Cloudflare |
| 2 | Plugin `error-page`, tests first: page-load detection, swap table, headers, HEAD, unknown-host mode; Yaegi gate | swap.page-loads-only, swap.statuses, swap.keeps-status, swap.unknown-host | `go test -race` and the Yaegi gate pass |
| 3 | Site list gains `network_only`; `cloudflared` owns Middleware `error-page` with `includeHosts = [failover-canary, echo]`; apply; then the entrypoint reference in `traefik`; apply | site.named, swap.page-loads-only | Canary and echo pass every quickstart row from home; the 40-load regression set is unchanged |
| 4 | Widen to every host; the old `error-pages` and `error-pages-403` become no-op Middlewares; catch-all route to the plugin's unknown-host mode; delete the tarampampam Deployment and Service | swap.every-host, swap.unknown-host | Regression set unchanged; unknown host gives the new 404; a home-only host from outside gives the new 403 |
| 5 | mx2 `/error.html` from the module, cloud-init and hand converge | mx2.same-page | `https://status.viktorbarzin.me/error.html` shows the new page |
| 6 | `ingress_factory` drops `error-pages` and `skip_error_pages`; the nine callers (nine uses in eight stacks) drop the argument; the hand-written `error-pages` and `error-pages-403` references in `stacks/immich`, `stacks/tv` and `stacks/t3code` go too; one push; then delete the two no-op Middlewares once no ingress names them | swap.every-host | CI green across the fan-out; `kubectl get ingress,ingressroute -A -o yaml` shows no `error-pages` reference; outcome.fetch-keeps-errors on all nine hosts |
| 7 | Screenshots of all nine cases, light and dark, desktop and phone | outcome.one-design | Screenshots shown in the thread match the approved cards |

## Project Structure

```text
modules/error_page/error_page.html                                 the one template
modules/error_page/causes.json                                     words per cause
modules/error_page/main.tf                                         outputs template and causes
stacks/traefik/modules/traefik/error-page-plugin/                  plugin source, go.mod, tests, README
stacks/traefik/modules/traefik/main.tf                             plugin registration, entrypoint reference
stacks/traefik/modules/traefik/error-pages.tf                      old Middlewares to no-op, catch-all route, tarampampam removed
scripts/yaegi-plugin-gate/                                         TestErrorPageUnderYaegi
stacks/cloudflared/modules/cloudflared/host_classes.tf             network_only
stacks/cloudflared/modules/cloudflared/error_page_middleware.tf    Middleware error-page in namespace traefik
stacks/cloudflared/modules/cloudflared/worker.tf                   template and causes from the module
stacks/cloudflared/modules/cloudflared/worker_failover.js          Outage page render, Saved bar, x-saved-at
stacks/cloudflared/modules/cloudflared/worker_failover.test.js     tests
stacks/cloudflared/modules/cloudflared/error_page.html             removed (moved to the module)
stacks/backup-mx/cloud-init.yaml.tftpl                             /error.html from the module
modules/kubernetes/ingress_factory/main.tf                         error-pages and skip_error_pages removed
stacks/{agent-pool,beads-server,claude-sessions,echo,langfuse,stremio,turnstile-gate,tv}/  skip_error_pages argument removed
stacks/immich/frame*.tf                                            error-pages-403 removed from extra_middlewares
stacks/tv/typescript.tf, stacks/t3code/main.tf                     hand-written error-pages IngressRoute middlewares removed
```
