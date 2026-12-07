# Secrets of this stack as references (ADR-0046). The values live in Vault and
# ExternalSecrets copy them into the namespace, so the state holds no value.

# The password of the pg-cluster probe role uptime_kuma_probe. Generated once;
# bump local.pg_probe_version to rotate it, which also gives
# kubernetes_job.pg_probe_role a new name, so the Job runs again and sets the
# new password on the role.
module "pg_probe" {
  source     = "../../../../modules/vault/generated_secret"
  path       = "generated/uptime-kuma/pg-probe"
  keys       = { password = { length = 32, special = false } }
  wo_version = local.pg_probe_version
}

# Moved to module.pg_probe and the ExternalSecrets below on 2026-12-07 without
# a new value: the random_password seeded Vault first, and ESO adopted both
# Secrets with the same data.
removed {
  from = random_password.pg_probe
  lifecycle {
    destroy = false
  }
}

removed {
  from = kubernetes_secret.pg_probe_role
  lifecycle {
    destroy = false
  }
}

removed {
  from = kubernetes_secret.internal_monitor_sync
  lifecycle {
    destroy = false
  }
}

locals {
  pg_probe_version = 1
  pg_probe_ref     = { key = module.pg_probe.path, property = "password" }

  # Where each generated_credential of local.internal_monitors comes from.
  internal_monitor_generated_refs = {
    pg_probe = local.pg_probe_ref
  }

  external_secrets = {
    # Read by the role Job below: the CNPG superuser login, the probe password
    # to set and the SQL that sets it.
    pg_probe_role = {
      name = "pg-probe-role"
      data = {
        PROBE_PASSWORD = local.pg_probe_ref
        ROOT_PASSWORD  = { key = "platform", property = "dbaas_postgresql_root_password" }
      }
      template_data = { "role.sql" = local.pg_probe_role_sql }
    }
    # env_from of the internal-monitor-sync CronJob.
    internal_monitor_sync = {
      name = "internal-monitor-sync"
      data = merge(
        { UPTIME_KUMA_PASSWORD = { key = "viktor", property = "uptime_kuma_admin_password" } },
        {
          for m in local.internal_monitors :
          "DB_PASSWORD_${upper(replace(m.name, "/[^A-Za-z0-9]/", "_"))}" => { key = "viktor", property = m.database_password_vault_key }
          if m.database_password_vault_key != null
        },
        {
          for m in local.internal_monitors :
          "DB_PASSWORD_${upper(replace(m.name, "/[^A-Za-z0-9]/", "_"))}" => local.internal_monitor_generated_refs[m.generated_credential]
          if try(m.generated_credential, null) != null
        },
      )
      template_data = {}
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
      name      = each.value.name
      namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
      # A new pg_probe version makes ESO sync at once, before the renamed role
      # Job reads the Secret.
      annotations = { "force-sync" = tostring(local.pg_probe_version) }
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name           = each.value.name
        creationPolicy = "Owner"
        template = merge({
          type          = "Opaque"
          engineVersion = "v2"
          mergePolicy   = "Merge"
        }, length(each.value.template_data) == 0 ? {} : { data = each.value.template_data })
      }
      data = [
        for k, ref in each.value.data : {
          secretKey = k
          remoteRef = { key = ref.key, property = ref.property }
        }
      ]
    }
  }

  depends_on = [module.pg_probe]
}

# The admin login of the two sync CronJobs.
resource "kubernetes_manifest" "admin_password" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "uptime-kuma-admin"
      namespace = kubernetes_namespace.uptime-kuma.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "uptime-kuma-admin"
      }
      data = [{
        secretKey = "UPTIME_KUMA_PASSWORD"
        remoteRef = { key = "viktor", property = "uptime_kuma_admin_password" }
      }]
    }
  }
}
