variable "tls_secret_name" {
  type      = string
  sensitive = true
}


locals {
  # Restart group of this stack's namespace (ADR-0066); its pods' PriorityClass comes from the same entry.
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "homepage" {
  metadata {
    name = "homepage"
    labels = merge({
      "istio-injection" : "disabled"
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Widget credentials (ADR-0046). A widget stack writes
# "{{HOMEPAGE_VAR_<NAME>}}" into its Ingress annotation, not the value, so its
# state holds no credential. Homepage replaces the placeholder with the env var
# of that name, which comes from this Secret (envFrom in values.yaml).
locals {
  # Vault reads. Each widget reads the Vault path that its stack read before.
  # A homepage_credentials key holds a JSON object of widget credentials.
  widget_sources = {
    hc_platform        = { key = "platform", property = "homepage_credentials" }
    hc_immich          = { key = "immich", property = "homepage_credentials" }
    hc_linkwarden      = { key = "linkwarden", property = "homepage_credentials" }
    hc_nextcloud       = { key = "nextcloud", property = "homepage_credentials" }
    hc_paperless_ngx   = { key = "paperless-ngx", property = "homepage_credentials" }
    hc_calibre         = { key = "calibre", property = "homepage_credentials" }
    hc_audiobookshelf  = { key = "audiobookshelf", property = "homepage_credentials" }
    hc_navidrome       = { key = "navidrome", property = "homepage_credentials" }
    hc_changedetection = { key = "changedetection", property = "homepage_credentials" }
    hc_servarr         = { key = "servarr", property = "homepage_credentials" }
    shlink_api_key     = { key = "url", property = "api_key" }
    opnsense_key       = { key = "opnsense", property = "homepage_api_key" }
    opnsense_secret    = { key = "opnsense", property = "homepage_api_secret" }
    grafana_admin      = { key = "platform", property = "grafana_admin_password" }
  }
  # HOMEPAGE_VAR_<name> => [source, JSON keys inside the source]. The widget
  # stack that uses each one is in the comment.
  widget_vars = {
    AUTHENTIK_TOKEN      = ["hc_platform", "authentik", "token"]                # authentik
    TECHNITIUM_TOKEN     = ["hc_platform", "technitium", "token"]               # technitium
    IMMICH_TOKEN         = ["hc_immich", "immich", "token"]                     # immich
    LINKWARDEN_KEY       = ["hc_linkwarden", "linkwarden", "api_key"]           # linkwarden
    NEXTCLOUD_USERNAME   = ["hc_nextcloud", "nextcloud", "username"]            # nextcloud
    NEXTCLOUD_PASSWORD   = ["hc_nextcloud", "nextcloud", "password"]            # nextcloud
    PAPERLESS_USERNAME   = ["hc_paperless_ngx", "paperless-ngx", "username"]    # paperless-ngx
    PAPERLESS_PASSWORD   = ["hc_paperless_ngx", "paperless-ngx", "password"]    # paperless-ngx
    CALIBRE_USERNAME     = ["hc_calibre", "calibre-web", "username"]            # ebooks
    CALIBRE_PASSWORD     = ["hc_calibre", "calibre-web", "password"]            # ebooks
    AUDIOBOOKSHELF_TOKEN = ["hc_audiobookshelf", "audiobookshelf", "token"]     # ebooks
    NAVIDROME_USER       = ["hc_navidrome", "navidrome", "user"]                # navidrome
    NAVIDROME_TOKEN      = ["hc_navidrome", "navidrome", "token"]               # navidrome
    NAVIDROME_SALT       = ["hc_navidrome", "navidrome", "salt"]                # navidrome
    CHANGEDETECTION_KEY  = ["hc_changedetection", "changedetection", "api_key"] # changedetection
    PROWLARR_KEY         = ["hc_servarr", "prowlarr", "api_key"]                # servarr
    QBITTORRENT_USERNAME = ["hc_servarr", "qbittorrent", "username"]            # servarr
    QBITTORRENT_PASSWORD = ["hc_servarr", "qbittorrent", "password"]            # servarr
    SHLINK_KEY           = ["shlink_api_key"]                                   # url
    OPNSENSE_KEY         = ["opnsense_key"]                                     # reverse-proxy
    OPNSENSE_SECRET      = ["opnsense_secret"]                                  # reverse-proxy
    GRAFANA_PASSWORD     = ["grafana_admin"]                                    # monitoring
  }
}

resource "kubernetes_manifest" "widget_secrets" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "homepage-widget-secrets"
      namespace = kubernetes_namespace.homepage.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "homepage-widget-secrets"
        template = {
          engineVersion = "v2"
          # Homepage substitutes a placeholder inside the JSON text of the
          # service, then parses it. So each value is JSON-escaped here
          # (toJson, then strip the outer quotes): a backslash in a password
          # would otherwise break the parse.
          data = {
            for name, ref in local.widget_vars : "HOMEPAGE_VAR_${name}" => (
              length(ref) == 1
              ? "{{ .${ref[0]} | toJson | trimPrefix \"\\\"\" | trimSuffix \"\\\"\" }}"
              : "{{ index (.${ref[0]} | fromJson) ${join(" ", [for k in slice(ref, 1, length(ref)) : "\"${k}\""])} | toJson | trimPrefix \"\\\"\" | trimSuffix \"\\\"\" }}"
            )
          }
        }
      }
      data = [
        for name, src in local.widget_sources : {
          secretKey = name
          remoteRef = { key = src.key, property = src.property }
        }
      ]
    }
  }
}

