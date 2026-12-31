variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }
locals { rg = local.restart_groups.nice_to_have } # the one place this stack chooses its restart group

resource "kubernetes_namespace" "navidrome" {
  metadata {
    name = "navidrome"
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

resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "navidrome-secrets"
      namespace = "navidrome"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "navidrome-secrets"
      }
      dataFrom = [{
        extract = {
          key = "navidrome"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.navidrome]
}

resource "kubernetes_persistent_volume_claim" "data_proxmox" {
  wait_until_bound = false
  metadata {
    name      = "navidrome-data-proxmox"
    namespace = kubernetes_namespace.navidrome.metadata[0].name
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

# On the SYNOLOGY (192.168.1.13), not the Proxmox host like everything else
# here. Until 2026-09-01 this was labelled nfs-truenas anyway, because the
# module hardcoded that name whatever server the caller passed — which is how a
# 5.76 TB Synology share got reported by the health check as a 10Gi PVC "91.1%
# full". Its free space is watched by OffsiteDestinationFillingUp/AlmostFull,
# not by PVC thresholds.
# nfs_version = "4": the Synology is not affected by the Proxmox kernel NFS 4.2
# COPY hang that moved the nfs_volume default to 4.1, so it keeps negotiating 4.2.
module "nfs_music" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "navidrome-music"
  namespace          = kubernetes_namespace.navidrome.metadata[0].name
  nfs_server         = "192.168.1.13"
  nfs_version        = "4"
  nfs_path           = "/volume1/music"
  storage_class_name = "nfs-synology"
}

module "nfs_lidarr_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "navidrome-lidarr-host"
  namespace          = kubernetes_namespace.navidrome.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/servarr/lidarr"
  storage_class_name = "nfs-pve"
}

module "nfs_freedify_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "navidrome-freedify-host"
  namespace          = kubernetes_namespace.navidrome.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/freedify-music"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_deployment" "navidrome" {
  metadata {
    name      = "navidrome"
    namespace = kubernetes_namespace.navidrome.metadata[0].name
    labels = {
      app  = "navidrome"
      tier = local.tiers.aux
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "navidrome"
      }
    }
    template {
      metadata {
        labels = {
          app = "navidrome"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name  = "navidrome"
          image = "deluan/navidrome:0.65.0"
          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
          volume_mount {
            name       = "music"
            mount_path = "/music"
            read_only  = true
          }
          volume_mount {
            name       = "lidarr"
            mount_path = "/lidarr"
            read_only  = true
          }
          volume_mount {
            name       = "freedify"
            mount_path = "/freedify-music"
            read_only  = true
          }
          env {
            name  = "ND_SCANSCHEDULE"
            value = "0"
          }
          # 0.64's artwork worker (core/artwork Worker.drain) decodes each
          # cover at full size and builds a resize buffer: one large JPEG
          # peaked at 872Mi (cgroup memory.peak + pprof, 2026-10-13). It runs
          # max(2, NumCPU/2) workers with NumCPU read from the node, which
          # OOMKilled 0.64.2 at 384Mi and 1Gi while it drained the backlog
          # the 0.64 migration queued. One worker, two artwork requests, and
          # headroom for one decode. EnableArtworkPrecache does not gate
          # this worker. Idle after the drain: about 185Mi.
          env {
            name  = "ND_DEVARTWORKWORKERCONCURRENCY"
            value = "1"
          }
          env {
            name  = "ND_DEVARTWORKMAXREQUESTS"
            value = "2"
          }
          env {
            name  = "GOMEMLIMIT"
            value = "1000MiB"
          }
          port {
            name           = "http"
            container_port = 4533
            protocol       = "TCP"
          }
          # /ping: Navidrome's health endpoint, no login.
          readiness_probe {
            http_get {
              path = "/ping"
              port = 4533
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
          resources {
            requests = {
              cpu    = "15m"
              memory = "256Mi"
            }
            limits = {
              memory = "1280Mi"
            }
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.data_proxmox.metadata[0].name
          }
        }
        volume {
          name = "music"
          persistent_volume_claim {
            claim_name = module.nfs_music.claim_name
          }
        }
        volume {
          name = "lidarr"
          persistent_volume_claim {
            claim_name = module.nfs_lidarr_host.claim_name
          }
        }
        volume {
          name = "freedify"
          persistent_volume_claim {
            claim_name = module.nfs_freedify_host.claim_name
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

resource "kubernetes_service" "navidrome" {
  metadata {
    name      = "navidrome"
    namespace = kubernetes_namespace.navidrome.metadata[0].name
    labels = {
      "app" = "navidrome"
    }
  }

  spec {
    selector = {
      app = "navidrome"
    }
    port {
      port        = "80"
      target_port = "4533"
    }
  }
}
module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # Subsonic API at /rest/* is consumed by mobile clients (DSub, Symfonium,
  # play:sub) which can't follow Authentik forward-auth 302s. Navidrome's
  # own user/password auth still gates everything.
  # auth = "app": Subsonic API mobile clients (DSub, Symfonium, play:sub) use Navidrome's own user/password auth; backend manages authentication.
  auth            = "app"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.navidrome.metadata[0].name
  name            = "navidrome"
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Navidrome"
    "gethomepage.dev/description"  = "Music streaming"
    "gethomepage.dev/icon"         = "navidrome.png"
    "gethomepage.dev/group"        = "Media & Entertainment"
    "gethomepage.dev/pod-selector" = ""
    "gethomepage.dev/widget.type"  = "navidrome"
    "gethomepage.dev/widget.url"   = "http://navidrome.navidrome.svc.cluster.local"
    "gethomepage.dev/widget.user"  = "{{HOMEPAGE_VAR_NAVIDROME_USER}}"
    "gethomepage.dev/widget.token" = "{{HOMEPAGE_VAR_NAVIDROME_TOKEN}}"
    "gethomepage.dev/widget.salt"  = "{{HOMEPAGE_VAR_NAVIDROME_SALT}}"
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
