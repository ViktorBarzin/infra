variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }
variable "postgresql_host" { type = string }

resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "servarr-secrets"
      namespace = "servarr"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "servarr-secrets"
      }
      dataFrom = [{
        extract = {
          key = "servarr"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.servarr]
}


locals {
  rg = local.restart_groups.nice_to_have # namespace servarr; aiostreams is user_facing
}

resource "kubernetes_namespace" "servarr" {
  metadata {
    name = "servarr"
    labels = merge({
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}


# module "readarr" {
#   source          = "./readarr"
#   tls_secret_name = var.tls_secret_name
#   tier = local.tiers.aux
#   restart_group   = local.rg
# }

module "prowlarr" {
  source          = "./prowlarr"
  tls_secret_name = var.tls_secret_name
  tier            = local.tiers.aux
  nfs_server      = var.nfs_server
  postgresql_host = var.postgresql_host
  restart_group   = local.rg
}

module "qbittorrent" {
  source          = "./qbittorrent"
  tls_secret_name = var.tls_secret_name
  tier            = local.tiers.aux
  nfs_server      = var.nfs_server
  restart_group   = local.rg
}

# The mam-farming module (its janitor CronJob, every 30 minutes) was retired on
# 2026-12-27 (Viktor, R730 disk-operations plan): the MAM account is disabled,
# the grabber is gone, and the janitor had deleted nothing in 30 days.

module "flaresolverr" {
  source          = "./flaresolverr"
  tls_secret_name = var.tls_secret_name
  tier            = local.tiers.aux
  restart_group   = local.rg
}

# Byparr: the Cloudflare solver that still passes Turnstile while FlareSolverr
# does not (infra#401). See byparr/main.tf for why both run.
module "byparr" {
  source        = "./byparr"
  tier          = local.tiers.aux
  restart_group = local.rg
}

# module "lidarr" {
#   source          = "./lidarr"
#   tls_secret_name = var.tls_secret_name
# tier            = local.tiers.aux
#   restart_group   = local.rg
# }

# module "soulseek" {
#   source          = "./soulseek"
#   tls_secret_name = var.tls_secret_name
# tier            = local.tiers.aux
#   restart_group   = local.rg
# }

module "aiostreams" {
  source          = "./aiostreams"
  tls_secret_name = var.tls_secret_name
  tier            = local.tiers.aux
  nfs_server      = var.nfs_server
  restart_group   = local.restart_groups.user_facing
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# Adopt the qbittorrent-exporter objects declared in ./qbittorrent.
#
# These live in the ROOT module deliberately. The same two blocks were first
# written inside qbittorrent/main.tf beside the resources, where Terraform
# ignored them without an error and apply #1400 fell through to creating
# objects that already existed. import is only honoured in the root module, so
# the address has to be the fully qualified module path from here.
#
# Both objects were made by hand in March 2026 and rebuilt by hand on
# 2026-09-02 with the spec below plus the prometheus.io annotations, so these
# hand them to Terraform rather than recreating them. Safe to delete once an
# apply has run and the state has them.
import {
  to = module.qbittorrent.kubernetes_deployment.qbittorrent_exporter
  id = "servarr/qbittorrent-exporter"
}

import {
  to = module.qbittorrent.kubernetes_service.qbittorrent_exporter
  id = "servarr/qbittorrent-exporter"
}
