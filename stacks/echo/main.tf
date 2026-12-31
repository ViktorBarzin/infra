variable "tls_secret_name" {
  type      = string
  sensitive = true
}


locals { rg = local.restart_groups.nice_to_have } # ADR-0066: restart group and PriorityClass of this namespace

resource "kubernetes_namespace" "echo" {
  metadata {
    name = "echo"
    labels = merge({
      "istio-injection" : "disabled"
      tier = local.tiers.edge
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_deployment" "echo" {
  metadata {
    name      = "echo"
    namespace = kubernetes_namespace.echo.metadata[0].name
    labels = {
      app  = "echo"
      tier = local.tiers.edge
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "echo"
      }
    }
    template {
      metadata {
        labels = {
          app = "echo"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          image = "mendhak/http-https-echo:44"
          name  = "echo"
          port {
            container_port = 8080
          }
          port {
            container_port = 8443
          }
          # Readiness: GET / echoes the request back with 200; the app has no auth.
          readiness_probe {
            http_get {
              path = "/"
              port = 8080
            }
            initial_delay_seconds = 5
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "128Mi"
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
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

resource "kubernetes_service" "echo" {
  metadata {
    name      = "echo"
    namespace = kubernetes_namespace.echo.metadata[0].name
    labels = {
      "app" = "echo"
    }
  }

  spec {
    selector = {
      app = "echo"
    }
    port {
      name        = "http"
      port        = "80"
      target_port = "8080"
    }
  }
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # echo is a header-reflecting diagnostic — public so it's reachable for
  # forward-auth smoke-testing. Anyone visiting echo.viktorbarzin.me sees
  # exactly which X-authentik-* headers Traefik forwarded to backends.
  auth            = "public"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.echo.metadata[0].name
  name            = "echo"
  homepage_group  = "Infrastructure"
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/description" = "Header-reflecting endpoint for ingress smoke tests"
    "gethomepage.dev/icon"        = "mdi-broadcast"
  }
}

# Canary for the outage Worker's Saved pages (specs/004-saved-pages
# outcome.canary-proves-serve). A tiny nginx with one fixed page, behind an
# ingress with no forward auth, so its host class is anonymous. The page is
# fixed on purpose: a canary whose body came from the request (as the echo
# app's does) would let anyone plant HTML as the shared Saved page of a
# viktorbarzin.me host. The header x-set-response-status-code: 502 makes the
# same URL answer 502, which is the only thing a request can change.
#
# Check, from the devvm. *.viktorbarzin.me resolves to Traefik there, so pin
# the Cloudflare edge:
#   EDGE=$(dig +short @1.1.1.1 failover-canary.viktorbarzin.me | head -1)
#   PIN="--resolve failover-canary.viktorbarzin.me:443:$EDGE"
#   curl -sS -o /dev/null -w '%{http_code}\n' $PIN -H 'Accept: text/html' \
#     https://failover-canary.viktorbarzin.me/saved-canary          # 200; the Worker stores it
#   curl -sS -D - -o /dev/null $PIN -H 'Accept: text/html' \
#     -H 'x-set-response-status-code: 502' \
#     https://failover-canary.viktorbarzin.me/saved-canary          # 200, x-failover: saved
# The copy lives in one colo, so run both from the same place.
locals {
  failover_canary_conf = <<-EOT
    map $http_x_set_response_status_code $canary_fail {
      default 0;
      "502"   1;
    }
    server {
      listen 8080;
      default_type text/html;
      location = /healthz {
        default_type text/plain;
        return 200 "ok";
      }
      location = /saved-canary {
        if ($canary_fail) {
          return 502;
        }
        return 200 '<!doctype html><html><head><title>Saved page canary</title></head><body><h1>Saved page canary</h1><p>A fixed page for the outage Worker check (specs/004-saved-pages).</p></body></html>';
      }
      location / {
        return 404;
      }
    }
  EOT
}

resource "kubernetes_config_map" "failover_canary" {
  metadata {
    name      = "failover-canary"
    namespace = kubernetes_namespace.echo.metadata[0].name
  }
  data = {
    "default.conf" = local.failover_canary_conf
  }
}

resource "kubernetes_deployment" "failover_canary" {
  metadata {
    name      = "failover-canary"
    namespace = kubernetes_namespace.echo.metadata[0].name
    labels = {
      app  = "failover-canary"
      tier = local.tiers.edge
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "failover-canary"
      }
    }
    template {
      metadata {
        labels = {
          app = "failover-canary"
        }
        # Roll the pod when the config changes; nginx does not reload a
        # mounted file on its own.
        annotations = { "checksum/config" = sha256(local.failover_canary_conf) }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name              = "nginx"
          image             = "nginx:1.31.11"
          image_pull_policy = "IfNotPresent"
          port {
            container_port = 8080
          }
          volume_mount {
            name       = "conf"
            mount_path = "/etc/nginx/conf.d/default.conf"
            sub_path   = "default.conf"
            read_only  = true
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            period_seconds = 10
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "32Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }
        volume {
          name = "conf"
          config_map {
            name = kubernetes_config_map.failover_canary.metadata[0].name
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

resource "kubernetes_service" "failover_canary" {
  metadata {
    name      = "failover-canary"
    namespace = kubernetes_namespace.echo.metadata[0].name
    labels = {
      app = "failover-canary"
    }
  }
  spec {
    selector = {
      app = "failover-canary"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 8080
    }
  }
}

module "failover_canary_ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  name            = "failover-canary"
  service_name    = kubernetes_service.failover_canary.metadata[0].name
  namespace       = kubernetes_namespace.echo.metadata[0].name
  tls_secret_name = var.tls_secret_name
  # auth = "none": canary for the outage Worker; it serves one fixed page
  auth             = "none"
  dns_type         = "proxied"
  turnstile        = false
  anti_ai_scraping = false
  homepage_enabled = false
}
