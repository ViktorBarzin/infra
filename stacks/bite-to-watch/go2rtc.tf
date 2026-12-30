# go2rtc: the live Camera view (bite-to-watch ADR 0002, spec camera.live,
# camera.fallback, camera.private). The iPad publishes its camera over WebRTC
# (WHIP) to the stream `camera`; the app forwards the offer from
# /api/device/live, so the API port stays inside the cluster. Home Assistant
# (ha-sofia, 192.168.1.8) reads the relay stream `camera_view` over RTSP from
# 10.0.20.207 and plays it over its own go2rtc; the app reads the same RTSP for face tracking and recordings. In
# fallback the app publishes the iPad's 1 s pieces to the same stream.
#
# RTSP needs the login bite-to-watch / Vault secret/bite-to-watch
# go2rtc_rtsp_password (added 2026-12-22), so other devices on the home
# network cannot watch the Child.

locals {
  go2rtc_labels = { app = "go2rtc" }
  # Dedicated MetalLB address: RTSP for HA, WebRTC media from the iPad. Free
  # since the roaming WireGuard left (docs/architecture/networking.md).
  go2rtc_lan_ip = "10.0.20.207"
}

resource "kubernetes_config_map" "go2rtc" {
  metadata {
    name      = "go2rtc"
    namespace = local.namespace
  }
  data = {
    # ${GO2RTC_RTSP_PASSWORD} is go2rtc's own environment substitution.
    "go2rtc.yaml" = <<-EOT
      api:
        listen: ":1984"
      rtsp:
        listen: ":8554"
        username: bite-to-watch
        password: $${GO2RTC_RTSP_PASSWORD}
      webrtc:
        listen: ":8555"
        candidates:
          - ${local.go2rtc_lan_ip}:8555
        # Home network only: no STUN, so the WHIP answer does not wait on it.
        ice_servers: []
      streams:
        camera:
        # Home Assistant reads this relay, not camera. A pushed source (the
        # iPad's WHIP or the app's piece forward) ends its readers when it
        # leaves, as on every tab switch; a pulled source reconnects and keeps
        # them (go2rtc producer.reconnect), so HA's picture comes back alone.
        camera_view: rtsp://bite-to-watch:$${GO2RTC_RTSP_PASSWORD}@127.0.0.1:8554/camera
      log:
        level: info
    EOT
  }
  depends_on = [module.app]
}

resource "kubernetes_deployment" "go2rtc" {
  metadata {
    name      = "go2rtc"
    namespace = local.namespace
    labels    = merge(local.go2rtc_labels, { tier = local.tiers.aux })
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = local.go2rtc_labels
    }
    template {
      metadata {
        labels = local.go2rtc_labels
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name    = "go2rtc"
          image   = "docker.io/alexxit/go2rtc:1.11.0-slim"
          command = ["go2rtc", "-config", "/config/go2rtc.yaml"]
          env {
            name = "GO2RTC_RTSP_PASSWORD"
            value_from {
              secret_key_ref {
                name = "bite-to-watch-secrets"
                key  = "GO2RTC_RTSP_PASSWORD"
              }
            }
          }
          port {
            name           = "api"
            container_port = 1984
            protocol       = "TCP"
          }
          port {
            name           = "rtsp"
            container_port = 8554
            protocol       = "TCP"
          }
          port {
            name           = "webrtc-tcp"
            container_port = 8555
            protocol       = "TCP"
          }
          port {
            name           = "webrtc-udp"
            container_port = 8555
            protocol       = "UDP"
          }
          volume_mount {
            name       = "config"
            mount_path = "/config"
            read_only  = true
          }
          readiness_probe {
            tcp_socket {
              port = 1984
            }
            period_seconds = 10
          }
          resources {
            # One 640x480 H.264 stream at 10 fps passes through without
            # transcoding; a few readers (HA, the app's decoder and recorder).
            requests = { cpu = "50m", memory = "64Mi" }
            limits   = { memory = "256Mi" }
          }
        }
        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map.go2rtc.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
    ]
  }
  # The RTSP password comes from the app's synced Vault secret.
  depends_on = [module.app]
}

# Inside the cluster: the app forwards WHIP offers to the API and reads and
# publishes RTSP.
resource "kubernetes_service" "go2rtc" {
  metadata {
    name      = "go2rtc"
    namespace = local.namespace
  }
  spec {
    selector = local.go2rtc_labels
    port {
      name        = "api"
      port        = 1984
      target_port = 1984
    }
    port {
      name        = "rtsp"
      port        = 8554
      target_port = 8554
    }
  }
}

# On the home network: HA reads RTSP, the iPad sends WebRTC media.
# ETP=Local keeps the client's own address, which WebRTC's checks need.
resource "kubernetes_service" "go2rtc_lan" {
  metadata {
    name      = "go2rtc-lan"
    namespace = local.namespace
    annotations = {
      "metallb.io/loadBalancerIPs" = local.go2rtc_lan_ip
    }
  }
  lifecycle {
    # METALLB_LIFECYCLE_V1: MetalLB writes this annotation after it allocates.
    ignore_changes = [metadata[0].annotations["metallb.io/ip-allocated-from-pool"]]
  }
  spec {
    type                    = "LoadBalancer"
    external_traffic_policy = "Local"
    selector                = local.go2rtc_labels
    port {
      name        = "rtsp"
      port        = 8554
      target_port = 8554
      protocol    = "TCP"
    }
    port {
      name        = "webrtc-tcp"
      port        = 8555
      target_port = 8555
      protocol    = "TCP"
    }
    port {
      name        = "webrtc-udp"
      port        = 8555
      target_port = 8555
      protocol    = "UDP"
    }
  }
}

# The API has no login: only the app's pods may call it. RTSP needs the
# password; WebRTC media follows an offer the app authorised.
resource "kubernetes_network_policy_v1" "go2rtc" {
  metadata {
    name      = "go2rtc-ingress"
    namespace = local.namespace
  }
  spec {
    pod_selector {
      match_labels = local.go2rtc_labels
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        pod_selector {
          match_labels = { app = "bite-to-watch" }
        }
      }
      ports {
        port     = "1984"
        protocol = "TCP"
      }
    }
    ingress {
      ports {
        port     = "8554"
        protocol = "TCP"
      }
      ports {
        port     = "8555"
        protocol = "TCP"
      }
      ports {
        port     = "8555"
        protocol = "UDP"
      }
    }
  }
}
