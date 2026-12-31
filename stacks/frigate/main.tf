variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }


locals {
  rg = local.restart_groups.user_facing # the restart group of every namespace and pod here
}

resource "kubernetes_namespace" "frigate" {
  metadata {
    name = "frigate"
    labels = merge({
      tier = local.tiers.gpu
    }, local.rg.ns_labels)
    # labels = {
    #   "istio-injection" : "enabled"
    # }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_persistent_volume_claim" "config_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "frigate-config-encrypted"
    namespace = kubernetes_namespace.frigate.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "5Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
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

module "nfs_media_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "frigate-media-host"
  namespace          = kubernetes_namespace.frigate.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/frigate/media"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_deployment" "frigate" {
  metadata {
    name      = "frigate"
    namespace = kubernetes_namespace.frigate.metadata[0].name
    labels = {
      app  = "frigate"
      tier = local.tiers.gpu
    }
    # The image tag is Terraform-owned and Renovate proposes bumps. Renovate's
    # docker versioning keeps the -tensorrt suffix, so it does not offer
    # -tensorrt-jp6 or -rocm. Frigate minors migrate frigate.db one way; back
    # it up before a manual rollback (sqlite .backup of /config/frigate.db).
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1 # Temporarily disabled due to high power consumption
    # Matches timeouts.update below. A cold -tensorrt pull (5.0 GB) took
    # 10m25s for 0.18.4; with the default 600 s deadline Kubernetes marks the
    # rollout failed mid-pull and the provider errors regardless of its own
    # 30m timeout, so the Renovate rails reverted it (infra#264).
    progress_deadline_seconds = 1800
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "frigate"
      }
    }
    template {
      metadata {
        labels = {
          app = "frigate"
        }
      }
      spec {
        priority_class_name = local.rg.gpu_class
        node_selector = {
          "nvidia.com/gpu.present" : "true"
        }
        toleration {
          key      = "nvidia.com/gpu"
          operator = "Equal"
          value    = "true"
          effect   = "NoSchedule"
        }
        container {
          # image = "ghcr.io/blakeblackshear/frigate:stable"
          # image = "ghcr.io/blakeblackshear/frigate:stable-tensorrt"
          image = "ghcr.io/blakeblackshear/frigate:0.18.4-tensorrt"
          name  = "frigate"

          resources {
            requests = {
              cpu    = "1500m"
              memory = "5Gi"
            }
            limits = {
              memory           = "10Gi"
              "nvidia.com/gpu" = "1"
              # GPU VRAM budget (ADR-0016): detector + ffmpeg decode across 12
              # processes, +NVDEC headroom for the vermont-garage camera
              # (ADR-0017). Raised 2300 -> 2800 on 2026-08-31: measured
              # steady 2611 MiB / 7-day peak 2689, so the old figure put
              # frigate permanently over contract and made it a legitimate
              # recycle target once enforcement went live.
              "viktorbarzin.me/gpumem" = "2800"
            }
          }
          env {
            name  = "FRIGATE_RTSP_PASSWORD"
            value = "password"
          }
          port {
            container_port = 5000
          }
          port {
            container_port = 8971
          }
          port {
            container_port = 8554
          }
          port {
            container_port = 8555
            protocol       = "TCP"
          }
          port {
            container_port = 8555
            protocol       = "UDP"
          }
          volume_mount {
            name       = "config"
            mount_path = "/config"
          }
          volume_mount {
            name       = "dri"
            mount_path = "/dev/dri"
          }
          volume_mount {
            name       = "dshm"
            mount_path = "/dev/shm"
          }
          volume_mount {
            name       = "media"
            mount_path = "/media/frigate"
          }
          volume_mount {
            name       = "cache-tmpfs"
            mount_path = "/tmp/cache"
          }
          # Restart pod if GPU becomes unavailable, Frigate hangs, or
          # detector falls back to CPU (inference time spikes from ~20ms to 200ms+)
          # Video decode on the GPU is watched by the FrigateVideoDecodeNotOnGPU
          # alert (stacks/monitoring, nvidia-tesla-t4-gpu.yaml), not here: its
          # usual cause is a library missing on k8s-node1, which a restart
          # does not fix, and a restart stops recording.
          liveness_probe {
            exec {
              command = ["sh", "-c", <<-EOT
                nvidia-smi > /dev/null 2>&1 || exit 1
                STATS=$(curl -sf --max-time 5 http://localhost:5000/api/stats) || exit 1
                echo "$STATS" | python3 -c "
import sys, json
stats = json.load(sys.stdin)
for name, det in stats.get('detectors', {}).items():
    speed = det.get('inference_speed', 0)
    if speed > 100:
        print(f'UNHEALTHY: detector {name} inference {speed}ms > 100ms threshold')
        sys.exit(1)
"
              EOT
              ]
            }
            initial_delay_seconds = 120
            period_seconds        = 60
            timeout_seconds       = 10
            failure_threshold     = 3
          }
          # TensorRT model loading can take several minutes. Up to 10 min: the
          # old 5 min killed frigate at 299-315 s on the 2026-12-26 and
          # 2026-12-30 cold starts while go2rtc kept restarting under load.
          startup_probe {
            http_get {
              path = "/api/version"
              port = 5000
            }
            period_seconds    = 5
            failure_threshold = 120
          }
          # Readiness: GET /api/version on 5000, the internal unauthenticated port (8971 is the one with login). The startup probe already gates TensorRT loading.
          readiness_probe {
            http_get {
              path = "/api/version"
              port = 5000
            }
            initial_delay_seconds = 5
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
          security_context {
            privileged = true
          }
        }

        volume {
          name = "config"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.config_encrypted.metadata[0].name
          }
        }
        volume {
          name = "dshm"
          empty_dir {
            medium     = "Memory"
            size_limit = "1Gi"
          }
        }
        volume {
          name = "media"
          persistent_volume_claim {
            claim_name = module.nfs_media_host.claim_name
          }
        }
        volume {
          name = "cache-tmpfs"
          empty_dir {
            medium     = "Memory"
            size_limit = "512Mi"
          }
        }
        volume {
          name = "dri"
          host_path {
            path = "/dev/dri"
            type = "Directory"
          }
        }
      }
    }
  }
  # A version bump pulls a ~2.85 GB -tensorrt layer that is cold in the GHCR
  # pull-through cache (10.0.20.10:5010). That cold pull alone has taken 8-9
  # minutes, and when the upstream stream breaks, kubelet's retry needs another
  # ~3. The provider's default 10m rollout wait is too short for that, and the
  # Renovate rails reverted 0.18.3-tensorrt for it (infra#204). The Deployment's
  # progress_deadline_seconds must be raised with it, or the deadline fires
  # first (infra#264).
  timeouts {
    create = "30m"
    update = "30m"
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

resource "kubernetes_service" "frigate" {
  metadata {
    name      = "frigate"
    namespace = kubernetes_namespace.frigate.metadata[0].name
    labels = {
      "app" = "frigate"
    }
  }

  spec {
    selector = {
      app = "frigate"
    }
    # Port 5000 has no auth and gives every caller admin rights: only the
    # homepage widget and verify jobs reach it (network policy below).
    port {
      name        = "http"
      target_port = 5000
      port        = 80
      protocol    = "TCP"
    }
    # Port 8971 enforces Frigate's roles from the headers the ingresses set.
    port {
      name        = "auth"
      target_port = 8971
      port        = 8971
      protocol    = "TCP"
    }
  }
}

resource "kubernetes_service" "frigate-rtsp" {
  metadata {
    name      = "frigate-rtsp"
    namespace = kubernetes_namespace.frigate.metadata[0].name
    labels = {
      "app" = "frigate"
    }
    annotations = {
      # Dedicated MetalLB IP for go2rtc L4 traffic (RTSP restream + WebRTC).
      # Pool 10.0.20.200-220; .200 shared, .201 Technitium, .202 KMS, .203
      # Traefik -> .204 is the first free address (CONFIRM no conflict before
      # merge). Gives HA Sofia (192.168.1.8) + LAN browsers a STABLE endpoint
      # reachable cross-VLAN, instead of the Traefik HTTP(S) ingress which
      # cannot carry RTSP/WebRTC. This is what unblocks native Frigate live in
      # HA (today only go2rtc-MSE-over-Traefik works).
      "metallb.io/loadBalancerIPs" = "10.0.20.204"
    }
  }

  lifecycle {
    # METALLB_LIFECYCLE_V1: MetalLB's controller writes this annotation on the
    # live object after it allocates an IP. Without the ignore, every apply
    # plans to strip it and MetalLB re-adds it — permanent drift.
    ignore_changes = [metadata[0].annotations["metallb.io/ip-allocated-from-pool"]]
  }
  spec {
    # Was NodePort. ETP=Local: the Frigate pod is pinned to the GPU node, so
    # MetalLB advertises .204 only from that node -> no SNAT, real client IP
    # preserved (same pattern as Traefik .203 / KMS .202).
    type                    = "LoadBalancer"
    external_traffic_policy = "Local"
    selector = {
      app = "frigate"
    }
    # item 2 - RTSP restream reachable from HA for native HLS. It needs
    # go2rtc's RTSP login (config.yml go2rtc.rtsp, Vault
    # secret/viktor#frigate_go2rtc_rtsp_password). Companion (NOT Terraform):
    # in HA -> Frigate integration set
    #   rtsp_url_template = rtsp://frigate:<password>@10.0.20.204:8554/{{ name }}
    port {
      name        = "rtsp-tcp"
      target_port = 8554
      port        = 8554
      protocol    = "TCP"
    }
    port {
      name        = "rtsp-udp"
      target_port = 8554
      port        = 8554
      protocol    = "UDP"
    }
    # item 1 - go2rtc WebRTC. Container already listens on 8555 TCP+UDP but no
    # Service exposed it, so WebRTC live in HA could never connect. Companion
    # (NOT Terraform; lives in config.yml on the frigate-config PVC):
    #   go2rtc:
    #     webrtc:
    #       candidates:
    #         - 10.0.20.204:8555
    port {
      name        = "webrtc-tcp"
      target_port = 8555
      port        = 8555
      protocol    = "TCP"
    }
    port {
      name        = "webrtc-udp"
      target_port = 8555
      port        = 8555
      protocol    = "UDP"
    }
  }
}

# Who sees which camera. Frigate's port 8971 trusts the user and group
# headers only with X-Proxy-Secret, and maps groups to roles in config.yml
# (proxy.header_map.role_map): "authentik Admins" is admin and sees every
# camera; "Home Server Admins" and "frigate-sofia" see the Sofia cameras;
# "frigate-london" sees only london_kitchen, which shows Viktor's living room
# and is for him alone (docs/architecture/london-site.md, "Day timeline").
data "vault_kv_secret_v2" "frigate" {
  mount = "secret"
  name  = "frigate"
}

locals {
  proxy_secret = data.vault_kv_secret_v2.frigate.data["proxy_auth_secret"]
}

# frigate.viktorbarzin.me: Authentik forward-auth sets the user and group
# headers, so this only adds the secret.
resource "kubernetes_manifest" "proxy_secret" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "proxy-secret"
      namespace = kubernetes_namespace.frigate.metadata[0].name
    }
    spec = {
      headers = {
        customRequestHeaders = {
          "X-Proxy-Secret" = local.proxy_secret
        }
      }
    }
  }
}

