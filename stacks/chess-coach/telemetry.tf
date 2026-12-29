# Telemetry for chess-coach (infra ADR-0041, app-kit ADR-0002,
# docs/runbooks/product-analytics.md). The server sends Product events to the
# Event pipeline in rybbit; the module reads the Write key through secret_env
# (main.tf). The GlitchTip DSNs come from the module itself (error_reports,
# modules/kubernetes/tanstack_app/errors.tf).

locals {
  telemetry_secret = "chess-coach-telemetry"
  telemetry_env = [
    { name = "TELEMETRY_HOST", value = "http://event-pipeline.rybbit.svc.cluster.local" },
    { name = "TELEMETRY_ENVIRONMENT", value = "production" },
  ]
  telemetry_secret_env = [
    { name = "TELEMETRY_WRITE_KEY", secret = local.telemetry_secret, key = "write_key" },
  ]
}

# The Write key, copied from Vault secret/rybbit write_keys by ESO, so no
# state holds it (ADR-0046). The key "chess-coach" (added 2026-12-28) and the
# analytics_apps entry in stacks/rybbit follow docs/runbooks/product-analytics.md
# ("Add an Instrumented app").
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
            write_key = "{{ index (fromJson .write_keys) \"chess-coach\" }}"
          }
        }
      }
      data = [
        { secretKey = "write_keys", remoteRef = { key = "rybbit", property = "write_keys" } },
      ]
    }
  }
}
