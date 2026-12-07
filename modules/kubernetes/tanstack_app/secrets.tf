# Secrets the Deployment reads.
#
# secret/<vault_kv_name> in Vault KV holds, seeded by hand before the first
# apply (CI's Vault role can read secret/* but not write it):
#   better_auth_secret  Better Auth's signing and encryption secret
#   oidc_client_id      the app slug, the client_id in authentik.tf
#   ...                 one property per var.app_secret_env entry
#
# Authentik generates the OIDC client secret; authentik.tf copies it to
# secret/generated/<name>/oidc. The database role password comes from the
# Vault database engine (static-creds/<vault_role>, the vault stack's
# pg_app_roles map). The approver and reader tokens are minted in authentik.tf
# and written to Vault by modules/authentik/api_token. Every value reaches the
# pod through an ExternalSecret, so no state holds one (ADR-0046); only the
# provider's copy of the client secret stays, as a Residual secret.

resource "kubernetes_manifest" "app_secrets" {
  count = length(var.app_secret_env) > 0 ? 1 : 0

  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.app_secrets_name
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = local.app_secrets_name
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        for env_name in sort(keys(var.app_secret_env)) : {
          secretKey = env_name
          remoteRef = { key = local.vault_kv_name, property = var.app_secret_env[env_name] }
        }
      ]
    }
  }
  depends_on = [kubernetes_namespace.this]
}

resource "kubernetes_manifest" "auth_secrets" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.auth_secrets_name
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = local.auth_secrets_name
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        { secretKey = "BETTER_AUTH_SECRET", remoteRef = { key = local.vault_kv_name, property = "better_auth_secret" } },
        { secretKey = "OIDC_CLIENT_ID", remoteRef = { key = local.vault_kv_name, property = "oidc_client_id" } },
        { secretKey = "OIDC_CLIENT_SECRET", remoteRef = { key = vault_kv_secret_v2.oidc.name, property = "client_secret" } },
      ]
    }
  }
  depends_on = [kubernetes_namespace.this]
}

# DB credentials from the Vault database engine. The app reads DB_PASSWORD
# from a mounted file on every new connection, so a rotation needs no restart
# (the Deployment's reloader annotation leaves this Secret out).
resource "kubernetes_manifest" "db_creds" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.db_secret_name
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = local.db_secret_name
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            DB_PASSWORD = "{{ .password }}"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/${local.vault_role}"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.this]
}

# The Authentik API tokens. modules/authentik/api_token writes each key to
# Vault, and an ExternalSecret copies it here, so no state holds it.
#   <name>-authentik-reader    AUTHENTIK_READER_TOKEN, the membership re-check
#   <name>-authentik-approver  request mode: AUTHENTIK_APPROVER_TOKEN and
#                              AUTHENTIK_USERS_GROUP_ID for the in-app approval
#                              (POST /api/v3/core/groups/<id>/add_user/)
locals {
  token_secrets = merge(
    {
      (local.reader_secret_name) = {
        path    = module.membership_reader_token.vault_path
        field   = module.membership_reader_token.vault_field
        version = module.membership_reader_token.key_version
        data    = { AUTHENTIK_READER_TOKEN = "{{ .token }}" }
      }
    },
    local.request_mode ? {
      (local.approver_secret_name) = {
        path    = module.signup.approver_token_vault_path
        field   = module.signup.approver_token_vault_field
        version = module.signup.approver_token_version
        data = {
          AUTHENTIK_APPROVER_TOKEN = "{{ .token }}"
          AUTHENTIK_USERS_GROUP_ID = module.signup.group_id
        }
      }
    } : {},
  )
}

resource "kubernetes_manifest" "token_secrets" {
  for_each = local.token_secrets

  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      # Named after its target, like modules/vault/generated_secret.
      name      = each.key
      namespace = local.namespace
      annotations = {
        # A new key in Vault makes ESO sync at once.
        "force-sync" = each.value.version
      }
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
          data          = each.value.data
        }
      }
      data = [
        { secretKey = "token", remoteRef = { key = each.value.path, property = each.value.field } },
      ]
    }
  }
  depends_on = [kubernetes_namespace.this]
}

# The Secrets that Terraform wrote before 2026-12-07. Forgotten, not deleted:
# the ExternalSecrets above take them over.
removed {
  from = kubernetes_secret.authentik_approver
  lifecycle {
    destroy = false
  }
}

removed {
  from = kubernetes_secret.authentik_reader
  lifecycle {
    destroy = false
  }
}
