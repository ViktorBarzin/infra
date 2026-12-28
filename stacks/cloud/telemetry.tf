# Telemetry for Cloud's console (infra ADR-0041, app-stack ADR-0002, cloud
# ADR-0007, docs/runbooks/product-analytics.md). The console server sends
# Product events to the Event pipeline in rybbit; the console reads the Write
# key through secret_env (console.tf). The GlitchTip DSNs come from the module
# itself (error_reports, modules/kubernetes/tanstack_app/errors.tf). The event
# pipeline's address and the environment come from the app's defaults
# (TELEMETRY_EVENTS_URL, DEPLOYMENT_ENVIRONMENT). The reconciler sends nothing.

locals {
  telemetry_secret = "cloud-telemetry"
  telemetry_secret_env = [
    { name = "TELEMETRY_WRITE_KEY", secret = local.telemetry_secret, key = "write_key" },
  ]
}

# The Write key, copied from Vault secret/rybbit write_keys by ESO, so no
# state holds it (ADR-0046).
resource "kubernetes_manifest" "telemetry" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.telemetry_secret
      namespace = module.console.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = local.telemetry_secret
        template = {
          type          = "Opaque"
          engineVersion = "v2"
          data = {
            write_key = "{{ index (fromJson .write_keys) \"cloud\" }}"
          }
        }
      }
      data = [
        { secretKey = "write_keys", remoteRef = { key = "rybbit", property = "write_keys" } },
      ]
    }
  }
}

removed {
  from = kubernetes_secret.telemetry
  lifecycle {
    destroy = false
  }
}
