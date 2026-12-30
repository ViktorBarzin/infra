variable "tls_secret_name" {}
variable "tier" { type = string }
# ADR-0066: the restart group of this module's namespace and pods, one entry of
# local.restart_groups from the stack root (terragrunt.hcl generates it).
variable "restart_group" {
  type = object({
    group          = string
    class          = string
    gpu_class      = string
    hub            = bool
    ns_labels      = map(string)
    ns_annotations = map(string)
  })
}
variable "nfs_server" { type = string }


module "nfs_lidarr_host" {
  source     = "../../../modules/kubernetes/nfs_volume"
  name       = "servarr-soulseek-lidarr-host"
  namespace  = "servarr"
  nfs_server = "192.168.1.127"
  nfs_path   = "/srv/nfs/servarr/lidarr"
}

resource "kubernetes_deployment" "soulseek" {
  metadata {
    name      = "soulseek"
    namespace = "servarr"
    labels = {
      app  = "soulseek"
      tier = var.tier
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "soulseek"
      }
    }
    template {
      metadata {
        labels = {
          app = "soulseek"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        container {
          image = "realies/soulseek"
          name  = "soulseek"

          port {
            name           = "soulseek"
            container_port = 6080
          }
          env {
            name  = "PUID"
            value = 1000
          }
          env {
            name  = "PGID"
            value = 1000
          }
          volume_mount {
            name       = "config"
            mount_path = "/data/.SoulseekQt"
            sub_path   = "soulseek/config"
          }
          volume_mount {
            name       = "downloads"
            mount_path = "/data/Soulseek Downloads"
            sub_path   = "soulseek/downloads"
          }
        }
        volume {
          name = "config"
          persistent_volume_claim {
            claim_name = module.nfs_lidarr_host.claim_name
          }
        }
        volume {
          name = "downloads"
          persistent_volume_claim {
            claim_name = module.nfs_lidarr_host.claim_name
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "soulseek" {
  metadata {
    name      = "soulseek"
    namespace = "servarr"
    labels = {
      app = "soulseek"
    }
  }

  spec {
    selector = {
      app = "soulseek"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 6080
    }
  }
}


module "ingress" {
  source          = "../../../modules/kubernetes/ingress_factory"
  dns_type        = "non-proxied"
  namespace       = "servarr"
  name            = "soulseek"
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  extra_annotations = {
    "gethomepage.dev/description" = "Soulseek peer-to-peer client"
  }
}
