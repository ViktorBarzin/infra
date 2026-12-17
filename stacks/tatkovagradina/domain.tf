# tatkovagradina.com, the shop's own domain (infra#307, launch plan on
# pages.viktorbarzin.me 2026-12-17-tatkovagradina-cutover).
#
# The zone is in Ivan Petrov's Cloudflare account. Viktor's Cloudflare login is
# an Administrator member of that account, so the stack's provider (the global
# key of that login, cloudflare_provider.tf) reaches it. A tunnel in Ivan's
# account carries the shop's names to Traefik in this cluster; cloudflared runs
# here, in the shop's namespace, and connects out. A tunnel only serves names in
# its own account's zones, so the cluster tunnel (stacks/cloudflared) cannot.
#
# Ivan's side owns the mail records in the zone (Brevo, Email Routing); they are
# not in this file. TLS is the zone's free Universal SSL certificate.
#
# Before launch only `new` points at the tunnel, for the dry run. Shopify keeps
# the apex. On launch day the apex record becomes a CNAME to the tunnel, `www`
# is added, `new` goes, and the module host moves to tatkovagradina.com.

data "cloudflare_zone" "com" {
  filter = {
    name = "tatkovagradina.com"
  }
}

locals {
  com_zone_id    = data.cloudflare_zone.com.zone_id
  com_account_id = data.cloudflare_zone.com.account.id

  # Every name the tunnel and the ingress serve. The DNS records below decide
  # which of them buyers reach.
  com_hosts = ["new.tatkovagradina.com", "tatkovagradina.com", "www.tatkovagradina.com"]

  # Cloudflare's cache rule for the shop: the same rule as on the demo host
  # (stacks/tv/cloudflare-cache.tf, rule 6, and its notes), for these names.
  com_cache_expression = join(" ", [
    "(http.host in {${join(" ", [for h in local.com_hosts : "\"${h}\""])}}",
    "and not starts_with(http.request.uri.path, \"/_t/\")",
    "and (starts_with(http.request.uri.path, \"/img/\")",
    "or not (http.cookie contains \"lang=en\" or http.cookie contains \"session_token\")))",
  ])
}

# ---- tunnel -------------------------------------------------------------------

