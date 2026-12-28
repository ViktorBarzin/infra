variable "image_tag" {
  type        = string
  default     = "latest" # used only when the Deployment is created; CI sets the running tag
  description = "Image tag used when the Deployment is (re)created. The running tag is set by the Woodpecker deploy (kubectl set image)."
}
variable "postgresql_host" { type = string }
variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "cloudflare_zone_id" { type = string }

# wifi: the Device registry at devices.viktorbarzin.me (Forgejo viktor/wifi,
# ADR-0059; first built as the London Wi-Fi role manager,
# docs/plans/2026-11-22-london-network-roles-design.md). The old name
# wifi.viktorbarzin.me serves /api/ for the routers and redirects pages. Every London device is
# a guest until it has a role. People sign in here to give the device they are
# on their role, Viktor moves any device, and the London Flint long-polls
# /api/router/roles for the list (scripts/london-flint/london-roles).
#
# Vault KV secret/wifi holds better_auth_secret, oidc_client_id,
# oidc_client_secret and router_token (the Flint's bearer token, also written to
# the router by provision.sh), seeded by hand on 2026-11-22. The device registry
# (wifi specs/001-device-registry) adds, all seeded by hand before the first
# apply because ESO fails the whole ExternalSecret on a missing property:
#   router_token_london, router_token_sofia   each site-agent's bearer token
#                                              (router_token stays as London's
#                                              legacy token, formats 2 and 3)
#   registry_token_phpipam                     phpipam-import's token for
#                                              GET /api/registry/names
#   registry_token_clickhouse                  ClickHouse's token for
#                                              GET /api/registry/macs.tsv
#   mqtt_london_agent, mqtt_london_ha,         Mosquitto passwords on the site
#   mqtt_sofia_agent, mqtt_sofia_bridge        routers (provision.sh)
#   headscale_api_key                          the registry's Headscale API key
#                                              (`headscale apikeys create
#                                              --expiration 365d`). Headscale
#                                              0.29 keys are all-access, so it
#                                              lives only here.
#
# Tailnet roles (ADR-0059 phase 2): the registry pushes the Headscale policy,
# base plus Device roles, through the in-cluster API. The base comes from
# Vault secret/headscale base_policy, which stacks/headscale writes from
# acl.hujson. TAILNET_PUSH=off stops the push and leaves the last policy in
# force. Runbook: docs/runbooks/headscale-policy.md.
locals {
  # Dedicated MetalLB IP with externalTrafficPolicy Local, so the proxy sees
  # each London device's own address (nothing NATs London traffic to 10/8).
  # Every London role may reach this IP, and only this IP is the sign-in page:
  # the shared Traefik IP stays closed to guests, whose 192.168.8.0/24 source
  # would pass Traefik's local-only allowlist.
  lb_ip = "10.0.20.215"
  host  = "devices.viktorbarzin.me"
  # The app's old name. Pages there redirect to local.host, but /api/ stays
  # served without a redirect: the routers' site-agent SA_URL
  # (scripts/site-agent/site-agent.sh, scripts/london-flint/provision.sh and
  # scripts/sofia-flint/provision.sh) and London's legacy format call
  # /api/router/ on this name, and their curl does not follow redirects.
  legacy_host = "wifi.viktorbarzin.me"

  # Shared by both nginx server blocks below.
  # Browser error reports to GlitchTip's ingest endpoints, without the /_t/x
  # prefix. Traefik's ingest path in stacks/rybbit does this for every other
  # host; these names do not go through Traefik.
  proxy_glitchtip_ingest = <<-EOT
    location ~ ^/_t/x/api/[0-9]+/(envelope|store|minidump)/ {
      rewrite ^/_t/x(/.*)$ $1 break;
      proxy_pass http://glitchtip.glitchtip.svc.cluster.local;
      proxy_http_version 1.1;
      proxy_set_header Host glitchtip.glitchtip.svc.cluster.local;
      proxy_set_header X-Real-IP $remote_addr;
      proxy_set_header X-Forwarded-For $remote_addr;
      proxy_set_header X-Forwarded-Proto https;
    }
  EOT
  # Registry consumers are in-cluster only (consumer.cluster-only).
  proxy_registry_deny = <<-EOT
    location ^~ /api/registry/ {
      return 403;
    }
  EOT
  # The app itself, holding the router's 50 s long poll.
  proxy_app = <<-EOT
    proxy_pass http://wifi.wifi.svc.cluster.local:3000;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header X-Forwarded-Proto https;
    proxy_read_timeout 70s;
    proxy_buffering off;
  EOT
  proxy_tls = <<-EOT
    http2 on;
    ssl_certificate     /tls/tls.crt;
    ssl_certificate_key /tls/tls.key;
    client_max_body_size 1m;
  EOT
}

module "app" {
  source = "../../modules/kubernetes/tanstack_app"