# frigate-lan: everyone on the home networks and ha-sofia get the Sofia
# role. The values replace any the client sends.
resource "kubernetes_manifest" "lan_role" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "lan-role"
      namespace = kubernetes_namespace.frigate.metadata[0].name
    }
    spec = {
      headers = {
        customRequestHeaders = {
          "X-Proxy-Secret"       = local.proxy_secret
          "X-authentik-username" = "sofia-lan"
          "X-authentik-groups"   = "frigate-sofia"
        }
      }
    }
  }
}

# frigate-london: ha-london only, for its Day timeline poll. London traffic
# reaches Traefik under each device's own address, or as 10.3.2.6 for every
# device while the Flint masquerades into the tunnel (2026-12-05 to 12-16), so
# a password is the gate and the address check is a second fence.
removed {
  from = kubernetes_secret.london_users
  lifecycle {
    destroy = false
  }
}

# The htpasswd line comes from Vault secret/frigate#ha_london_htpasswd through
# ESO, so it does not sit in the stack state.
resource "kubernetes_manifest" "london_users_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "frigate-london-users"
      namespace = kubernetes_namespace.frigate.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name     = "frigate-london-users"
        template = { type = "Opaque" }
      }
      data = [{
        secretKey = "users"
        remoteRef = { key = "frigate", property = "ha_london_htpasswd" }
      }]
    }
  }
}

