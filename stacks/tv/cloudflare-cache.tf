# Zone-wide Cloudflare cache settings filed under tv, the stack that asked for
# them. The zone's Cache Rules (http_request_cache_settings) moved to the zone
# owner, stacks/cloudflared/modules/cloudflared/cache_rules.tf.
removed {
  from = cloudflare_ruleset.tv_cache
  lifecycle {
    destroy = false
  }
}

# ---------------------------------------------------------------------------
# SMART TIERED CACHE. This setting is ZONE-WIDE, not f1-only.
# ---------------------------------------------------------------------------
# It lives in this file because the reasoning and the measurements that justify
# it are here, and f1 is the only workload that needed it. But it changes cache
# topology for every proxied hostname on viktorbarzin.me (115 of them as of
# 2026-09-10), so treat it as a zone setting that happens to be filed under the
# stack that asked for it. Grep `cloudflare_tiered_cache` before assuming a
# cache question is f1-scoped.
#
# WHY, measured on 2026-09-10 with seven independent viewers:
#   Six viewers pinned to Cloudflare anycast near home all landed in colo SOF
#   and took 28 HIT / 2 MISS across 30 segment fetches — the edge served them
#   and our origin was not touched.
#   One viewer routed through the cluster's UK VPN egress (194.35.235.160)
#   landed in colo LHR and took 5 MISS out of 5, pulling the full 16,742,528
#   bytes from our origin, even though SOF was already warm.
# Cloudflare's cache is per colo, so an audience spread across countries pays
# for one copy per colo. At 4.55 Mbit/s per live viewer against the measured
# 32.0 Mbit/s of origin egress, that turns a viewer count into a COLO count:
# roughly seven colos fills the line however few people are watching.
#
# Tiered Cache puts an upper tier between the edge and us. Cloudflare's docs:
# "only the upper-tier can ask the origin for content", which "concentrates
# connections to origin servers so they come from a small number of data
# centers rather than the full set of network locations". So a cold LHR fetches
# from the upper tier instead of from this house.
#
# FREE ON THIS PLAN. Cloudflare's availability table lists Tiered Cache and
# Smart Topology as available on Free, Pro, Business and Enterprise; only the
# Generic Global, Regional and Custom topologies are Enterprise-only. This is a
# supported feature used as designed, unlike the caching question above it.
#
# WHAT THIS DELIBERATELY DOES NOT TOUCH: `cloudflare_argo`. That resource
# bundles Argo Smart Routing, which is a PAID add-on, and declaring it risks
# enabling spend as a side effect of a free change. Verified 2026-09-10 that
# `GET /zones/<zone>/argo/smart_routing` answers "The request is not authorized
# to access this setting", i.e. it is structurally unavailable on Free, so this
# is belt-and-braces rather than the only guard.
#
# The trade: a distant viewer's FIRST request can be slightly slower, because a
# cold upper tier is an extra hop. That buys a large amount of upload back, and
# upload is the scarce resource here.
#
# VERIFIED AFTER APPLY, 2026-09-10, by re-running the London leg that had
# failed before it. Both zone settings read on afterwards
# (`argo/tiered_caching`, `cache/tiered_cache_smart_topology_enable`), and
# `argo/smart_routing` still answers "not authorized", so no spend was enabled.
#
# The run: purge five live segments, warm colo SOF from home, then fetch the
# same five through the UK VPN egress (194.35.235.160, colo LHR).
#
#   before  LHR 5 MISS / 5, and 16,742,528 bytes pulled from our origin
#   after   LHR 5 HIT  / 5, and ZERO bytes pulled from our origin
#
# Origin pulls were counted in the Traefik access log, keyed on a per-segment
# base64 slice AND on `ClientHost`, which carries `Cf-Connecting-Ip` and so
# attributes each pull to the viewer that caused it. Exactly 5 pulls, all
# 176.12.22.76 (the SOF warm), none from the UK address.
#
# TWO NEGATIVE CONTROLS, because "zero" is also what a broken query returns.
# Purge one segment and fetch it from LHR alone -> 1 pull, attributed to
# 194.35.235.160. Purge all five and fetch them concurrently from LHR -> 5
# pulls, all 194.35.235.160. So the counter does see UK-attributed pulls when
# they exist, and the zero above is real.
#
# Note for whoever re-runs this: `cf-cache-status` is reported by the LOWER
# tier, so a tiered-cache hit can legitimately read either HIT or MISS. The
# header is not the measurement. The origin pull count is.
#
# Note also that `homelab logs query` reaches Loki through the .lan ingress,
# which puts your own search string into the traefik stream you are searching.
# Port-forward Loki (`kubectl -n monitoring port-forward svc/loki 3100`) and
# query it directly, or you will count your own queries as origin pulls.
#
# PROVIDER NOTE (v5, 2026-10-16): on provider v4 this was one resource with
# `cache_type = "smart"`, which switched on BOTH zone settings named above. v5
# splits them: `cloudflare_tiered_cache` (value "on") owns
# `cache/tiered_cache_smart_topology_enable`, and `cloudflare_argo_tiered_caching`
# owns `argo/tiered_caching`. Both settings were already on when the provider
# moved, so the second one was adopted with an import block (applied, then
# dropped, on 2026-10-16) rather than changed.
resource "cloudflare_tiered_cache" "zone_smart" {
  zone_id = "fd2c5dd4efe8fe38958944e74d0ced6d"
  value   = "on"
}

resource "cloudflare_argo_tiered_caching" "zone_smart" {
  zone_id = "fd2c5dd4efe8fe38958944e74d0ced6d"
  value   = "on"
}