  name         = "wifi"
  display_name = "Devices"
  host         = local.host
  # Serves /api/ on the old name for the routers. Not a public origin: the
  # routers send a bearer token, which passes the CSRF check on any host, and
  # browsers there are redirected (legacy_redirect) before they sign in.
  extra_hosts = [local.legacy_host]
  tier        = local.tiers.aux

  image     = "ghcr.io/viktorbarzin/wifi"
  image_tag = var.image_tag

  postgresql_host  = var.postgresql_host
  tls_secret_name  = var.tls_secret_name
  kube_config_path = var.kube_config_path

  # Each consumer endpoint accepts only its own token.
  app_secret_env = {
    ROUTER_TOKEN              = "router_token"
    ROUTER_TOKEN_LONDON       = "router_token_london"
    ROUTER_TOKEN_SOFIA        = "router_token_sofia"
    REGISTRY_TOKEN_PHPIPAM    = "registry_token_phpipam"
    REGISTRY_TOKEN_CLICKHOUSE = "registry_token_clickhouse"
    HEADSCALE_API_KEY         = "headscale_api_key"
  }

  extra_env = [
    { name = "HEADSCALE_API_URL", value = "http://headscale.headscale.svc.cluster.local:8080" },
    { name = "TAILNET_PUSH", value = "on" },
  ]
  # The base policy, from the stack-owned ExternalSecret below. A change
  # restarts the pod (the module's Reloader annotation names this Secret),
  # and the registry pushes the new base on its next tick.
  secret_env = [
    { name = "HEADSCALE_BASE_POLICY", secret = "headscale-base-policy", key = "base_policy" },
  ]

  # The groups are the roles: admins = london-admin (all of Sofia), users =
  # london-storage (the 192.168.1.13 share). The app maps them itself.
  users_group  = "london-storage"
  admins_group = "london-admin"
  # Admins are not members by default, so Viktor is seeded into both.
  initial_user_pks  = [data.authentik_user.viktor.id, data.authentik_user.anca.id]
  admin_user_pks    = [data.authentik_user.viktor.id]
  reader_managed_by = "infra/stacks/wifi/authentik.tf"

  # The proxy below runs in this namespace and forwards to the app. phpipam
  # (phpipam-import) and claude-sessions (ClickHouse's devices_by_mac
  # dictionary) read /api/registry/ in-cluster, the only way to reach it
  # (consumer.cluster-only).
  ingress_from_namespaces = ["traefik", "wifi", "phpipam", "claude-sessions"]

  # The Traefik ingress stays for use from Sofia; the public name points at
  # the proxy's own IP (cloudflare_dns_record.devices), which shadows the
  # wildcard. The extra_hosts ingress serves /api/ on the old name; its pages
  # redirect through legacy_redirect below.
  ingress = {
    dns_type             = "none"
    homepage_description = "Device registry: names, owners and roles"
    homepage_icon        = "mdi-wifi-lock"
    homepage_group       = "Infrastructure"
  }
}

# The tailnet base policy, copied from secret/headscale (written by
# stacks/headscale). refreshInterval 5m bounds how long an acl.hujson apply
# takes to reach the registry.
resource "kubernetes_manifest" "headscale_base_policy" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "headscale-base-policy"
      namespace = module.app.namespace
    }
    spec = {
      refreshInterval = "5m"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "headscale-base-policy"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        { secretKey = "base_policy", remoteRef = { key = "headscale", property = "base_policy" } },
      ]
    }
  }
}

# The Traefik ingress must not serve /api/registry/ either: Cloudflare tunnel
# traffic comes from 10/8, and the consumers read it in-cluster. This route
# takes the path before the app's router and refuses everyone (127.0.0.1 never
# reaches Traefik as a client). Same pattern as stacks/langfuse public_api_block.
resource "kubernetes_manifest" "deny_all" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "deny-all"
      namespace = module.app.namespace
    }
    spec = {
      ipAllowList = {
        sourceRange = ["127.0.0.1/32"]
      }
    }
  }
}

resource "kubernetes_manifest" "registry_api_block" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "registry-api-block"
      namespace = module.app.namespace
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [{
        match       = "(Host(`${local.host}`) || Host(`${local.legacy_host}`)) && PathPrefix(`/api/registry/`)"
        kind        = "Rule"
        priority    = 100000
        middlewares = [{ name = "deny-all", namespace = module.app.namespace }]
        services = [{
          name = module.app.service_name
          port = 3000
        }]
      }]
      tls = { secretName = var.tls_secret_name }
    }
  }
  depends_on = [kubernetes_manifest.deny_all]
}

