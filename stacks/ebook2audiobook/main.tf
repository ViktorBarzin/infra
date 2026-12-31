variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }


locals { rg = local.restart_groups.nice_to_have } # ADR-0066: restart group and PriorityClass of this namespace

resource "kubernetes_namespace" "ebook2audiobook" {
  metadata {
    name = "ebook2audiobook"
    labels = merge({
      "istio-injection" : "disabled"
      tier = local.tiers.gpu
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}


module "nfs_data_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "ebook2audiobook-data-host"
  namespace          = kubernetes_namespace.ebook2audiobook.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/ebook2audiobook"
  storage_class_name = "nfs-pve"
}

module "nfs_audiblez_data_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "ebook2audiobook-audiblez-data-host"
  namespace          = kubernetes_namespace.ebook2audiobook.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/audiblez"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_deployment" "ebook2audiobook" {
  metadata {
    name      = "ebook2audiobook"
    namespace = kubernetes_namespace.ebook2audiobook.metadata[0].name
    labels = {
      app  = "ebook2audiobook"
      tier = local.tiers.gpu
    }
    annotations = {
      # The ingress-readiness audit skips it (ingress_readiness_audit.py).
      "monitoring.viktorbarzin.me/no-http-readiness" = "disabled at 0 replicas; replaced by audiblez"
    }
  }
  spec {
    replicas = 0 # Disabled - using audiblez instead
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = {
        app = "ebook2audiobook"
      }
    }

    template {
      metadata {
        labels = {
          app = "ebook2audiobook"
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
          name  = "ebook2audiobook"
          image = "athomasson2/ebook2audiobook:v26.4.28-cu128"

          tty   = true
          stdin = true

          port {
            container_port = 7860
          }

          # LD_LIBRARY_PATH needed for CUDA detection - libcudart.so is in non-standard location
          env {
            name  = "LD_LIBRARY_PATH"
            value = "/usr/local/lib/python3.12/site-packages/nvidia/cuda_runtime/lib:/usr/local/lib/python3.12/site-packages/nvidia/cudnn/lib"
          }

          volume_mount {
            mount_path = "/home/user"
            name       = "data"
          }

          resources {
            limits = {
              "nvidia.com/gpu" = "1"
              # VRAM seat (ADR-0016). MEASURED 0 MiB HELD, over the exporter's
              # entire record: an ebook2audiobook-namespace pod was Running every
              # day from 2026-03-05 to 2026-03-18 while gpu-pod-exporter scraped
              # (8-169 series per day), and
              #   count(count_over_time(gpu_pod_memory_used_bytes{namespace="ebook2audiobook"}[26w]))
              # returns no series at all. These three sit at replicas=0 and load a
              # TTS model only when someone submits a conversion, so the steady
              # state genuinely is zero and there is no larger figure to measure
              # without running a job on a card that has ~1 GiB free today.
              #
              # 400 MiB each is therefore a FLOOR, not a measured peak: it is what
              # fits when all three wake at once against the 1400 MiB of the node's
              # 14000 MiB budget that the running tenants leave unallocated
              # (3 x 400 = 1200), so none of them can be made Pending by its own
              # seat. Re-measure and re-seat from a real conversion the next time
              # one runs; the watchdog only recycles an over-budget tenant while
              # free VRAM is under its 1536 MiB floor, so a burst past 400 during
              # an idle card is allowed rather than killed.
              "viktorbarzin.me/gpumem" = "400"
            }
          }
        }

        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = module.nfs_data_host.claim_name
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


resource "kubernetes_service" "ebook2audiobook" {
  metadata {
    name      = "ebook2audiobook"
    namespace = kubernetes_namespace.ebook2audiobook.metadata[0].name
    labels = {
      "app" = "ebook2audiobook"
    }
  }

  spec {
    selector = {
      app = "ebook2audiobook"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 7860
    }
  }
}

# resource "kubernetes_deployment" "piper" {
#   metadata {
#     name      = "piper"
#     namespace = kubernetes_namespace.ebook2audiobook.metadata[0].name
#     labels = {
#       app = "piper"
#     }
#   }
#   spec {
#     replicas = 1
#     strategy {
#       type = "Recreate"
#     }

#     selector {
#       match_labels = {
#         app = "piper"
#       }
#     }

#     template {
#       metadata {
#         labels = {
#           app = "piper"
#         }
#       }

#       spec {
#         container {
#           name = "piper"
#           # image = "lscr.io/linuxserver/piper:gpu"
#           # image = "piper-tts-wyoming:latest"
#           image = "viktorbarzin/piper"
#           # image = "nvidia/cuda:12.8.1-cudnn-devel-ubuntu24.04"

#           # working_dir = "/app"
#           command = ["sleep", "3600"]

#           volume_mount {
#             mount_path = "/config"
#             name       = "data"
#           }

#           resources {
#             limits = {
#               "nvidia.com/gpu" = "1"
#             }
#           }
#           # env {
#           #   name  = "PIPER_VOICE"
#           #   value = "en_US-lessac-medium"
#           # }

#           env {
#             name  = "VOICE_MODEL"
#             value = "en_US-lessac-medium"
#           }
#           env {
#             name  = "LOG_LEVEL"
#             value = "DEBUG"
#           }
#           port {
#             name           = "web"
#             container_port = 10200
#           }
#         }

#         volume {
#           name = "data"
#           nfs {
#             server = var.nfs_server
#             path   = "/mnt/main/piper"
#           }
#         }
#       }
#     }
#   }
# }

# resource "kubernetes_service" "piper" {
#   metadata {
#     name      = "piper"
#    namespace = kubernetes_namespace.ebook2audiobook.metadata[0].name
#     labels = {
#       "app" = "piper"
#     }
#   }

#   spec {
#     selector = {
#       app = "piper"
#     }
#     port {
#       name        = "http"
#       port        = 80
#       target_port = 10200
#     }
#   }
# }


module "ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  dns_type        = "non-proxied"
  namespace       = kubernetes_namespace.ebook2audiobook.metadata[0].name
  name            = "ebook2audiobook"
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  allowed_groups  = ["Home Server Admins", "Home Users"]
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Ebook2Audiobook"
    "gethomepage.dev/description"  = "Book to audio converter"
    "gethomepage.dev/icon"         = "audiobookshelf.png"
    "gethomepage.dev/group"        = "AI & Data"
    "gethomepage.dev/pod-selector" = ""
  }
}


resource "kubernetes_deployment" "audiblez" {
  metadata {
    name      = "audiblez"
    namespace = kubernetes_namespace.ebook2audiobook.metadata[0].name
    labels = {
      app  = "audiblez"
      tier = local.tiers.gpu
    }
  }
  spec {
    replicas = 0 # Disabled - using audiblez-web instead
    selector {
      match_labels = {
        app = "audiblez"
      }
    }
    template {
      metadata {
        labels = {
          app = "audiblez"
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
          image   = "viktorbarzin/audiblez:latest"
          name    = "audiblez"
          command = ["/usr/bin/sleep", "infinity"]
          volume_mount {
            name       = "data"
            mount_path = "/mnt"
          }
          resources {
            limits = {
              "nvidia.com/gpu" = "1"
              # VRAM seat (ADR-0016). MEASURED 0 MiB HELD, over the exporter's
              # entire record: an ebook2audiobook-namespace pod was Running every
              # day from 2026-03-05 to 2026-03-18 while gpu-pod-exporter scraped
              # (8-169 series per day), and
              #   count(count_over_time(gpu_pod_memory_used_bytes{namespace="ebook2audiobook"}[26w]))
              # returns no series at all. These three sit at replicas=0 and load a
              # TTS model only when someone submits a conversion, so the steady
              # state genuinely is zero and there is no larger figure to measure
              # without running a job on a card that has ~1 GiB free today.
              #
              # 400 MiB each is therefore a FLOOR, not a measured peak: it is what
              # fits when all three wake at once against the 1400 MiB of the node's
              # 14000 MiB budget that the running tenants leave unallocated
              # (3 x 400 = 1200), so none of them can be made Pending by its own
              # seat. Re-measure and re-seat from a real conversion the next time
              # one runs; the watchdog only recycles an over-budget tenant while
              # free VRAM is under its 1536 MiB floor, so a burst past 400 during
              # an idle card is allowed rather than killed.
              "viktorbarzin.me/gpumem" = "400"
            }
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = module.nfs_audiblez_data_host.claim_name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                   # FIRST_PARTY_IMAGE: hand-built first-party image, outside Renovate
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}


# Audiblez Web UI
resource "kubernetes_deployment" "audiblez-web" {
  metadata {
    name      = "audiblez-web"
    namespace = kubernetes_namespace.ebook2audiobook.metadata[0].name
    labels = {
      app  = "audiblez-web"
      tier = local.tiers.gpu
    }
    annotations = {
      # The ingress-readiness audit skips it (ingress_readiness_audit.py).
      "monitoring.viktorbarzin.me/no-http-readiness" = "scaled to 0 for GPU node memory pressure"
    }
  }
  spec {
    replicas = 0 # Scaled down - GPU node memory pressure
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "audiblez-web"
      }
    }
    template {
      metadata {
        labels = {
          app = "audiblez-web"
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
          image             = "docker.io/viktorbarzin/audiblez-web:latest"
          image_pull_policy = "Always"
          name              = "audiblez-web"

          port {
            container_port = 8000
          }

          volume_mount {
            name       = "data"
            mount_path = "/mnt"
          }

          resources {
            limits = {
              "nvidia.com/gpu" = "1"
              # VRAM seat (ADR-0016). MEASURED 0 MiB HELD, over the exporter's
              # entire record: an ebook2audiobook-namespace pod was Running every
              # day from 2026-03-05 to 2026-03-18 while gpu-pod-exporter scraped
              # (8-169 series per day), and
              #   count(count_over_time(gpu_pod_memory_used_bytes{namespace="ebook2audiobook"}[26w]))
              # returns no series at all. These three sit at replicas=0 and load a
              # TTS model only when someone submits a conversion, so the steady
              # state genuinely is zero and there is no larger figure to measure
              # without running a job on a card that has ~1 GiB free today.
              #
              # 400 MiB each is therefore a FLOOR, not a measured peak: it is what
              # fits when all three wake at once against the 1400 MiB of the node's
              # 14000 MiB budget that the running tenants leave unallocated
              # (3 x 400 = 1200), so none of them can be made Pending by its own
              # seat. Re-measure and re-seat from a real conversion the next time
              # one runs; the watchdog only recycles an over-budget tenant while
              # free VRAM is under its 1536 MiB floor, so a burst past 400 during
              # an idle card is allowed rather than killed.
              "viktorbarzin.me/gpumem" = "400"
            }
          }

          # liveness_probe {
          #   http_get {
          #     path = "/health"
          #     port = 8000
          #   }
          #   initial_delay_seconds = 10
          #   period_seconds        = 30
          # }

          # readiness_probe {
          #   http_get {
          #     path = "/health"
          #     port = 8000
          #   }
          #   initial_delay_seconds = 5
          #   period_seconds        = 10
          # }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = module.nfs_audiblez_data_host.claim_name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                   # FIRST_PARTY_IMAGE: hand-built first-party image, outside Renovate
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

resource "kubernetes_service" "audiblez-web" {
  metadata {
    name      = "audiblez-web"
    namespace = kubernetes_namespace.ebook2audiobook.metadata[0].name
    labels = {
      "app" = "audiblez-web"
    }
  }

  spec {
    selector = {
      app = "audiblez-web"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 8000
    }
  }
}

module "audiblez-web-ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  namespace       = kubernetes_namespace.ebook2audiobook.metadata[0].name
  name            = "audiblez-web"
  host            = "audiblez"
  dns_type        = "non-proxied"
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  allowed_groups  = ["Home Server Admins", "Home Users"]
  max_body_size   = "500m" # Allow large EPUB uploads
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Audiblez"
    "gethomepage.dev/description"  = "Book to audio converter"
    "gethomepage.dev/icon"         = "audiobookshelf.png"
    "gethomepage.dev/group"        = "AI & Data"
    "gethomepage.dev/pod-selector" = ""
  }
}
