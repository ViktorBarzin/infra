# =============================================================================
# stremio-setup — stremio.viktorbarzin.me/setup/, the friends' setup page
# =============================================================================
# A page where a Friend copies our Public setup into their own Stremio account
# (terms in GLOSSARY.md, "Sharing the Stremio setup"). Static files only:
#   1. a deep link to the public AIOStreams instance with our Stream template
#      (files/setup/aiostreams-template.json, keys and private indexers removed);
#   2. Stremio's code sign-in (link.stremio.com), so the page never sees a
#      password; the key stays in browser memory and is logged out at the end;
#   3. Apply: our addons first in our order, the friend's own after them.
# All account calls go from the friend's browser to api.strem.io; this pod only
# serves files. What is public is the allowlist files/setup/public-setup.json,
# and `node --test stacks/stremio/files/setup/logic.test.mjs` fails on a key or private host.
#
# Own path on the stremio host because the main ingress puts Authentik on
# every path. Traefik picks the longer /setup prefix over the main ingress's /.
locals {
  setup_files = {
    for f in ["index.html", "app.mjs", "logic.mjs", "i18n.mjs", "public-setup.json", "aiostreams-template.json", "aiostreams-template-bg.json"] :
    f => file("${path.module}/files/setup/${f}")
  }
}

resource "kubernetes_config_map" "setup_site" {
  metadata {
    name      = "stremio-setup-site"
    namespace = local.namespace
  }
  data = local.setup_files
}

resource "kubernetes_config_map" "setup_nginx" {
  metadata {
    name      = "stremio-setup-nginx"
    namespace = local.namespace
  }
  data = {
    "default.conf" = file("${path.module}/files/setup-nginx.conf")
  }
}

resource "kubernetes_deployment" "setup" {
  metadata {
    name      = "stremio-setup"
    namespace = local.namespace
    labels    = { app = "stremio-setup", tier = local.tiers.gpu }
  }
  spec {
    # One replica: a page friends open once; a short gap during a node drain is fine.
    replicas = 1
    selector { match_labels = { app = "stremio-setup" } }
    template {
      metadata {
        labels = { app = "stremio-setup" }
        # Roll the pod when a file changes; mounted ConfigMaps update slowly.
        annotations = {
          "checksum/config" = sha256(join("", concat(
            [file("${path.module}/files/setup-nginx.conf")],
            [for k in sort(keys(local.setup_files)) : local.setup_files[k]],
          )))
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name = "nginx"
          # Same pin as cinemeta-proxy (Renovate owns it, ADR-0030).
          image             = "nginx:1.31.11"
          image_pull_policy = "IfNotPresent"

          port {
            container_port = 8080
            name           = "http"
          }

          volume_mount {
            name       = "nginx-conf"
            mount_path = "/etc/nginx/conf.d/default.conf"
            sub_path   = "default.conf"
            read_only  = true
          }
          volume_mount {
            name       = "site"
            mount_path = "/usr/share/nginx/setup"
            read_only  = true
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            period_seconds = 10
          }
          liveness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 10
            period_seconds        = 30
          }

          resources {
            # Static files; explicit so the tier-gpu LimitRange defaults don't inflate it.
            requests = {
              cpu    = "5m"
              memory = "16Mi"
            }
            limits = {
              memory = "48Mi"
            }
          }
        }

        volume {
          name = "nginx-conf"
          config_map {
            name = kubernetes_config_map.setup_nginx.metadata[0].name
          }
        }
        volume {
          name = "site"
          config_map {
            name = kubernetes_config_map.setup_site.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "setup" {
  metadata {
    name      = "stremio-setup"
    namespace = local.namespace
    labels    = { app = "stremio-setup" }
  }
  spec {
    selector = { app = "stremio-setup" }
    port {
      name        = "http"
      port        = 80
      target_port = 8080
    }
  }
}

module "setup_ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": a public page for friends who have no account here. It holds
  # no user data; the account work happens in the visitor's browser.
  auth         = "none"
  namespace    = kubernetes_namespace.stremio.metadata[0].name
  name         = "stremio-setup"
  host         = "stremio"
  ingress_path = ["/setup"]
  # The main stremio ingress owns the DNS record and the homepage tile.
  dns_type         = "none"
  homepage_enabled = false
  # Turnstile attaches only to "/" routes; say so for this carve-out too.
  turnstile             = false
  service_name          = kubernetes_service.setup.metadata[0].name
  tls_secret_name       = var.tls_secret_name
  external_monitor      = true
  external_monitor_name = "stremio-setup"
  extra_annotations = {
    "uptime.viktorbarzin.me/external-monitor-path" = "/setup/"
  }
}
