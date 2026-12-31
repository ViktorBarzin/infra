variable "tls_secret_name" {}
variable "tier" { type = string }
variable "restart_group" {
  type = object({ group = string, class = string, gpu_class = string, hub = bool, ns_labels = map(string), ns_annotations = map(string) })
}

# Github repo - https://github.com/teddysun/across/blob/master/docker/xray/README.md
# Clients:
# iOS - OneXRay - https://github.com/OneXray/OneXray
# MacOS - V2BOX


resource "kubernetes_namespace" "xray" {
  metadata {
    name = "xray"
    labels = merge({
      tier = var.tier
    }, var.restart_group.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# config.json carries the Reality private key and the client ids, so ESO
# renders it from Vault (secret/platform xray_reality_*) into a Secret. The
# values are stored as compact JSON, which the template inserts as they are.
resource "kubernetes_manifest" "xray_config" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "xray-config"
      namespace = kubernetes_namespace.xray.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name           = "xray-config"
        creationPolicy = "Owner"
        template = {
          engineVersion = "v2"
          metadata = {
            labels = {
              app = "xray"
            }
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            "config.json" = templatefile("${path.module}/xray_config.json.tpl", {
              clients             = "{{ .clients }}"
              reality_private_key = "{{ .private_key }}"
              reality_short_ids   = "{{ .short_ids }}"
            })
          }
        }
      }
      data = [
        { secretKey = "clients", remoteRef = { key = "platform", property = "xray_reality_clients" } },
        { secretKey = "private_key", remoteRef = { key = "platform", property = "xray_reality_private_key" } },
        { secretKey = "short_ids", remoteRef = { key = "platform", property = "xray_reality_short_ids" } },
      ]
    }
  }
}

resource "kubernetes_deployment" "xray" {
  metadata {
    name      = "xray"
    namespace = kubernetes_namespace.xray.metadata[0].name
    labels = {
      app  = "xray"
      tier = var.tier
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
      # The ingress-readiness audit skips it (ingress_readiness_audit.py).
      "monitoring.viktorbarzin.me/no-http-readiness" = "VPN transports (Reality, WebSocket, gRPC); no plain HTTP endpoint, job vpn-transports probes them"
    }
  }
  spec {
    replicas = 1
    strategy {
      rolling_update {
        max_surge       = "2"
        max_unavailable = "0"
      }
    }
    selector {
      match_labels = {
        app = "xray"
      }
    }
    template {
      metadata {
        labels = {
          app = "xray"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        container {
          image = "teddysun/xray:26.12.22"
          name  = "xray"
          port {
            container_port = 7443 // reality
            protocol       = "TCP"
          }
          port {
            container_port = 8443 // websocket
            protocol       = "TCP"
          }
          port {
            container_port = 9443 // gRPC
            protocol       = "TCP"
          }
          volume_mount {
            name       = "tls"
            mount_path = "/etc/xray/tls.crt"
            sub_path   = "tls.crt"
          }
          volume_mount {
            name       = "tls"
            mount_path = "/etc/xray/tls.key"
            sub_path   = "tls.key"
          }
          volume_mount {
            name       = "config"
            mount_path = "/etc/xray/config.json"
            sub_path   = "config.json"
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }

        volume {
          name = "tls"
          secret {
            secret_name = var.tls_secret_name
          }
        }
        volume {
          name = "config"
          secret {
            secret_name = kubernetes_manifest.xray_config.manifest.spec.target.name
          }
        }
        dns_config {
          option {
            name  = "ndots"
            value = "2"
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "xray" {
  metadata {
    name      = "xray"
    namespace = kubernetes_namespace.xray.metadata[0].name
    labels = {
      "app" = "xray"
    }
  }

  spec {
    selector = {
      app = "xray"
    }
    port {
      name        = "websocket"
      port        = 8443
      target_port = 8443
      protocol    = "TCP"
    }
    port {
      name        = "grpc"
      port        = 9443
      target_port = 9443
      protocol    = "TCP"
    }
  }
}

resource "kubernetes_service" "xray-reality" {
  metadata {
    name      = "xray-reality"
    namespace = kubernetes_namespace.xray.metadata[0].name
    labels = {
      "app" = "xray"
    }
    annotations = {
      "metallb.io/loadBalancerIPs" = "10.0.20.200"
      "metallb.io/allow-shared-ip" = "shared"
    }
  }

  lifecycle {
    # METALLB_LIFECYCLE_V1: MetalLB's controller writes this annotation on the
    # live object after it allocates an IP. Without the ignore, every apply
    # plans to strip it and MetalLB re-adds it — permanent drift.
    ignore_changes = [metadata[0].annotations["metallb.io/ip-allocated-from-pool"]]
  }
  spec {
    type = "LoadBalancer"
    selector = {
      app = "xray"
    }
    port {
      name     = "reality"
      port     = 7443
      protocol = "TCP"
    }
  }
}

module "ingress_ws" {
  source = "../../../../modules/kubernetes/ingress_factory"
  # VPN protocol (WebSocket transport) — native xray clients, not browsers.
  # auth = "none": VPN protocol (WebSocket transport) — native xray clients, not browsers; forward-auth incompatible.
  auth      = "none"
  dns_type  = "proxied"
  namespace = kubernetes_namespace.xray.metadata[0].name
  name      = "xray-ws"
  # No Turnstile gate: VPN transport (docs/plans/2026-10-16-turnstile-sitewide-design.md).
  turnstile = false
  # secondary/non-UI ingress: no homepage tile (dedupe sweep 2026-07-14)
  homepage_enabled = false
  service_name     = "xray"
  host             = "xray-ws"
  port             = 8443
  tls_secret_name  = var.tls_secret_name
}

module "ingress_grpc" {
  source = "../../../../modules/kubernetes/ingress_factory"
  # VPN protocol (gRPC transport) — native xray clients, not browsers.
  # auth = "none": VPN protocol (gRPC transport) — native xray clients, not browsers; forward-auth incompatible.
  auth      = "none"
  dns_type  = "proxied"
  namespace = kubernetes_namespace.xray.metadata[0].name
  name      = "xray-grpc"
  # secondary/non-UI ingress: no homepage tile (dedupe sweep 2026-07-14)
  homepage_enabled = false
  service_name     = "xray"
  host             = "xray-grpc"
  port             = 9443
  tls_secret_name  = var.tls_secret_name
  ingress_path     = ["/grpc-vpn"]
  extra_annotations = {
    "traefik.ingress.kubernetes.io/service.serversscheme" = "h2c"
  }
}

