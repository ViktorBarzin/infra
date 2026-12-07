# The Secrets of this module come from Vault through ESO (ADR-0046), so the
# state holds no Secret value. ESO runs before dbaas in a rebuild
# (docs/runbooks/restore-full-cluster.md, phase 4), and terragrunt.hcl names
# external-secrets as a dependency.
#
# cluster-secret and mysqld-exporter were kubernetes_secret resources until
# 2026-12-07. ESO adopted them with the same data (removed blocks below).
locals {
  external_secrets = {
    # MySQL root, for mysql-v26, its backup CronJob and phpMyAdmin.
    "cluster-secret" = {
      annotations = { "reloader.stakater.com/match" = "true" }
      data        = [{ secretKey = "ROOT_PASSWORD", remoteRef = { key = "platform", property = "dbaas_root_password" } }]
      template    = {} # the Secret holds the fetched keys as they are
    }
    # The exporter's MySQL password is derived from the root password, as
    # local.mysql_exporter_password in main.tf: the first 32 hex digits of
    # sha256("mysqld-exporter/<version>/<root>").
    "mysqld-exporter" = {
      annotations = {}
      data        = [{ secretKey = "root", remoteRef = { key = "platform", property = "dbaas_root_password" } }]
      # Only the templated key: the fetched root password stays out of the Secret.
      template = {
        MYSQLD_EXPORTER_PASSWORD = "{{ printf \"mysqld-exporter/${local.mysql_exporter_version}/%s\" .root | sha256sum | trunc 32 }}"
      }
    }
    # pgAdmin's first login. pgAdmin keeps the account in its own database
    # after the first start, so a new value changes nothing there.
    "pgadmin" = {
      annotations = {}
      data        = [{ secretKey = "PGADMIN_DEFAULT_PASSWORD", remoteRef = { key = "platform", property = "dbaas_pgadmin_password" } }]
      template    = {} # the Secret holds the fetched keys as they are
    }
  }
}

resource "kubernetes_manifest" "external_secret" {
  for_each = local.external_secrets

  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = each.key
      namespace = kubernetes_namespace.dbaas.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name           = each.key
        creationPolicy = "Owner"
        template = {
          type          = "Opaque"
          engineVersion = "v2"
          # Merge keeps the fetched keys; Replace keeps only the template's.
          mergePolicy = length(each.value.template) == 0 ? "Merge" : "Replace"
          metadata    = { annotations = tomap(each.value.annotations) }
          data        = tomap(each.value.template)
        }
      }
      data = each.value.data
    }
  }
}

removed {
  from = kubernetes_secret.cluster-password
  lifecycle {
    destroy = false
  }
}

removed {
  from = kubernetes_secret.mysqld_exporter
  lifecycle {
    destroy = false
  }
}
