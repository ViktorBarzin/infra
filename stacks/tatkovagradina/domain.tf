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
# Launched 2026-12-18 (infra#307): the apex is a proxied CNAME to the tunnel,
# `www` redirects to it, and the module host is tatkovagradina.com. The dry-run
# name `new` is gone. Shopify answered the apex before (A 23.227.38.65,
# unproxied); a rollback puts that record back.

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
  com_hosts = ["tatkovagradina.com", "www.tatkovagradina.com"]

  # Cloudflare's cache rule for the shop: the same rule as on the demo host
  # (stacks/cloudflared/modules/cloudflared/cache_rules.tf, tatkovagradina_cache_by_origin, and its notes), for these names.
  com_cache_expression = join(" ", [
    "(http.host in {${join(" ", [for h in local.com_hosts : "\"${h}\""])}}",
    "and not starts_with(http.request.uri.path, \"/_t/\")",
    "and (starts_with(http.request.uri.path, \"/img/\")",
    "or not http.cookie contains \"session_token\"))",
  ])

  # A device that chose English (the shop's lang=en cookie) opening a
  # Bulgarian storefront page goes to the page's English address under /en
  # (viktor/tatkovagradina specs/007-english lang.remembered-redirect). Only
  # page addresses: no file extension, and none of the paths that are not
  # pages. The redirect runs before the cache, so the Bulgarian pages stay
  # shared and the shop never varies an answer on the cookie.
  com_en_redirect_expression = join(" ", [
    "(http.host eq \"tatkovagradina.com\"",
    "and http.request.method in {\"GET\" \"HEAD\"}",
    "and http.cookie contains \"lang=en\"",
    "and http.request.uri.path.extension eq \"\"",
    "and http.request.uri.path ne \"/en\"",
    "and not starts_with(http.request.uri.path, \"/en/\")",
    "and not starts_with(http.request.uri.path, \"/_\")",
    "and not starts_with(http.request.uri.path, \"/api/\")",
    "and not starts_with(http.request.uri.path, \"/img/\")",
    "and not starts_with(http.request.uri.path, \"/assets/\")",
    "and not starts_with(http.request.uri.path, \"/admin\")",
    "and not starts_with(http.request.uri.path, \"/pending\")",
    "and not starts_with(http.request.uri.path, \"/.well-known/\")",
    "and not starts_with(http.request.uri.path, \"/cdn/\")",
    "and http.request.uri.path ne \"/healthz\"",
    "and http.request.uri.path ne \"/metrics\"",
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

# The token reaches cloudflared through Vault and the ExternalSecret
# tatkovagradina-tunnel (provider-secrets.tf).

# Two copies on different nodes, so a node drain does not take the shop down.
resource "kubernetes_deployment_v1" "com_cloudflared" {
  metadata {
    name      = "cloudflared"
    namespace = module.app.namespace
    # Kyverno sets tier from the namespace; keep it here so plans stay clean.
    labels = { app = "cloudflared", tier = local.tiers.edge }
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
        priority_class_name = local.rg.class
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
                name = kubernetes_manifest.provider_secret["tunnel"].manifest.spec.target.name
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
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
    ]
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

# The apex, through the tunnel. Rollback to Shopify: type "A", content
# "23.227.38.65", proxied false, applied by hand together with the settings.
resource "cloudflare_dns_record" "com_apex" {
  zone_id = local.com_zone_id
  name    = "tatkovagradina.com"
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.com.id}.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = "tatkovagradina shop tunnel (infra stacks/tatkovagradina)"
}

# www only has to reach Cloudflare: com_redirect sends it to the apex.
resource "cloudflare_dns_record" "com_www" {
  zone_id = local.com_zone_id
  name    = "www.tatkovagradina.com"
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.com.id}.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = "tatkovagradina shop tunnel, redirected to the apex (infra stacks/tatkovagradina)"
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
# record, checked with tofu plan on 2026-12-17), so the name has no record for
# a few seconds. A resolver that asks in that gap caches the miss for the SOA
# minimum, 1800 s, and a custom SOA is not available on the Free plan (API
# error 1003, 2026-12-18). So the switch runs at a quiet hour.

# One address for the shop: www goes to the same path on the apex. Then a
# device that chose English goes to the English address (local
# com_en_redirect_expression): www first, so the English redirect sees the apex.
resource "cloudflare_ruleset" "com_redirect" {
  zone_id     = local.com_zone_id
  name        = "tatkovagradina www to apex"
  description = "www.tatkovagradina.com redirects to tatkovagradina.com, and a device that chose English to /en. See infra stacks/tatkovagradina/domain.tf."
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
    {
      ref         = "english_home"
      description = "A device that chose English: the home page goes to /en"
      expression  = "${local.com_en_redirect_expression} and http.request.uri.path eq \"/\")"
      action      = "redirect"
      enabled     = true
      action_parameters = {
        from_value = {
          status_code           = 302
          preserve_query_string = true
          target_url            = { value = "https://tatkovagradina.com/en" }
        }
      }
    },
    {
      ref         = "english_pages"
      description = "A device that chose English: a Bulgarian page goes to the same page under /en"
      expression  = "${local.com_en_redirect_expression} and http.request.uri.path ne \"/\")"
      action      = "redirect"
      enabled     = true
      action_parameters = {
        from_value = {
          status_code           = 302
          preserve_query_string = true
          target_url = {
            expression = "concat(\"https://tatkovagradina.com/en\", http.request.uri.path)"
          }
        }
      }
    },
  ]
}

# ---- scanner probes -----------------------------------------------------------

# Scanners ask the shop for files it never has (.env, .git, wp-login.php,
# backups) and send an empty or cut-off user agent. Each probe is a new
# address, so the edge cache cannot keep it: before this rule each one crossed
# Cloudflare and the tunnel, and the cluster answered 404 or, once CrowdSec
# banned the address, 403. On 29-30 Dec 2026 these were 526 of the 4,227 shop
# requests Cloudflare did not answer from its cache, about 1.5% of all shop
# requests. A week of successful requests (24-30 Dec) had no shop address
# among the matches: the shop has no dot-paths outside /.well-known, no PHP
# and none of these file types. Cloudflare logs its blocks with cacheStatus
# "none", which the shop's edge-share card leaves out (viktor/tatkovagradina
# specs/006-admin edge-share). Free plan: 5 custom rules, no regex.
locals {
  com_probe_extensions = ["php", "sql", "gz", "tgz", "zip", "bak", "old", "swp", "yml", "yaml", "env", "ini", "log", "axd", "tfvars"]
  com_probe_prefixes   = ["/wp-", "/actuator", "/cgi-bin", "/vendor/", "/phpmyadmin"]
  # A truncated Chrome string that no browser sends; 1,349 requests on 627
  # paths in that week, nearly all probes.
  com_probe_user_agents = ["", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36"]

  com_probe_path = "lower(http.request.uri.path)"
  com_probe_expression = join(" ", [
    "(http.host in {${join(" ", [for h in local.com_hosts : "\"${h}\""])}}",
    "and ((${local.com_probe_path} contains \"/.\" and not starts_with(${local.com_probe_path}, \"/.well-known/\"))",
    "or lower(http.request.uri.path.extension) in {${join(" ", [for e in local.com_probe_extensions : "\"${e}\""])}}",
    "or ${local.com_probe_path} contains \".php/\"",
    "or ${local.com_probe_path} contains \"/wp-admin\"",
    "or ${local.com_probe_path} contains \"/wp-content\"",
    "or ${local.com_probe_path} contains \"/wp-includes\"",
    join(" ", [for p in local.com_probe_prefixes : "or starts_with(${local.com_probe_path}, \"${p}\")"]),
    "or http.user_agent in {${join(" ", [for u in local.com_probe_user_agents : "\"${u}\""])}}))",
  ])
}

resource "cloudflare_ruleset" "com_firewall" {
  zone_id     = local.com_zone_id
  name        = "tatkovagradina firewall"
  description = "Block scanner probes at the edge. See infra stacks/tatkovagradina/domain.tf."
  kind        = "zone"
  phase       = "http_request_firewall_custom"
  rules = [
    {
      ref         = "block_scanner_probes"
      description = "Scanner probes: dot-files, PHP, backups, config files, empty or cut-off user agents"
      expression  = local.com_probe_expression
      action      = "block"
      enabled     = true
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
      description = "Cache what the origin marks public; signed-in requests skip"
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