resource "random_bytes" "com_tunnel_secret" {
  length = 32
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "com" {
  account_id    = local.com_account_id
  name          = "tatkovagradina-shop"
  config_src    = "cloudflare"
  tunnel_secret = random_bytes.com_tunnel_secret.base64
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "com" {
  account_id = local.com_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.com.id
  config = {
    # Same origin as the cluster tunnel: Traefik's Service, which routes by
    # host to the shop's ingresses (module extra_hosts).
    ingress = concat(
      [for h in local.com_hosts : {
        hostname = h
        service  = "https://traefik.traefik.svc.cluster.local:443"
        origin_request = {
          no_tls_verify = true
          # cloudflared's own defaults, spelled out as in stacks/cloudflared:
          # the v5 provider would otherwise plan them to null on every apply.
          connect_timeout          = 30
          disable_chunked_encoding = false
          http2_origin             = false
          keep_alive_connections   = 100
          keep_alive_timeout       = 90
          no_happy_eyeballs        = false
          tcp_keep_alive           = 30
          tls_timeout              = 10
          ca_pool                  = ""
          http_host_header         = ""
          origin_server_name       = ""
          proxy_type               = ""
        }
      }],
      [{ service = "http_status:404" }],
    )
  }
}

data "cloudflare_zero_trust_tunnel_cloudflared_token" "com" {
  account_id = local.com_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.com.id
  depends_on = [cloudflare_zero_trust_tunnel_cloudflared.com]
}

resource "kubernetes_secret_v1" "com_tunnel_token" {
  metadata {
    name      = "tatkovagradina-tunnel"
    namespace = module.app.namespace
  }
  data = {
    TUNNEL_TOKEN = data.cloudflare_zero_trust_tunnel_cloudflared_token.com.token
  }
}

# Two copies on different nodes, so a node drain does not take the shop down.
resource "kubernetes_deployment_v1" "com_cloudflared" {
  metadata {
    name      = "cloudflared"
    namespace = module.app.namespace
    labels    = { app = "cloudflared" }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 2
    strategy {
      type = "RollingUpdate"
    }
    selector {
      match_labels = { app = "cloudflared" }
    }
    template {
      metadata {
        labels = { app = "cloudflared" }
      }
      spec {
        topology_spread_constraint {
          max_skew           = 1
          topology_key       = "kubernetes.io/hostname"
          when_unsatisfiable = "ScheduleAnyway"
          label_selector {
            match_labels = { app = "cloudflared" }
          }
        }
        container {
          name = "cloudflared"
          # The same pinned image as stacks/cloudflared.
          image = "cloudflare/cloudflared:2026.12.0"
          # --no-autoupdate: see stacks/cloudflared (in-place updates exit).
          command = ["cloudflared", "tunnel", "--no-autoupdate", "--metrics", "0.0.0.0:14333", "run"]
          env {
            name = "TUNNEL_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.com_tunnel_token.metadata[0].name
                key  = "TUNNEL_TOKEN"
              }
            }
          }
          port {
            container_port = 14333
          }
          readiness_probe {
            http_get {
              path = "/ready"
              port = 14333
            }
            period_seconds = 10
          }
          resources {
            requests = {
              cpu    = "15m"
              memory = "64Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno mutates dns_config with ndots=2.
    ignore_changes = [spec[0].template[0].spec[0].dns_config]
  }
}

resource "kubernetes_pod_disruption_budget_v1" "com_cloudflared" {
  metadata {
    name      = "cloudflared"
    namespace = module.app.namespace
  }
  spec {
    min_available = 1
    selector {
      match_labels = { app = "cloudflared" }
    }
  }
}

# ---- DNS ----------------------------------------------------------------------

# The dry-run name. Removed on launch day.
resource "cloudflare_dns_record" "com_new" {
  zone_id = local.com_zone_id
  name    = "new.tatkovagradina.com"
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.com.id}.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = "tatkovagradina shop tunnel, dry run (infra stacks/tatkovagradina)"
}

# Shopify's apex record, imported unchanged. On launch day it becomes the
# tunnel CNAME; a rollback puts these values back.
import {
  to = cloudflare_dns_record.com_apex
  id = "${local.com_zone_id}/0da2d7bd0f8772ee72c4be52a5fa04ef"
}

resource "cloudflare_dns_record" "com_apex" {
  zone_id = local.com_zone_id
  name    = "tatkovagradina.com"
  type    = "A"
  content = "23.227.38.65"
  proxied = false
  ttl     = 1
}

# ---- zone settings ------------------------------------------------------------

resource "cloudflare_zone_setting" "com_always_use_https" {
  zone_id    = local.com_zone_id
  setting_id = "always_use_https"
  value      = "on"
}

resource "cloudflare_zone_setting" "com_min_tls" {
  zone_id    = local.com_zone_id
  setting_id = "min_tls_version"
  value      = "1.2"
}

# The launch-day switch replaces the apex record (A to CNAME forces a new
# record, checked with tofu plan on 2026-12-17). A resolver that asks in that
# gap of seconds caches "no such record" for the SOA minimum, 1800 s by
# default. 60 s keeps such a miss short. The other values are the zone's.
resource "cloudflare_zone_dns_settings" "com" {
  zone_id = local.com_zone_id
  soa = {
    rname   = "dns.cloudflare.com"
    refresh = 10000
    retry   = 2400
    expire  = 604800
    min_ttl = 60
    ttl     = 3600
  }
}

# One address for the shop: www goes to the same path on the apex.
resource "cloudflare_ruleset" "com_redirect" {
  zone_id     = local.com_zone_id
  name        = "tatkovagradina www to apex"
  description = "www.tatkovagradina.com redirects to tatkovagradina.com. See infra stacks/tatkovagradina/domain.tf."
  kind        = "zone"
  phase       = "http_request_dynamic_redirect"
  rules = [
    {
      ref         = "www_to_apex"
      description = "www goes to the same path and query on the apex"
      expression  = "(http.host eq \"www.tatkovagradina.com\")"
      action      = "redirect"
      enabled     = true
      action_parameters = {
        from_value = {
          status_code           = 301
          preserve_query_string = true
          target_url = {
            expression = "concat(\"https://tatkovagradina.com\", http.request.uri.path)"
          }
        }
      }
    },
  ]
}

# ---- cache --------------------------------------------------------------------

resource "cloudflare_ruleset" "com_cache" {
  zone_id     = local.com_zone_id
  name        = "tatkovagradina cache"
  description = "Cache what the shop marks public. See infra stacks/tatkovagradina/domain.tf and stacks/tv/cloudflare-cache.tf rule 6."
  kind        = "zone"
  phase       = "http_request_cache_settings"
  rules = [
    {
      ref         = "tatkovagradina_cache_by_origin"
      description = "Cache what the origin marks public; English and signed-in requests skip"
      expression  = local.com_cache_expression
      action      = "set_cache_settings"
      enabled     = true
      action_parameters = {
        cache = true
        edge_ttl = {
          mode = "bypass_by_default"
        }
        browser_ttl = {
          mode = "respect_origin"
        }
      }
    },
  ]
}

# Smart Tiered Cache, free: one origin fetch per object, not one per Cloudflare
# location. Not cloudflare_argo, which bundles paid Smart Routing.
resource "cloudflare_tiered_cache" "com" {
  zone_id = local.com_zone_id
  value   = "on"
}

resource "cloudflare_argo_tiered_caching" "com" {
  zone_id = local.com_zone_id
  value   = "on"
}
