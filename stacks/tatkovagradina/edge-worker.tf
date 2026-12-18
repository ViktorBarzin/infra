# The shop's outage Worker (files/edge-fallback.js, tests beside it): while
# our server cannot answer, Cloudflare keeps the storefront browsable from
# the last good copy of each page, with a banner that orders are paused.
# Viktor's ask on infra#307 (2026-12-18). In the outage test that day,
# with the tunnel at no connector, Cloudflare served its fresh copies and
# answered 530 for every page once a catalog edit purged them (the shop's
# cache.purge-on-change). Its docs list only an origin 500-504 for
# stale-if-error. So this Worker keeps copies of its own, which no purge
# touches.
#
# It runs in Ivan's account on the storefront paths of the shop's hosts
# only. /assets and /img are immutable and kept a year by Cloudflare;
# /_t (telemetry) and /api (SSE, webhooks, the catalog API) gain nothing.
# Those paths get a route with no script, so they cost no invocation.
# Workers Free is 100,000 requests a day per account; at the shop's peak
# day (1,525 visits, about 10 storefront requests each) that is ~15,000.
#
# request_limit_fail_open is not in the provider; if the quota ever matters,
# run scripts/cf-worker-routes-fail-open --zone <com zone id> (ADR-0020).

locals {
  # The apex route matches nothing until launch day points it at the tunnel.
  edge_worker_hosts = ["new.tatkovagradina.com", "tatkovagradina.com"]
  edge_worker_skip  = ["assets", "img", "_t", "api"]
}

resource "cloudflare_workers_script" "edge_fallback" {
  account_id         = local.com_account_id
  script_name        = "tatkovagradina-edge-fallback"
  content            = file("${path.module}/files/edge-fallback.js")
  main_module        = "worker.mjs"
  compatibility_date = "2026-12-01"
}

resource "cloudflare_workers_route" "edge_fallback" {
  for_each = toset(local.edge_worker_hosts)
  zone_id  = local.com_zone_id
  pattern  = "${each.value}/*"
  script   = cloudflare_workers_script.edge_fallback.script_name
}

resource "cloudflare_workers_route" "edge_fallback_skip" {
  for_each = toset(flatten([
    for h in local.edge_worker_hosts : [for p in local.edge_worker_skip : "${h}/${p}/*"]
  ]))
  zone_id = local.com_zone_id
  pattern = each.value
}
