# Outage-failover Worker (ADR-0020, ADR-0053, specs/004-saved-pages). On the
# Free plan a Worker is the only way to replace Cloudflare's bare 530/1033 and
# 521-523 pages (Snippets are paid-only; Custom Error Pages for origin 5xx are
# Enterprise-only and exclude 521/522). It keeps a Saved page of each HTML
# page load for 30 days and serves it when the origin fails, or the site's
# Outage page when it has none. Logic and rules: worker_failover.js, tests in
# worker_failover.test.js (bun test). Host classes: host_classes.tf. The
# Outage page and the Saved page bar come from the shared Error page template
# (modules/error_page, specs/009-error-pages), through the one
# module "error_page" call in error_page_middleware.tf.

resource "cloudflare_workers_script" "outage_failover" {
  # nonsensitive(): the account id is not a secret (stacks/valia-sites keeps it
  # in plain text), and a sensitive value here makes v5 plan an update.
  account_id  = nonsensitive(var.cloudflare_account_id)
  script_name = "outage-failover"
  # Four values are baked into the script as JSON literals: the Error page
  # template, the Saved page bar and the words per cause from
  # modules/error_page (Worker fetch() to a same-zone grey-cloud hostname was
  # seen failing on 2026-07-08, so the page must not depend on a runtime
  # subrequest to mx2), and the host classes from the live ingresses.
  content = replace(replace(replace(replace(
    file("${path.module}/worker_failover.js"),
    "\"__INLINE_PAGE_JSON__\"", jsonencode(module.error_page.template)),
    "\"__SAVED_BAR_JSON__\"", jsonencode(module.error_page.saved_bar)),
    "\"__CAUSES_JSON__\"", jsonencode(module.error_page.causes)),
    "\"__HOST_CLASSES_JSON__\"", jsonencode(local.host_classes),
  )
  # ES module Worker (export default { fetch }). v4 said `module = true`; v5
  # names the entry module instead.
  main_module = "worker.mjs"
  # Pin the runtime compatibility date (good hygiene: an empty value lets Worker
  # runtime behaviour drift). Matches the retired rybbit-analytics wrangler.toml.
  compatibility_date = "2024-01-01"
  # The Maintenance window marker (maintenance_kv.tf). The Worker reads the
  # "active" key only for a 502-504 with no Saved page (serve.5xx-passthrough).
  bindings = [{
    type         = "kv_namespace"
    name         = "MAINTENANCE"
    namespace_id = cloudflare_workers_kv_namespace.maintenance.id
  }]
}

