# Android emulator — shared in-cluster Android 16 (API 36) testing instance.
# Agents drive it over adb (10.0.20.200:5555); humans watch the screen at
# https://android-emulator.viktorbarzin.lan (noVNC). The SDK + system image +
# AVD live on the PVC; the container image is just JDK + cmdline-tools + libs
# (built by GitHub Actions from docker/, see README.md).
#
# Decision record: docs/adr/0001-android-emulator-in-cluster.md
# - privileged + /dev/kvm hostPath (namespace is on the Kyverno exclude list)
# - renders on the T4 (EMULATOR_GPU=host, headless; scrcpy feeds the noVNC
#   view while a viewer is connected), 800 MiB VRAM seat

locals { rg = local.restart_groups.nice_to_have } # ADR-0066: restart group and PriorityClass of this namespace

resource "kubernetes_namespace" "android-emulator" {
  metadata {
    name = "android-emulator"
    labels = merge({
      "istio-injection" : "disabled"
      tier = local.tiers.cluster
    }, local.rg.ns_labels)
  }
  lifecycle {
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# SDK + system image + AVD + snapshots. First boot downloads ~2.5GB (≈9GB
# unpacked) into here;
# subsequent pod restarts reuse it (boot in ~1 min instead of ~15).
# DELIBERATE deviation from the proxmox-lvm backup convention: no backup
# CronJob — everything on this PVC is a regenerable download/cache (wipe the
# PVC and the next boot rebuilds it; that's also the documented recovery path).
resource "kubernetes_persistent_volume_claim" "sdk" {
  wait_until_bound = false
  metadata {
    name      = "android-emulator-sdk"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "50%"
      "resize.topolvm.io/storage_limit" = "60Gi"
    }
  }
  spec {
    access_modes = ["ReadWriteOnce"]
    # The 850 EVO SSD (VG ssd) since 2026-11-03: this cache is read-heavy
    # (13.5 r/s, 1.3 w/s) and regenerable, so it suits a single unmirrored SSD
    # and leaves the shared HDD sdc. Changing the class recreated it empty.
    storage_class_name = "proxmox-lvm-ssd"
    resources {
      requests = {
        storage = "30Gi"
      }
    }
  }
  lifecycle {
    # Autoresizer grows requests.storage up to storage_limit; PVCs can't shrink.
    ignore_changes = [spec[0].resources[0].requests]
  }
}

# The idle sleeper (idle_sleeper.sh): a Loop task (ADR-0069,
# docs/agents/loops.md) in the emulator pod, so it exists only while the
# emulator runs. A CronJob until 2026-12-30, which read the emulator through
# `kubectl exec`; the Loop reads it through the pod's own adb server.
module "loop" {
  source = "../../modules/kubernetes/loop"
  tasks = {
    android-emulator-idle-sleeper = {
      schedule = "27 * * * *"
      command  = "/bin/bash /scripts/idle_sleeper.sh"
    }
  }
}

resource "kubernetes_config_map" "idle_sleeper" {
  metadata {
    name      = "android-emulator-idle-sleeper"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
  }
  data = {
    "idle_sleeper.sh" = file("${path.module}/idle_sleeper.sh")
  }
}

# The emulator pod's own account: the idle sleeper scales its Deployment to
# zero, and that is all it may do (get and patch on that one Deployment).
resource "kubernetes_service_account" "emulator" {
  metadata {
    name      = "android-emulator"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
  }
}

resource "kubernetes_role" "emulator" {
  metadata {
    name      = "android-emulator-idle-sleeper"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
  }
  rule {
    api_groups     = ["apps"]
    resources      = ["deployments"]
    resource_names = ["android-emulator"]
    # kubectl patch reads the object before it patches it.
    verbs = ["get", "patch"]
  }
}

resource "kubernetes_role_binding" "emulator" {
  metadata {
    name      = "android-emulator-idle-sleeper"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.emulator.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.emulator.metadata[0].name
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
  }
}

resource "kubernetes_deployment" "android-emulator" {
  # Don't wait for pods (infra#357): a nice-to-have-gpu pod can stay Pending on
  # k8s-node1 until the descheduler frees memory, which would fail the apply.
  wait_for_rollout = false
  metadata {
    name      = "android-emulator"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
    labels = {
      app = "android-emulator"
    }
    annotations = {
      # The ingress-readiness audit skips it (ingress_readiness_audit.py).
      "monitoring.viktorbarzin.me/no-http-readiness" = "readiness is an exec check that Android finished booting (adb sys.boot_completed)"
    }
  }
  spec {
    # Scaled to 0 (2026-06-12): the emulator's ~4.7-core swiftshader CPU burn
    # on node3 saturated the single PVE host and starved etcd on the k8s-master
    # VM → control-plane (scheduler/controller-manager/kyverno) leader-election
    # crashloop. It is a shared TEST instance, not a 24/7 service: spin up
    # on-demand (replicas = 1) for a testing session, return to 0 when done.
    # Durable relief pending the structural etcd-protection fix (PVE CPU weight
    # / etcd WAL on SSD).
    replicas = 0
    strategy {
      type = "Recreate" # RWO PVC — old pod must release it first
    }
    selector {
      match_labels = { app = "android-emulator" }
    }
    template {
      metadata {
        labels = { app = "android-emulator" }
      }
      spec {
        priority_class_name = local.rg.gpu_class
        # The nvidia.com/gpu request below already limits scheduling to the
        # one GPU node; the toleration lets it past that node's taint.
        toleration {
          key      = "nvidia.com/gpu"
          operator = "Equal"
          value    = "true"
          effect   = "NoSchedule"
        }
        service_account_name = kubernetes_service_account.emulator.metadata[0].name
        image_pull_secrets {
          name = "registry-credentials"
        }
        init_container {
          name  = module.loop.init.name
          image = module.loop.init.image
          args  = module.loop.init.args
          volume_mount {
            name       = module.loop.volume
            mount_path = module.loop.mount_path
          }
        }
        container {
          name  = "emulator"
          image = "ghcr.io/viktorbarzin/android-emulator:${var.image_tag}"

          security_context {
            privileged = true # /dev/kvm access
          }

          env {
            # The GPU operator injects only compute,utility by default. GL/EGL
            # rendering needs the graphics libraries too.
            name  = "NVIDIA_DRIVER_CAPABILITIES"
            value = "all"
          }
          env {
            # host: headless emulator rendering GLES and Vulkan on the T4,
            # mirrored into the noVNC view by scrcpy. swiftshader: CPU
            # rendering, windowed into Xvfb. See docker/entrypoint.sh.
            name  = "EMULATOR_GPU"
            value = "host"
          }

          port {
            name           = "adb"
            container_port = 5555
          }
          port {
            name           = "novnc"
            container_port = 6080
          }

          volume_mount {
            name       = "sdk"
            mount_path = "/sdk"
          }
          volume_mount {
            name       = "kvm"
            mount_path = "/dev/kvm"
          }

          resources {
            # No CPU limit (cluster-wide rule — CFS throttling). Burstable on
            # memory: the tier-1 quota caps requests.memory at 4Gi per
            # namespace, so requests stay under it while the limit gives the
            # emulator (qemu -memory 4096 + guest overhead + Xvfb/VNC + JVM
            # sdkmanager on first boot) room to peak — same Burstable pattern
            # tiers 3/4 use deliberately.
            requests = {
              cpu    = "2"
              memory = "3Gi"
            }
            limits = {
              memory           = "8Gi"
              "nvidia.com/gpu" = "1" # T4 time-slice
              # GPU VRAM budget (ADR-0016). Measured 693 MiB peak rendering
              # on the T4 through 10 min of Chrome scrolling (2026-10-12).
              "viktorbarzin.me/gpumem" = "800"
            }
          }

          # First boot downloads the system image + cold-boots Android: allow
          # up to ~30 min before the pod is declared failed.
          startup_probe {
            exec {
              command = ["/bin/bash", "-c", "/sdk/platform-tools/adb shell getprop sys.boot_completed | grep -q 1"]
            }
            period_seconds    = 20
            failure_threshold = 90
          }
          readiness_probe {
            exec {
              command = ["/bin/bash", "-c", "/sdk/platform-tools/adb shell getprop sys.boot_completed | grep -q 1"]
            }
            period_seconds    = 30
            failure_threshold = 3
          }
          liveness_probe {
            exec {
              command = ["/bin/bash", "-c", "/sdk/platform-tools/adb shell getprop sys.boot_completed | grep -q 1"]
            }
            period_seconds    = 60
            failure_threshold = 10 # generous — don't reboot mid-test on a hiccup
          }
        }

        # The Loop: the idle sleeper, in the CronJob's kubectl image. adb comes
        # from the SDK on the PVC (read-only here).
        container {
          name    = module.loop.container_name
          image   = "bitnami/kubectl:latest@sha256:c6149e8b08dd684f5f65ddf3049c70ab6395d0c67c04943ad78ecc786c5ba8b3"
          command = module.loop.command
          port {
            name           = module.loop.port.name
            container_port = module.loop.port.number
          }
          env {
            # The adb client keeps its files under $HOME/.android.
            name  = "HOME"
            value = "/tmp"
          }
          volume_mount {
            name       = module.loop.volume
            mount_path = module.loop.mount_path
            read_only  = true
          }
          volume_mount {
            name       = "idle-sleeper"
            mount_path = "/scripts"
            read_only  = true
          }
          volume_mount {
            name       = "sdk"
            mount_path = "/sdk"
            read_only  = true
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "80Mi"
            }
            limits = {
              memory = "144Mi"
            }
          }
        }

        volume {
          name = module.loop.volume
          empty_dir {}
        }
        volume {
          name = "idle-sleeper"
          config_map {
            name = kubernetes_config_map.idle_sleeper.metadata[0].name
          }
        }
        volume {
          name = "sdk"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.sdk.metadata[0].name
          }
        }
        volume {
          name = "kvm"
          host_path {
            path = "/dev/kvm"
            type = "CharDevice"
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      # the wake gate + idle sleeper Loop own replicas (scale-to-zero on demand);
      # an apply must not resurrect or kill the emulator.
      spec[0].replicas,
      metadata[0].labels["tier"],                     # stamped by Kyverno sync-tier-label-from-namespace
      spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: first-party image, deployed by its own CI
    ]
  }
}

# adb endpoint for agents/devvms: `adb connect 10.0.20.200:5555`.
# Unauthenticated by nature — LAN-only via MetalLB, never exposed publicly.
resource "kubernetes_service" "adb" {
  metadata {
    name      = "android-emulator-adb"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
    annotations = {
      "metallb.universe.tf/loadBalancerIPs" = "10.0.20.200"
      "metallb.io/allow-shared-ip"          = "shared"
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
      app = "android-emulator"
    }
    port {
      name        = "adb"
      port        = 5555
      target_port = 5555
    }
  }
}

resource "kubernetes_service" "novnc" {
  metadata {
    name      = "android-emulator"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
    labels = {
      app = "android-emulator"
    }
  }
  spec {
    selector = {
      app = "android-emulator"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 6080
    }
  }
}

# Ingress layout, same on both hostnames: the wake gate owns `/` (visiting
# wakes a sleeping emulator), while the noVNC asset/socket paths go straight
# to the emulator service. LAN (.lan) is unauthenticated local-only for
# agents; public (.me) is Authentik-gated for humans.
locals {
  novnc_paths = [
    "/vnc.html", "/app", "/core", "/vendor",
    "/websockify", "/package.json", "/defaults.json", "/mandatory.json",
  ]
}

module "ingress-internal-gate" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": LAN-only (allow_local_access_only) wake gate + screen for
  # the shared test emulator — no user data behind it; agents need cookie-free
  # curl access and Authentik would break the noVNC websocket flow.
  auth                    = "none"
  namespace               = kubernetes_namespace.android-emulator.metadata[0].name
  name                    = "android-emulator"
  homepage_group          = "Development & CI"
  root_domain             = "viktorbarzin.lan"
  service_name            = kubernetes_service.gate.metadata[0].name
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  ssl_redirect            = false
  extra_annotations = {
    "gethomepage.dev/enabled" = "false"
  }
}

module "ingress-internal-novnc" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": LAN-only noVNC paths (see ingress-internal-gate above).
  auth                    = "none"
  namespace               = kubernetes_namespace.android-emulator.metadata[0].name
  name                    = "android-emulator-novnc"
  homepage_group          = "Development & CI"
  host                    = "android-emulator"
  root_domain             = "viktorbarzin.lan"
  service_name            = kubernetes_service.novnc.metadata[0].name
  ingress_path            = local.novnc_paths
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  ssl_redirect            = false
  # noVNC loads ~60 unbundled ES modules in parallel; the default 10/50
  # limiter 429s the tail and the loader hangs forever.
  skip_default_rate_limit = true
  extra_middlewares       = ["traefik-android-emulator-rate-limit@kubernetescrd"]
  extra_annotations = {
    "gethomepage.dev/enabled" = "false"
  }
}

