variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }


# ADR-0066/0068: the one place this stack picks its restart group.
locals {
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "tor-proxy" {
  metadata {
    name = "tor-proxy"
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

# resource "kubernetes_config_map" "tor_config" {
#   metadata {
#     name      = "tor-config"
#     namespace = "tor-proxy"
#     annotations = {
#       "reloader.stakater.com/match" = "true"
#     }
#   }

#   data = {
#     "torrc" = file("${path.module}/.torrc")
#   }
# }

resource "kubernetes_deployment" "tor-proxy" {
  metadata {
    name      = "tor-proxy"
    namespace = "tor-proxy"
    labels = {
      app  = "tor-proxy"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "RollingUpdate"
    }
    selector {
      match_labels = {
        app = "tor-proxy"
      }
    }
    template {
      metadata {
        labels = {
          app = "tor-proxy"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name = "tor-proxy"
          # dperson/torproxy (Tor 0.4.3.5, last pushed 2021) stopped working on
          # 2026-10-30: the consensus started requiring Desc=3 Microdesc=3 and
          # tor exited on every start. tor-simple tags track Tor releases
          # (osminogin/* is on the Kyverno trusted-registry allowlist).
          image = "osminogin/tor-simple:0.4.9.18@sha256:66ef601cad46f8058aaf5f5ce99844bf3ac02754696d283a71cb3e3b7caaad3d"
          # The image has SOCKS on 9050 only. Tor's own HTTPTunnelPort keeps
          # 8118 as an HTTP proxy (CONNECT only, so HTTPS targets; the old
          # privoxy also proxied plain-HTTP GETs). The image's torrc logs to a
          # file, so --Log sends it back to stdout for Loki.
          command = ["tor", "--HTTPTunnelPort", "0.0.0.0:8118", "--Log", "notice stdout"]
          port {
            name           = "http"
            container_port = 8118
            protocol       = "TCP"
          }
          port {
            name           = "tor"
            container_port = 9050
            protocol       = "TCP"
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }
          #   volume_mount {
          #     name       = "tor-config"
          #     mount_path = "/etc/tor/torrc"
          #     sub_path   = "torrc"
          #   }
        }
        # volume {
        #   name = "tor-config"
        #   config_map {
        #     name = kubernetes_config_map.tor_config.metadata[0].name
        #   }
        # }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "tor-proxy" {
  metadata {
    name      = "tor-proxy"
    namespace = "tor-proxy"
    labels = {
      "app" = "tor-proxy"
    }
  }

  spec {
    selector = {
      app = "tor-proxy"
    }
    port {
      name = "http"
      port = 8118
    }
    port {
      name = "tor"
      port = 9050
    }
  }
}

# --- TorrServer ---

resource "kubernetes_persistent_volume_claim" "torrserver_data_proxmox" {
  wait_until_bound = false
  metadata {
    name      = "tor-proxy-torrserver-data-proxmox"
    namespace = kubernetes_namespace.tor-proxy.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "5Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm"
    resources {
      requests = {
        storage = "1Gi"
      }
    }
  }
  lifecycle {
    # The autoresizer expands requests.storage up to storage_limit and
    # PVCs can't shrink. Without this, every TF apply tries to revert
    # to the spec value, K8s rejects the shrink, and the PVC ends up
    # in Terminating-but-in-use limbo.
    ignore_changes = [spec[0].resources[0].requests]
  }
}

resource "kubernetes_deployment" "torrserver" {
  metadata {
    name      = "torrserver"
    namespace = kubernetes_namespace.tor-proxy.metadata[0].name
    labels = {
      app  = "torrserver"
      tier = local.tiers.aux
      # Scale-to-zero enrollment (ADR-0022): kept for the household TV but
      # asleep when idle (usage audit 2026-12-28). Its only route for clients
      # is the torrserver.viktorbarzin.me ingress (the Service is ClusterIP;
      # torrserver-bt carries BitTorrent peers only), so a request through
      # Traefik wakes it. While parked, torrserver-bt has no endpoints.
      "sablier.enable" = "true"
      "sablier.group"  = "torrserver"
      # 5s settling delay after k8s readiness: covers Traefik endpoint-list
      # propagation so the first forwarded request never hits a 503 race.
      "sablier.ready-after" = "5s"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "torrserver"
      }
    }
    template {
      metadata {
        labels = {
          app = "torrserver"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name  = "torrserver"
          image = "ghcr.io/yourok/torrserver:MatriX.152"
          port {
            name           = "http"
            container_port = 8090
            protocol       = "TCP"
          }
          resources {
            requests = {
              cpu    = "100m"
              memory = "256Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }
          readiness_probe {
            http_get {
              path = "/echo"
              port = 8090
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }
          liveness_probe {
            http_get {
              path = "/echo"
              port = 8090
            }
            initial_delay_seconds = 15
            period_seconds        = 30
          }
          volume_mount {
            name       = "torrserver-data"
            mount_path = "/opt/ts"
          }
        }
        volume {
          name = "torrserver-data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.torrserver_data_proxmox.metadata[0].name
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
      spec[0].replicas, # SABLIER_MANAGED_REPLICAS — sablier scales 0<->1 (ADR-0022)
    ]
  }
}

resource "kubernetes_service" "torrserver" {
  metadata {
    name      = "torrserver"
    namespace = kubernetes_namespace.tor-proxy.metadata[0].name
    labels = {
      "app" = "torrserver"
    }
  }

  spec {
    selector = {
      app = "torrserver"
    }
    port {
      name        = "http"
      port        = 8090
      target_port = 8090
    }
  }
}

# Expose BT peer port for better torrent connectivity
resource "kubernetes_service" "torrserver-bt" {
  metadata {
    name      = "torrserver-bt"
    namespace = kubernetes_namespace.tor-proxy.metadata[0].name
    labels = {
      app = "torrserver-bt"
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
    type                    = "LoadBalancer"
    external_traffic_policy = "Cluster"
    selector = {
      app = "torrserver"
    }
    port {
      name        = "bt-tcp"
      port        = 5665
      target_port = 5665
      protocol    = "TCP"
    }
    port {
      name        = "bt-udp"
      port        = 5665
      target_port = 5665
      protocol    = "UDP"
    }
  }
}

module "torrserver_ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # Scale-to-zero (ADR-0022). BLOCKING, not the dynamic loading page: TV
  # TorrServer clients call its JSON and stream API, and a 200 HTML loading
  # page would break them; a held request looks like a slow start.
  sablier = {
    group    = "torrserver"
    strategy = "blocking"
  }
  namespace       = kubernetes_namespace.tor-proxy.metadata[0].name
  name            = "torrserver"
  tls_secret_name = var.tls_secret_name
  port            = "8090"
  auth            = "required"
  allowed_groups  = ["Home Server Admins", "Home Users"]
  # Internal-only: shadows the * wildcard CNAME (2026-07-09) — without an
  # explicit record this name would resolve via Cloudflare and go public.
  dns_type          = "internal"
  extra_middlewares = ["traefik-home-lans-only@kubernetescrd"]
  external_monitor  = false
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "TorrServer"
    "gethomepage.dev/description"  = "Torrent streaming server"
    "gethomepage.dev/icon"         = "torrserver.png"
    "gethomepage.dev/group"        = "Media & Entertainment"
    "gethomepage.dev/pod-selector" = ""
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# CI retrigger v3 2026-05-16T14:06:39Z
