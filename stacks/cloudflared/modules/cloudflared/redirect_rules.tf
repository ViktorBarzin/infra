# f1.viktorbarzin.me redirects to tv.viktorbarzin.me (tv ADR-0053).
#
# tv is the app's only host since 2026-10-29. f1 serves nothing itself: its
# root goes to the F1 section (tv/f1/) and every other path goes to the same
# path and query on tv. The status is 308, so a client that follows it keeps
# its method and body. Old TV builds update through this: their update check
# and APK download are anonymous GETs (ops/UpdateTransport.kt in the app
# repo), and OkHttp follows those. OkHttp drops the Authorization header when
# it follows a redirect to another host, so every authenticated call from an
# old build (My channels, playback token, heartbeat, telemetry) reaches tv
# without the member and gets 401 until the TV installs the new build at its
# next open. Anonymous calls, POSTs included, still work, and the TV stays
# paired (tv ADR-0053, Consequences). VLC watch links on f1 follow it
# too.
#
# Two places answer, because f1 resolves two ways:
#
#   Public DNS. f1 has no record of its own; the zone's proxied `*` CNAME into
#   the tunnel covers it, so every public request reaches Cloudflare, and the
#   Single Redirect rules below answer at the edge before any cache rule,
#   Worker or origin is involved.
#
#   Internal DNS. Technitium is authoritative for viktorbarzin.me inside the
#   cluster and on the 10.0.20.0/24 VLAN, and its Internal view answers f1
#   with Traefik through the wildcard (ADR-0047). Those clients reach
#   Traefik directly and never see the Cloudflare rules, so the IngressRoute in
#   stacks/tv/f1-redirect.tf gives them the same redirect. Without it they would
#   get Traefik's 404. The London and Sofia home LANs resolve through public
#   DNS (checked 2026-10-30 against 192.168.8.1 and 192.168.1.1), so the TVs
#   there take the Cloudflare path.
#
# BEFORE CHANGING THE RULESET: like the cache ruleset in cache_rules.tf,
# this resource owns the zone's whole http_request_dynamic_redirect phase. On
# 2026-10-30 GET /zones/<zone>/rulesets listed no ruleset in that phase, so
# this created it rather than replacing anything. Any other redirect on the
# zone belongs in this list, or it will be deleted on the next apply. The Free
# plan allows 10 Single Redirect rules and no regex; concat() is not regex.

resource "cloudflare_ruleset" "redirect_rules" {
  zone_id     = var.cloudflare_zone_id
  name        = "f1 to tv redirect"
  description = "f1.viktorbarzin.me redirects to tv.viktorbarzin.me. See stacks/tv/f1-redirect.tf."
  kind        = "zone"
  phase       = "http_request_dynamic_redirect"

  # A redirect ends the phase, so the root rule has to come first.
  rules = [
    {
      ref         = "f1_root_to_tv_f1"
      description = "f1/ goes to the F1 section on tv, query kept (party rooms)"
      expression  = "(http.host eq \"f1.viktorbarzin.me\" and http.request.uri.path eq \"/\")"
      action      = "redirect"
      enabled     = true

      action_parameters = {
        from_value = {
          status_code           = 308
          preserve_query_string = true
          target_url = {
            value = "https://tv.viktorbarzin.me/f1/"
          }
        }
      }
    },
    {
      ref         = "f1_path_to_tv"
      description = "Every other f1 path goes to the same path and query on tv"
      expression  = "(http.host eq \"f1.viktorbarzin.me\")"
      action      = "redirect"
      enabled     = true

      action_parameters = {
        from_value = {
          status_code           = 308
          preserve_query_string = true
          target_url = {
            expression = "concat(\"https://tv.viktorbarzin.me\", http.request.uri.path)"
          }
        }
      }
    },
    # www has no record of its own: the zone's proxied `*` CNAME covers it, so
    # every request reaches the edge and this rule. Without it www fell
    # through to the tunnel and cost an origin request for a host nothing
    # serves.
    {
      ref         = "www_to_apex"
      description = "www.viktorbarzin.me goes to the same path and query on viktorbarzin.me"
      expression  = "(http.host eq \"www.viktorbarzin.me\")"
      action      = "redirect"
      enabled     = true

      action_parameters = {
        from_value = {
          status_code           = 308
          preserve_query_string = true
          target_url = {
            expression = "concat(\"https://viktorbarzin.me\", http.request.uri.path)"
          }
        }
      }
    },
  ]
}