# Remote (off-LAN) access — Authentik-gated at the edge; WebSockets work
# through forward-auth same-origin (proven by stacks/terminal's ttyd).
# adb (5555) deliberately stays LAN-only: it is unauthenticated.
module "ingress-public-gate" {
  source          = "../../modules/kubernetes/ingress_factory"
  auth            = "required"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.android-emulator.metadata[0].name
  name            = "android-emulator-public"
  homepage_group  = "Development & CI"
  host            = "android-emulator"
  service_name    = kubernetes_service.gate.metadata[0].name
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/description" = "Shared Android testing instance (adb + noVNC)"
    "gethomepage.dev/icon"        = "android.png"
    "gethomepage.dev/name"        = "Android Emulator"
  }
}

module "ingress-public-novnc" {
  source    = "../../modules/kubernetes/ingress_factory"
  auth      = "required"
  namespace = kubernetes_namespace.android-emulator.metadata[0].name
  name      = "android-emulator-public-novnc"
  # secondary/non-UI ingress: no homepage tile (dedupe sweep 2026-07-14)
  homepage_enabled = false
  host             = "android-emulator"
  service_name     = kubernetes_service.novnc.metadata[0].name
  ingress_path     = local.novnc_paths
  tls_secret_name  = var.tls_secret_name
  # see ingress-internal-novnc — noVNC's parallel module storm needs the
  # dedicated limiter.
  skip_default_rate_limit = true
  extra_middlewares       = ["traefik-android-emulator-rate-limit@kubernetescrd"]
}
