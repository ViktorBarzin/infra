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


# qBittorrent config: qBittorrent.conf, categories, RSS state and BT_backup
# fastresume files (resume storage is the file backend, not the experimental
# SQLite one). The QLockFile lockfile and ipc-socket work on NFSv4. Moved off
# the block PVC servarr-qbittorrent-data-proxmox on 2026-11-09 to free a
# proxmox-csi slot (docs/research/2026-11-09-block-volume-db-consolidation.md).
module "nfs_config_host" {
  source             = "../../../modules/kubernetes/nfs_volume"
  name               = "servarr-qbittorrent-config-host"
  namespace          = "servarr"
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/servarr/qbittorrent-config"
  storage            = "2Gi"
  storage_class_name = "nfs-pve"
}

module "nfs_downloads_host" {
  source             = "../../../modules/kubernetes/nfs_volume"
  name               = "servarr-qbittorrent-downloads-host"
  namespace          = "servarr"
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/servarr/downloads"
  storage_class_name = "nfs-pve"
}

module "nfs_audiobooks_host" {
  source             = "../../../modules/kubernetes/nfs_volume"
  name               = "servarr-qbittorrent-audiobooks-host"
  namespace          = "servarr"
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/audiobookshelf/audiobooks"
  storage_class_name = "nfs-pve"
}

