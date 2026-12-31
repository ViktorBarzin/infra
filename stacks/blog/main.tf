variable "tls_secret_name" {
  type      = string
  sensitive = true
}


locals { rg = local.restart_groups.nice_to_have } # ADR-0066: restart group and PriorityClass of this namespace

resource "kubernetes_namespace" "website" {
  metadata {
    name = "website"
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

resource "kubernetes_deployment" "blog" {
  metadata {
    name      = "blog"
    namespace = kubernetes_namespace.website.metadata[0].name
    labels = {
      run  = "blog"
      tier = local.tiers.aux
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        run = "blog"
      }
    }
    template {
      metadata {
        labels = {
          run = "blog"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          image = "viktorbarzin/blog:latest"
          name  = "blog"
          resources {
            limits = {
              memory = "64Mi"
            }
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
          }
          port {
            container_port = 80
          }
          # "/" is the static site, no login. The Host header picks the
          # viktorbarzin.me server block; the default block only 301s.
          readiness_probe {
            http_get {
              path = "/"
              port = 80
              http_header {
                name  = "Host"
                value = "viktorbarzin.me"
              }
            }
            initial_delay_seconds = 5
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
        }

        container {
          image = "nginx/nginx-prometheus-exporter:1.5.4"
          name  = "nginx-exporter"
          args  = ["-nginx.scrape-uri", "http://127.0.0.1:8080/nginx_status"]
          port {
            container_port = 9113
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                   # CI_SETS_IMAGE: first-party image, deployed by its own CI
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

resource "kubernetes_service" "blog" {
  metadata {
    name      = "blog"
    namespace = kubernetes_namespace.website.metadata[0].name
    labels = {
      "run" = "blog"
    }
    annotations = {
      "prometheus.io/scrape" = "true"
      "prometheus.io/path"   = "/metrics"
      "prometheus.io/port"   = "9113"
    }
  }

  spec {
    selector = {
      run = "blog"
    }
    port {
      name        = "http"
      port        = "80"
      target_port = "80"
    }
    port {
      name        = "prometheus"
      port        = "9113"
      target_port = "9113"
    }
  }
}

# The per-site Anubis instance was folded into the shared one in
# stacks/turnstile-gate on 2026-10-16; see docs/plans/2026-10-16-turnstile-sitewide-design.md.

module "ingress" {
  source    = "../../modules/kubernetes/ingress_factory"
  auth      = "none" # Anubis-fronted; PoW challenge gates bots, no Authentik
  namespace = kubernetes_namespace.website.metadata[0].name
  name      = "blog"
  # Straight to the backend since the 2026-10-16 fold: the strict Turnstile gate
  # and the shared Anubis (stacks/turnstile-gate) do the bot check.
  service_name     = kubernetes_service.blog.metadata[0].name
  port             = 80
  turnstile_strict = true
  # real-ip (sets X-Real-Ip for Anubis's cookie) is auto-attached by
  # ingress_factory for anubis-* backends — no per-site wiring needed.
  extra_middlewares = ["traefik-x402@kubernetescrd"]
  full_host         = "viktorbarzin.me"
  dns_type          = "proxied"
  tls_secret_name   = var.tls_secret_name
  anti_ai_scraping  = false # Anubis is the gatekeeper now — drop the redundant ai-bot-block forwardAuth.
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Blog"
    "gethomepage.dev/description"  = "Personal blog"
    "gethomepage.dev/icon"         = "hugo.png"
    "gethomepage.dev/group"        = "Finance & Personal"
    "gethomepage.dev/pod-selector" = ""
  }
}

# Carve-out for /net-diag.sh — a curl|bash diagnostic script for macOS.
# Anubis can't gate this path because non-JS clients (curl) can't solve PoW.
# Points at the bare blog nginx service, bypassing the Anubis proxy.
module "ingress_net_diag" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": public read-only static file (curl|bash diagnostic script). No login, no PoW.
  auth      = "none"
  namespace = kubernetes_namespace.website.metadata[0].name
  name      = "blog-net-diag"
  # secondary/non-UI ingress: no homepage tile (dedupe sweep 2026-07-14)
  homepage_enabled = false
  service_name     = kubernetes_service.blog.metadata[0].name
  port             = "80"
  ingress_path     = ["/net-diag.sh"]
  full_host        = "viktorbarzin.me"
  dns_type         = "none" # DNS already owned by the main blog ingress.
  tls_secret_name  = var.tls_secret_name
  anti_ai_scraping = false # Single static file; nothing for scrapers to mine.
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# CI retrigger v3 2026-05-16T14:06:39Z

# CI retrigger v4 2026-05-16T14:13:59Z

# CI retrigger v5 2026-05-16T23:10:38Z

# CI retrigger v6 2026-05-16T23:18:58Z