resource "kubernetes_manifest" "london_ips" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "london-ips"
      namespace = kubernetes_namespace.frigate.metadata[0].name
    }
    spec = {
      ipAllowList = {
        sourceRange = ["10.3.2.6/32", "192.168.8.103/32"]
      }
    }
  }
}

resource "kubernetes_manifest" "london_auth" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "london-auth"
      namespace = kubernetes_namespace.frigate.metadata[0].name
    }
    spec = {
      basicAuth = {
        secret       = kubernetes_manifest.london_users_external_secret.manifest.metadata.name
        removeHeader = true
      }
    }
  }
}

resource "kubernetes_manifest" "london_role" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "london-role"
      namespace = kubernetes_namespace.frigate.metadata[0].name
    }
    spec = {
      headers = {
        customRequestHeaders = {
          "X-Proxy-Secret"       = local.proxy_secret
          "X-authentik-username" = "ha-london"
          "X-authentik-groups"   = "frigate-london"
        }
      }
    }
  }
}

module "ingress" {
  source            = "../../modules/kubernetes/ingress_factory"
  dns_type          = "proxied"
  namespace         = kubernetes_namespace.frigate.metadata[0].name
  name              = "frigate"
  tls_secret_name   = var.tls_secret_name
  auth              = "required"
  port              = 8971
  extra_middlewares = ["frigate-proxy-secret@kubernetescrd"]
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Frigate"
    "gethomepage.dev/description"  = "NVR & object detection"
    "gethomepage.dev/icon"         = "frigate.png"
    "gethomepage.dev/group"        = "Media & Entertainment"
    "gethomepage.dev/pod-selector" = ""
    "gethomepage.dev/widget.type"  = "frigate"
    "gethomepage.dev/widget.url"   = "http://frigate.frigate.svc.cluster.local"
  }
}