# Zone routes: every proxied host the cluster routes (coverage.rule), from
# host_classes.tf, plus the apex and the test-failover canary.
#
# Why every host now. The 2026-08-16 allow-list replaced a wildcard route,
# because Cloudflare bills a Worker invocation on route match, before the
# script runs, and DNS is one proxied wildcard CNAME (ADR-0021). Under a
# wildcard route, new hosts and made-up scan names were billed too (121,128
# invocations on 2026-08-15, 121% of the quota). Generating the hosts from the
# live Ingresses and IngressRoutes keeps that lesson: a made-up name still
# has no route and costs nothing. The no-script bypass routes below take the
# heavy sync, API and asset paths off the bill (coverage.heavy-paths-bypass).
#
# Replay of 2026-12-21 (coverage.measured-first). Window 2026-11-21T00:00Z to
# 2026-12-21T00:00Z, a full 30 days (Free plan retention: 31 days for
# httpRequestsAdaptiveGroups, 90 for workersInvocationsAdaptive). Method:
# daily sums of eyeball requests per host from httpRequestsAdaptiveGroups
# (sampled 1:10), matched against each candidate route set and its bypass
# paths; 5 GraphQL calls. Calibration: replaying the old allow-list plus the
# apex matched the measured outage-failover invocations within 0.90 to 1.05
# on every one of the 30 days.
#   measured, old allow-list, no bypass     worst 62,540 (2026-12-06), median
#                                           ~24k; mostly tv, 42,300/day peak
#   every public host, no bypass            worst 171,950 (2026-12-07): fails
#   every public host, with bypass          worst 25,450 (2026-12-18) = 25.5%
#                                           of 100k, median 19,870
#   old allow-list, with bypass             worst 15,230
# 25.5% is under 70%, so coverage.rule gives every public host a route.
# The replay counted 167 hosts; the rules in host_classes.tf leave out
# non-proxied and internal hosts, so the live set is smaller and the worst
# day can only be lower. On the 2026-12-21 cluster, after the opt-outs
# below, that is about 136 host routes plus the apex and about 192 bypass
# routes, against 1,000 routes per zone.
# outcome.quota-headroom: check the worst day of workersInvocationsAdaptive
# for 7 days after a route change; read the per-hour series, because the day
# a change lands is a mixed day.
#
# Canary (outcome.canary-proves-serve): failover-canary.viktorbarzin.me, a
# fixed nginx page in the echo namespace (stacks/echo/main.tf has the curl
# steps). test-failover stays for the 530 path.
#
# FAIL-OPEN (coverage.fail-open): the per-route request_limit_fail_open is in
# the routes API but not in the cloudflare provider (still missing in 5.30),
# so stacks/cloudflared/terragrunt.hcl runs scripts/cf-worker-routes-fail-open
# after every apply of this stack, in CI and locally. It must be true on every
# script route so a spent quota passes requests to the origin, never a 1027.
locals {
  # Hosts left out of the route set on purpose, with the reason.
  #   wrongmove  launch traffic (5,000 hunters a day) would spend the zone's
  #              shared 100k/day Worker allowance; realestate-crawler spec
  #              003 edge.off-failover-worker
  #   xray-grpc  Xray VPN transports, not pages. A Worker's fetch() may not
  #   xray-ws    carry gRPC trailers, and a VPN tunnel through the Worker
  #              costs invocations for no outage page
  worker_opt_out_hosts = [
    "wrongmove.viktorbarzin.me",
    "xray-grpc.viktorbarzin.me",
    "xray-ws.viktorbarzin.me",
  ]

  worker_script_hosts = setsubtract(local.worker_route_hosts, local.worker_opt_out_hosts)

  # Heavy paths with a no-script route, per host label, from the replay:
  # sync and API clients, assets, sockets and the beacon. A route with no
  # Worker negates any less specific pattern. The paths are per host because
  # Cloudflare does not document how *.viktorbarzin.me/_t/* ranks against
  # host/*.
  worker_bypass_paths = {
    tv             = ["relay*", "feed/*", "api/*", "transcode/*", "recordings/*", "logos/*", "replays/*", "tv.v1.*"]
    terminal       = ["api/*", "pane*", "token*", "events*", "build-id*", "ws*"]
    nextcloud      = ["ocs/*", "remote.php*", "index.php/*", "csrftoken*", "status.php*"]
    authentik      = ["if/*", "application/*", "flows/*", "static/*", "api/*", "ws/*"]
    anubis         = [".within.website/*"]
    t3             = ["api/*", ".well-known/*", "ws*", "assets/*"]
    t3-ivanpetrov  = ["api/*", ".well-known/*", "ws*", "assets/*"]
    t3-ancamilea   = ["api/*", ".well-known/*", "ws*", "assets/*"]
    proxmox        = ["api2/*"]
    pages          = ["assets/*", "c/*"]
    tasks          = ["api/*"]
    tripit         = ["api/*", "_app/*"]
    grafana        = ["api/*", "apis/*", "public/*"]
    vaultwarden    = ["api/*", "notifications/*", "identity/*", "icons/*"]
    tatkovagradina = ["_serverFn/*", "assets/*", "img/*"]
    tuya-bridge    = ["json*", "devices*"]
    challenge      = ["verify*", "fallback*"]
    vault          = ["v1/*"]
  }

  # The telemetry beacon _t/* on every script host and the apex, plus the
  # per-host paths of hosts that have a script route.
  worker_bypass_patterns = toset(concat(
    [for h in concat(tolist(local.worker_script_hosts), ["viktorbarzin.me"]) : "${h}/_t/*"],
    flatten([
      for label, paths in local.worker_bypass_paths : [for p in paths : "${label}.viktorbarzin.me/${p}"]
      if contains(local.worker_script_hosts, "${label}.viktorbarzin.me")
    ]),
  ))
}

# Keyed by the host label (the host without .viktorbarzin.me), the keys the
# 2026-08-16 allow-list used, so hosts that keep their route plan no change.
resource "cloudflare_workers_route" "outage_failover_host" {
  for_each = { for h in local.worker_script_hosts : trimsuffix(h, ".viktorbarzin.me") => h }
  zone_id  = var.cloudflare_zone_id
  pattern  = "${each.value}/*"
  script   = cloudflare_workers_script.outage_failover.script_name
}

# Apex is not matched by any *.viktorbarzin.me pattern, so it needs its own route
# (the blog). Was previously owned by rybbit.
resource "cloudflare_workers_route" "outage_failover_apex" {
  zone_id = var.cloudflare_zone_id
  pattern = "viktorbarzin.me/*"
  script  = cloudflare_workers_script.outage_failover.script_name
}

# No script: requests on these paths skip the Worker and cost no invocation.
resource "cloudflare_workers_route" "outage_failover_bypass" {
  for_each = local.worker_bypass_patterns
  zone_id  = var.cloudflare_zone_id
  pattern  = each.value
}

# NOTE: the Cinemeta reverse-proxy moved from a CF Worker to an in-cluster nginx
# (stacks/stremio, cinemeta-nginx.conf) on 2026-07-22 so cinemeta.viktorbarzin.me
# resolves BOTH publicly and on the home LAN (a Worker only lives at the edge, so
# Technitium/internal clients got NXDOMAIN). Since 2026-12-21 its public host
# gets the outage Worker route like every other ingress host; its JSON
# clients never send Accept: text/html, so the Worker only passes them through.
