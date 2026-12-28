# Telemetry for the shop (infra ADR-0041, app-stack ADR-0002,
# docs/runbooks/product-analytics.md). The server sends Product events to the
# Event pipeline in rybbit, which files them under the shop's own Analytics
# site (stacks/rybbit analytics_app_site_ids); the browser script uses the
# same site through TELEMETRY_SITE_ID (main.tf). The app's defaults for
# TELEMETRY_EVENTS_URL (the in-cluster pipeline) and DEPLOYMENT_ENVIRONMENT
# (production under NODE_ENV=production) are right here, so neither is set.
# The GlitchTip DSNs come from the module itself (error_reports).

locals {
  telemetry_secret = "tatkovagradina-telemetry"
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
            write_key = "{{ index (fromJson .write_keys) \"tatkovagradina\" }}"
          }
        }
      }
      data = [
        { secretKey = "write_keys", remoteRef = { key = "rybbit", property = "write_keys" } },
      ]
    }
  }
}