# Pages on the old name redirect to the same path and query on local.host:
# 301 for a GET, 308 for anything else (Traefik `permanent`). /api/ is left to
# the module's extra_hosts ingress, unredirected, for the routers. Priority
# 9000 sits above the Ingress default (the rule's length) and below
# stacks/rybbit's /_t/ ingest routes (10000), so error reports still reach
# GlitchTip. Same pattern as stacks/tatkovagradina/demo-redirect.tf.
resource "kubernetes_manifest" "legacy_redirect" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "legacy-redirect"
      namespace = module.app.namespace
    }
    spec = {
      redirectRegex = {
        regex       = "^https?://[^/]+(.*)$"
        replacement = "https://${local.host}$${1}"
        permanent   = true
      }
    }
  }
}

resource "kubernetes_manifest" "legacy_redirect_route" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "legacy-redirect"
      namespace = module.app.namespace
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [{
        match    = "Host(`${local.legacy_host}`) && !PathPrefix(`/api/`)"
        kind     = "Rule"
        priority = 9000
        middlewares = [{
          name      = "legacy-redirect"
          namespace = module.app.namespace
        }]
        services = [{
          kind = "TraefikService"
          name = "noop@internal"
        }]
      }]
      tls = { secretName = var.tls_secret_name }
    }
  }
  depends_on = [kubernetes_manifest.legacy_redirect]
}

# --- Sign-in proxy on its own IP ---
# nginx terminates TLS with the wildcard certificate and passes the client's
# own address in X-Real-IP, which the app maps to a MAC from the Flint's lease
# table. It holds the router's 50 s long poll, so the read timeout is 70 s.
# It also forwards browser error reports under /_t/x/ to GlitchTip.
# local.host is the default server, so a request without SNI or with an
# unknown name still gets the app. The old name serves /api/ and the error
# reports, and sends every page to local.host.
resource "kubernetes_config_map" "proxy" {
  metadata {
    name      = "wifi-proxy"
    namespace = module.app.namespace
  }
  data = {
    "default.conf" = <<-EOT
      server {
        listen 8443 ssl default_server;
        server_name ${local.host};
        ${indent(2, trimspace(local.proxy_tls))}
        ${indent(2, trimspace(local.proxy_glitchtip_ingest))}
        ${indent(2, trimspace(local.proxy_registry_deny))}
        location / {
          ${indent(4, trimspace(local.proxy_app))}
        }
      }
      server {
        listen 8443 ssl;
        server_name ${local.legacy_host};
        absolute_redirect off;
        ${indent(2, trimspace(local.proxy_tls))}
        ${indent(2, trimspace(local.proxy_glitchtip_ingest))}
        ${indent(2, trimspace(local.proxy_registry_deny))}
        location /api/ {
          ${indent(4, trimspace(local.proxy_app))}
        }
        location / {
          return 308 https://${local.host}$request_uri;
        }
      }
    EOT
  }
}

resource "kubernetes_deployment" "proxy" {
  metadata {
    name      = "wifi-proxy"
    namespace = module.app.namespace
    labels    = { app = "wifi-proxy", tier = local.tiers.aux }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = { app = "wifi-proxy" }
    }
    template {
      metadata {
        labels = { app = "wifi-proxy" }
      }
      spec {
        container {
          name  = "nginx"
          image = "nginx:1.31.10"
          port {
            name           = "https"
            container_port = 8443
          }
          resources {
            requests = { cpu = "5m", memory = "16Mi" }
            limits   = { memory = "64Mi" }
          }
          readiness_probe {
            tcp_socket {
              port = 8443
            }
            period_seconds = 10
          }
          volume_mount {
            name       = "conf"
            mount_path = "/etc/nginx/conf.d"
            read_only  = true
          }
          volume_mount {
            name       = "tls"
            mount_path = "/tls"
            read_only  = true
          }
        }
        volume {
          name = "conf"
          config_map {
            name = kubernetes_config_map.proxy.metadata[0].name
          }
        }
        volume {
          name = "tls"
          secret {
            secret_name = var.tls_secret_name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "proxy" {
  metadata {
    name      = "wifi-proxy"
    namespace = module.app.namespace
    annotations = {
      "metallb.io/loadBalancerIPs" = local.lb_ip
    }
  }
  spec {
    type                    = "LoadBalancer"
    external_traffic_policy = "Local"
    selector                = { app = "wifi-proxy" }
    port {
      name        = "https"
      port        = 443
      target_port = 8443
    }
  }
  lifecycle {
    ignore_changes = [metadata[0].annotations["metallb.io/ip-allocated-from-pool"]]
  }
}

# Public A records with the private address: they resolve everywhere and route
# only from the home sites, like ingress_factory's "internal" type. The old
# name keeps its record for the routers' /api/ calls.
resource "cloudflare_dns_record" "devices" {
  name    = local.host
  content = local.lb_ip
  proxied = false
  ttl     = 1
  type    = "A"
  zone_id = var.cloudflare_zone_id
}

resource "cloudflare_dns_record" "wifi" {
  name    = "wifi"
  content = local.lb_ip
  proxied = false
  ttl     = 1
  type    = "A"
  zone_id = var.cloudflare_zone_id
}
