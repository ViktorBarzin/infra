# Telemetry for Reels (infra ADR-0041, app-stack ADR-0002, trip-reel ADR-0002,
# docs/runbooks/product-analytics.md). The web server sends Product events to
# the Event pipeline in rybbit; the module reads the Write key through
# secret_env (main.tf). The GlitchTip DSNs come from the module itself
# (error_reports, modules/kubernetes/tanstack_app/errors.tf). The Python worker
# sends nothing yet.

locals {
  telemetry_secret = "reels-telemetry"
  telemetry_env = [
    { name = "TELEMETRY_HOST", value = "http://event-pipeline.rybbit.svc.cluster.local" },
    { name = "TELEMETRY_ENVIRONMENT", value = "production" },
  ]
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
      namespace = module.app.namespace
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
            write_key = "{{ index (fromJson .write_keys) \"reels\" }}"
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