module "nfs_calibre_ingest_host" {
  source             = "../../../modules/kubernetes/nfs_volume"
  name               = "servarr-qbittorrent-calibre-ingest-host"
  namespace          = "servarr"
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/calibre-web-automated/cwa-book-ingest"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_deployment" "qbittorrent" {
  metadata {
    name      = "qbittorrent"
    namespace = "servarr"
    labels = {
      app  = "qbittorrent"
      tier = var.tier
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "qbittorrent"
      }
    }
    template {
      metadata {
        labels = {
          app = "qbittorrent"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        container {
          image = "lscr.io/linuxserver/qbittorrent:5.3.1"
          name  = "qbittorrent"

          port {
            container_port = 8080
          }
          # /: the WebUI login page, served without a session.
          readiness_probe {
            http_get {
              path = "/"
              port = 8080
            }
            initial_delay_seconds = 15
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
          env {
            name  = "PUID"
            value = 1000
          }
          env {
            name  = "PGID"
            value = 1000
          }
          env {
            name  = "WEBUI_PORT"
            value = 8080
          }
          env {
            name  = "TORRENTING_PORT"
            value = 50000
          }
          volume_mount {
            name       = "data"
            mount_path = "/config"
          }
          volume_mount {
            name       = "downloads"
            mount_path = "/downloads"
          }
          volume_mount {
            name       = "audiobooks"
            mount_path = "/audiobooks"
          }
          volume_mount {
            name       = "calibre-ingest"
            mount_path = "/cwa-book-ingest"
          }
          resources {
            requests = {
              memory = "512Mi"
              cpu    = "50m"
            }
            limits = {
              memory = "1Gi"
            }
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = module.nfs_config_host.claim_name
          }
        }
        volume {
          name = "downloads"
          persistent_volume_claim {
            claim_name = module.nfs_downloads_host.claim_name
          }
        }
        volume {
          name = "audiobooks"
          persistent_volume_claim {
            claim_name = module.nfs_audiobooks_host.claim_name
          }
        }
        volume {
          name = "calibre-ingest"
          persistent_volume_claim {
            claim_name = module.nfs_calibre_ingest_host.claim_name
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

resource "kubernetes_service" "qbittorrent" {
  metadata {
    name      = "qbittorrent"
    namespace = "servarr"
    labels = {
      app = "qbittorrent"
    }
  }

  spec {
    selector = {
      app = "qbittorrent"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 8080
    }
  }
}

resource "kubernetes_service" "qbittorrent-torrenting" {
  metadata {
    name      = "qbittorrent-torrenting"
    namespace = "servarr"
    labels = {
      app = "qbittorrent-torrenting"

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
      app = "qbittorrent"
    }
    port {
      name        = "torrenting"
      port        = 50000
      target_port = 50000
    }
    port {
      name        = "torrenting-udp"
      port        = 50000
      protocol    = "UDP"
      target_port = 50000
    }
  }
}

# The qbittorrent-ratio-monitor CronJob was retired on 2026-12-27 (Viktor, R730
# disk-operations plan, docs/plans/2026-12-27-iops-ci-programme.md). It pushed
# per-tracker ratios for the MAM account, which is disabled, re-applied the queue
# preferences and reaped dead torrents. The preferences it set
# (dont_count_slow_torrents and the active limits) stay in qBittorrent.conf; a
# change in the UI now sticks. Connection state comes from the exporter below
# (qbittorrent_connected, alert QBittorrentDisconnected). The script is in git
# history if the reaper is wanted back.

module "ingress" {
  source          = "../../../modules/kubernetes/ingress_factory"
  dns_type        = "non-proxied"
  namespace       = "servarr"
  name            = "qbittorrent"
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  allowed_groups  = ["Home Server Admins", "Home Users"]
  extra_annotations = {
    "gethomepage.dev/enabled"         = "true"
    "gethomepage.dev/name"            = "qBittorrent"
    "gethomepage.dev/description"     = "BitTorrent client"
    "gethomepage.dev/icon"            = "qbittorrent.png"
    "gethomepage.dev/group"           = "Media & Entertainment"
    "gethomepage.dev/pod-selector"    = ""
    "gethomepage.dev/widget.type"     = "qbittorrent"
    "gethomepage.dev/widget.url"      = "http://qbittorrent.servarr.svc.cluster.local"
    "gethomepage.dev/widget.username" = "{{HOMEPAGE_VAR_QBITTORRENT_USERNAME}}"
    "gethomepage.dev/widget.password" = "{{HOMEPAGE_VAR_QBITTORRENT_PASSWORD}}"
  }
}

# qBittorrent Prometheus exporter.
#
# Declared 2026-09-02, applied on the fourth pipeline. Landing it took that
# many because infra CI applies only the stacks a push changed and Woodpecker
# cancels a running pipeline when the next push lands, so #1386, #1388 and
# #1390 were all killed by unrelated work while CI still reported green. The
# check that matters here is whether a pipeline which DIFFED THIS STACK passed.
#
# #1395 then failed for a reason that had nothing to do with the exporter: this
# stack carried f28e026b's pending nfs-truenas -> nfs-pve move, storageClassName
# is immutable, so the plan wanted to destroy and recreate five in-use -host
# PVCs and the pvc-protection finalizer refused. Resolved by scaling the three
# consumers to zero, letting the PVCs clear, and re-applying.
#
# The re-apply (#1397) recreated the five claims but still failed: Terraform had
# already flipped the retained PVs to nfs-pve, and a Retain PV keeps the
# claimRef of the claim it was bound to, so each new PVC was refused with
# "volume already bound to a different claim" against a stale UID. Reusing a
# retained PV needs spec.claimRef cleared so it returns to Available; after
# that the five bound in 21 seconds and the three deployments came back with
# their data intact (/downloads 349M, /audiobooks 10G). Worth knowing before
# the other 27 mounted nfs-truenas claims are migrated — see bead code-yizt.
#
# Sequencing that actually lands it, after four cancelled pipelines: scale the
# consumers to 0 and clear every PV's claimRef BEFORE pushing. The claims then
# bind the moment Terraform creates them instead of the apply sitting on
# pvc-protection finalizers, which cuts the apply from minutes to about one and
# stops it losing the race against the next unrelated push. Landing it took three pushes, which is worth recording
# because the failure mode is invisible: infra CI applies only the stacks a
# push changed, and Woodpecker cancels a running pipeline when the next push
# arrives. Pipeline #1386 (the adoption) and #1388 (the first retry) were both
# cancelled by traefik pushes, and the pipelines that did run diffed only
# traefik, so servarr was skipped and the declaration sat in master unapplied
# while CI looked green. Checking that a pipeline containing the commit passed
# is not enough here; the check is whether a pipeline that DIFFED THIS STACK
# passed.
#
# Adopted into Terraform on 2026-09-02. It was created by hand on 2026-03-25
# and had been running ever since in no state file and no commit, which is what
# StrayWorkloadDetected flagged (that detector was retired on 2026-12-06 by
# ADR-0046). Nothing about the workload was wrong, it was simply never written
# down, so this declares what is already live rather than changing it.
#
# The prometheus.io annotations on the Service are the one addition. Without
# them the exporter was serving 179 metric lines that nothing collected: there
# was no `up` series for it and no qbittorrent_* metric in Prometheus, because
# the kubernetes-service-endpoints job selects on the SERVICE annotation and the
# hand-made Service carried none. Adopting it as-is would have put a pod that
# does nothing under management, so the scrape is wired up here.
resource "kubernetes_deployment" "qbittorrent_exporter" {
  metadata {
    name      = "qbittorrent-exporter"
    namespace = "servarr"
    labels = {
      app  = "qbittorrent-exporter"
      tier = var.tier
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "qbittorrent-exporter"
      }
    }
    template {
      metadata {
        labels = {
          app = "qbittorrent-exporter"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        container {
          image = "esanchezm/prometheus-qbittorrent-exporter:v1.8.0"
          name  = "qbittorrent-exporter"

          port {
            container_port = 8000
          }
          env {
            name  = "QBITTORRENT_HOST"
            value = "qbittorrent.servarr.svc.cluster.local"
          }
          env {
            name  = "QBITTORRENT_PORT"
            value = "80"
          }
          env {
            name  = "EXPORTER_LOG_LEVEL"
            value = "INFO"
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
      }
    }
  }
  lifecycle {
    # The image is Terraform-owned (pinned above); Renovate proposes bumps.
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

resource "kubernetes_service" "qbittorrent_exporter" {
  metadata {
    name      = "qbittorrent-exporter"
    namespace = "servarr"
    labels = {
      app = "qbittorrent-exporter"
    }
    annotations = {
      "prometheus.io/scrape" = "true"
      "prometheus.io/port"   = "8000"
    }
  }

  spec {
    selector = {
      app = "qbittorrent-exporter"
    }
    port {
      name        = "metrics"
      port        = 8000
      target_port = 8000
    }
  }
}

# Adopted by delete-and-recreate rather than an import block. import blocks are
# only honoured in the ROOT module and these resources live in a child one, so
# the pair declared here was silently ignored and apply #1400 fell through to
# creating them: 'deployments.apps "qbittorrent-exporter" already exists'. The
# exporter carries no volumes and nothing was scraping it, so removing the
# hand-made objects and letting Terraform create them costs nothing and leaves
# a cleaner result than a root-module import of a resource declared here.