module "ingress-internal" {
  source = "../../modules/kubernetes/ingress_factory"
  # Auth disabled: HA Sofia's frigate integration has no browser SSO. With
  # auth=required, the integration gets a 302 to authentik.viktorbarzin.me on
  # every poll and reports the integration as broken. The local-only IP
  # allowlist gates it, and middleware lan-role limits it to the Sofia cameras.
  # auth = "none": HA Sofia Frigate integration has no browser SSO; local-only allowlist plus Frigate's Sofia-only role gate it.
  auth                    = "none"
  namespace               = kubernetes_namespace.frigate.metadata[0].name
  name                    = "frigate-lan"
  host                    = "frigate-lan"
  root_domain             = "viktorbarzin.lan"
  service_name            = "frigate"
  port                    = 8971
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  ssl_redirect            = false
  extra_middlewares       = ["frigate-lan-role@kubernetescrd"]
  extra_annotations = {
    "gethomepage.dev/enabled" = "false"
  }
}

module "ingress-london" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": ha-london has no browser SSO; basic auth (middleware london-auth) and an address allowlist gate it, and Frigate's role shows it only london_kitchen.
  auth              = "none"
  namespace         = kubernetes_namespace.frigate.metadata[0].name
  name              = "frigate-london"
  host              = "frigate-london"
  root_domain       = "viktorbarzin.lan"
  service_name      = "frigate"
  port              = 8971
  tls_secret_name   = var.tls_secret_name
  ssl_redirect      = false
  extra_middlewares = ["frigate-london-ips@kubernetescrd", "frigate-london-auth@kubernetescrd", "frigate-london-role@kubernetescrd"]
  extra_annotations = {
    "gethomepage.dev/enabled" = "false"
  }
}

# Frigate checks roles on its API and media, but not on the jsmpeg live view
# (nginx /live/jsmpeg/ skips the camera check), so every role could watch
# the kitchen live. Refuse that path for everyone; the Frigate UI plays the
# kitchen over go2rtc (/live/mse), where Frigate does check roles.
resource "kubernetes_manifest" "deny_all" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "deny-all"
      namespace = kubernetes_namespace.frigate.metadata[0].name
    }
    spec = {
      ipAllowList = {
        sourceRange = ["127.0.0.1/32"]
      }
    }
  }
}

resource "kubernetes_manifest" "kitchen_live_block" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "kitchen-live-block"
      namespace = kubernetes_namespace.frigate.metadata[0].name
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [{
        match       = "(Host(`frigate.viktorbarzin.me`) || Host(`frigate-lan.viktorbarzin.lan`) || Host(`frigate-london.viktorbarzin.lan`)) && PathPrefix(`/live/jsmpeg/london_kitchen`)"
        kind        = "Rule"
        priority    = 100000
        middlewares = [{ name = "deny-all", namespace = kubernetes_namespace.frigate.metadata[0].name }]
        services = [{
          name = kubernetes_service.frigate.metadata[0].name
          port = 8971
        }]
      }]
      tls = { secretName = var.tls_secret_name }
    }
  }
}

# Port 5000 is admin without a login, so only the homepage widget and the
# verify jobs (stacks/nvidia/verify.sh) may call it. Traefik reaches 8971.
# RTSP on the 10.0.20.204 load balancer needs go2rtc's login; WebRTC media
# there follows signalling that Frigate authorises. Kubelet probes
# from the node are always allowed.
resource "kubernetes_network_policy" "frigate" {
  metadata {
    name      = "frigate-ingress"
    namespace = kubernetes_namespace.frigate.metadata[0].name
  }
  spec {
    pod_selector {
      match_labels = { app = "frigate" }
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "traefik" }
        }
      }
      ports {
        port     = "8971"
        protocol = "TCP"
      }
    }
    ingress {
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "homepage" }
        }
      }
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "verify" }
        }
      }
      ports {
        port     = "5000"
        protocol = "TCP"
      }
    }
    ingress {
      ports {
        port     = "8554"
        protocol = "TCP"
      }
      ports {
        port     = "8554"
        protocol = "UDP"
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

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
