# anisette — self-hosted Apple anisette-data server for SideStore/AltStore.
#
# Purpose (infra issue #40): the TripIt iOS Shell is sideloaded with SideStore
# using a free Apple ID. SideStore needs an "anisette" server to broker the
# Apple-ID auth dance; the public community anisette servers see every login,
# so we run our own. Stateless HTTP service on two INTERNAL names: SideStore
# uses https://anisette.viktorbarzin.me (valid certificate, home LANs and VPN
# only); anisette.viktorbarzin.lan stays for LAN tools.
#
# Image: fdkevin0/anisette-server-rs with its Windows ADI backend (iTunes
# CoreADI.dll run in a Unicorn emulator), speaking the same V1 (GET /) and V3
# (/v3/*) protocol as Dadoum/anisette-v3-server. It replaced Dadoum's server
# on 2026-12-05 (infra#229): Dadoum's server runs Apple's Android ADI, and since
# Oct/Nov 2026 Apple refuses Android-made anisette (GrandSlam -80045) and stopped
# provisioning new Android-ADI machines ("Machine requires provisioning..."),
# see Dadoum/anisette-v3-server#61 and #62. Windows CoreADI with the iTunes
# client identity passes GrandSlam login and trusted-device 2FA, but Apple
# refuses it the Xcode app token (-80046, tested 2026-12-05), so the stack is
# scaled to 0; see the replicas comment. --backend windows is the upstream
# choice for queryless V3 clients like SideStore (docs/compatibility.md); the
# macos backend needs clients to forward X-Apple-I-MD-RINFO, which SideStore
# and isideload do not.
# ghcr.io is pulled through the registry-VM cache on 10.0.20.10:5010.
#
# State: on startup the server provisions one V1 identity with Apple and keeps
# it in ANISETTE_STATE_DIR. V3 clients (SideStore) provision their own identity
# and keep it on the phone, so the server state is only the V1 identity: an
# emptyDir is enough. It survives container restarts; a new pod provisions
# once more. The server requires the state dir to be its own and mode 0700, so
# it points at a subdirectory it creates inside the emptyDir.

variable "tls_secret_name" {
  type      = string
  sensitive = true
}

locals { rg = local.restart_groups.nice_to_have } # ADR-0066: restart group and PriorityClass of this namespace

resource "kubernetes_namespace" "anisette" {
  metadata {
    name = "anisette"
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

resource "kubernetes_deployment" "anisette" {
  metadata {
    name      = "anisette"
    namespace = kubernetes_namespace.anisette.metadata[0].name
    labels = {
      app  = "anisette"
      tier = local.tiers.aux
    }
  }
  # A new pod provisions its V1 identity with Apple before it binds :6969.
  # wait_for_rollout=false so the apply never blocks on, and never strands out
  # of terraform state, a pod that Apple is slow to answer (mirrors
  # tts/llama-cpp). The readiness probe still gates the Service.
  wait_for_rollout = false
  spec {
    # 0 since 2026-12-05 (infra#229): Apple signs in through this server but
    # refuses the Xcode app token (-80046) that SideStore needs to sign apps,
    # from the home IP and a VPN exit alike, so the Windows iTunes identity is
    # the cause. SideStore uses ani.jkcoxson.com. Renovate holds the image.
    replicas = 0
    selector {
      match_labels = {
        app = "anisette"
      }
    }
    template {
      metadata {
        labels = {
          app = "anisette"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          # Pinned tag@digest; Renovate owns the bump.
          image = "ghcr.io/fdkevin0/anisette-server-rs:0.2.1@sha256:a8b61e1a74fc041ebba6e7a0aedcbf795c83823b63d057aab1e10af63aa663f3"
          args  = ["--backend", "windows"]
          name  = "anisette"
          port {
            name           = "http"
            container_port = 6969
          }
          env {
            name  = "ANISETTE_STATE_DIR"
            value = "/data/state"
          }
          volume_mount {
            name       = "state"
            mount_path = "/data"
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "256Mi"
            }
            limits = {
              memory = "512Mi"
            }
          }
          readiness_probe {
            http_get {
              path = "/"
              port = 6969
            }
            period_seconds        = 15
            initial_delay_seconds = 5
            timeout_seconds       = 5
          }
          liveness_probe {
            http_get {
              path = "/"
              port = 6969
            }
            period_seconds    = 30
            failure_threshold = 6
            timeout_seconds   = 5
          }
        }
        volume {
          name = "state"
          empty_dir {}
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

resource "kubernetes_service" "anisette" {
  metadata {
    name      = "anisette"
    namespace = kubernetes_namespace.anisette.metadata[0].name
    labels = {
      "app" = "anisette"
    }
  }
  spec {
    selector = {
      app = "anisette"
    }
    port {
      name        = "http"
      port        = "80"
      target_port = "6969"
    }
  }
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": SideStore is a native iOS client — it can't replay the
  # Authentik forward-auth cookie dance, so Authentik would break it (same
  # reasoning as android-emulator's adb). Internal-only: anisette.viktorbarzin.lan,
  # allow_local_access_only locks it to the LAN, and it brokers no user data of
  # ours (it just relays Apple-ID anisette data). Never publicly exposed.
  auth                    = "none"
  namespace               = kubernetes_namespace.anisette.metadata[0].name
  name                    = "anisette"
  homepage_group          = "Development & CI"
  root_domain             = "viktorbarzin.lan"
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  ssl_redirect            = false
  extra_annotations = {
    "gethomepage.dev/enabled" = "false"
  }
}

# Same server on a .me name, for SideStore on iOS: the .lan ingress above
# serves the *.viktorbarzin.me certificate, which iOS refuses for a .lan name.
# dns_type = "internal" publishes a Cloudflare A record to the internal Traefik
# LB IP, so the name resolves anywhere but routes only from home LANs, WG sites
# and VPN. allow_local_access_only is the gate, and it includes the London LAN
# (192.168.8.0/24, the rig iPhone), which reaches Sofia unmasqueraded.
module "ingress_me" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": same reason as the .lan ingress, SideStore is a native client
  # that cannot do Authentik forward-auth; the local-only allowlist is the gate.
  auth                    = "none"
  namespace               = kubernetes_namespace.anisette.metadata[0].name
  name                    = "anisette-me"
  host                    = "anisette"
  service_name            = kubernetes_service.anisette.metadata[0].name
  dns_type                = "internal"
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  extra_annotations = {
    "gethomepage.dev/enabled" = "false"
  }
}