resource "helm_release" "homepage" {
  namespace        = kubernetes_namespace.homepage.metadata[0].name
  create_namespace = false
  name             = "homepage"
  atomic           = true
  cleanup_on_fail  = true

  repository = "http://jameswynn.github.io/helm-charts"
  chart      = "homepage"
  # Pinned 2026-10-10 to the live chart (app v1.2.0) so Renovate owns the
  # version (docs/plans/2026-10-09-software-currency-design.md).
  version = "2.1.0"

  values = [
    file("${path.module}/values.yaml"),
    # bjw-s common library: top-level priorityClassName sets the pod class.
    yamlencode({ priorityClassName = local.rg.class }),
  ]

  # The pod reads homepage-widget-secrets through envFrom, so the Secret must exist first.
  depends_on = [kubernetes_manifest.widget_secrets]
}

# --- Caching proxy: nginx in front of Homepage for stale-while-revalidate on /api/ ---

resource "kubernetes_config_map" "cache_proxy" {
  metadata {
    name      = "homepage-cache-config"
    namespace = kubernetes_namespace.homepage.metadata[0].name
  }
  data = {
    "default.conf" = <<-EOT
      proxy_cache_path /tmp/cache levels=1:2 keys_zone=hp:10m max_size=500m inactive=24h;

      server {
        listen 80;
        resolver kube-dns.kube-system.svc.cluster.local valid=5s;
        set $upstream http://homepage.homepage.svc.cluster.local:3000;

        location /api/ {
          proxy_pass $upstream;
          proxy_cache hp;
          proxy_cache_valid 200 24h;
          proxy_cache_use_stale updating error timeout;
          proxy_cache_background_update on;
          proxy_cache_lock on;
          proxy_cache_key "$request_uri";
          proxy_set_header Host $host;
          proxy_next_upstream error timeout http_500 http_502 http_503;
          proxy_next_upstream_tries 3;
          add_header X-Cache-Status $upstream_cache_status;
        }

        location / {
          proxy_pass $upstream;
          proxy_set_header Host $host;
          proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
          proxy_set_header X-Forwarded-Proto $scheme;
          proxy_buffering off;
        }
      }
    EOT
  }
}

resource "kubernetes_deployment" "cache_proxy" {
  metadata {
    name      = "homepage-cache"
    namespace = kubernetes_namespace.homepage.metadata[0].name
    labels = {
      # Declared because the sync-tier-label-from-namespace Kyverno policy
      # stamps `tier` live. With no labels block at all, Terraform managed the
      # map as empty and planned to strip it on every run while the policy
      # re-added it — perma-drift, and this Deployment was one of the stacks in
      # the 2026-08-17 drift report for exactly that reason.
      tier = local.tiers.aux
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = { app = "homepage-cache" }
    }
    template {
      metadata {
        labels = { app = "homepage-cache" }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name  = "nginx"
          image = "library/nginx:alpine@sha256:15306c4d74667b1bc983f3683fd35331b2eceb1325c860df6905b568b3a0ebbb"
          port {
            container_port = 80
          }
          # /api/healthcheck is Homepage's login-free health endpoint, proxied by nginx; Homepage answers 400 unless Host is in HOMEPAGE_ALLOWED_HOSTS.
          readiness_probe {
            http_get {
              path = "/api/healthcheck"
              port = 80
              http_header {
                name  = "Host"
                value = "home.viktorbarzin.me"
              }
            }
            initial_delay_seconds = 5
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
          resources {
            requests = { cpu = "10m", memory = "64Mi" }
            limits   = { memory = "64Mi" }
          }
          volume_mount {
            name       = "config"
            mount_path = "/etc/nginx/conf.d"
          }
        }
        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map.cache_proxy.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

resource "kubernetes_service" "cache_proxy" {
  metadata {
    name      = "homepage-cache"
    namespace = kubernetes_namespace.homepage.metadata[0].name
  }
  spec {
    selector = { app = "homepage-cache" }
    port {
      port        = 80
      target_port = 80
    }
  }
}

# The per-site Anubis instance was folded into the shared one in
# stacks/turnstile-gate on 2026-10-16; see docs/plans/2026-10-16-turnstile-sitewide-design.md.

module "ingress" {
  source    = "../../modules/kubernetes/ingress_factory"
  auth      = "none" # Anubis-fronted; PoW challenge gates bots, no Authentik
  namespace = kubernetes_namespace.homepage.metadata[0].name
  name      = "homepage"
  host      = "home"
  dns_type  = "proxied"
  # Straight to the backend since the 2026-10-16 fold: the strict Turnstile gate
  # and the shared Anubis (stacks/turnstile-gate) do the bot check.
  service_name     = kubernetes_service.cache_proxy.metadata[0].name
  port             = 80
  turnstile_strict = true
  # real-ip (sets X-Real-Ip for Anubis's cookie) is auto-attached by
  # ingress_factory for anubis-* backends — no per-site wiring needed.
  extra_middlewares = ["traefik-x402@kubernetescrd"]
  tls_secret_name   = var.tls_secret_name
  anti_ai_scraping  = false
  extra_annotations = {
    "gethomepage.dev/enabled"     = "true"
    "gethomepage.dev/name"        = "Homepage"
    "gethomepage.dev/description" = "Service dashboard"
    "gethomepage.dev/group"       = "Core Platform"
    "gethomepage.dev/icon"        = "homepage.png"
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# CI retrigger v3 2026-05-16T14:06:39Z

# CI retrigger v4 2026-05-16T14:13:59Z

# CI retrigger v5 2026-05-16T23:10:38Z

# CI retrigger v6 2026-05-16T23:18:58Z
