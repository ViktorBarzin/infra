# Telemetry for interview-prep (infra ADR-0041, interview-prep-app
# docs/adr/2026-11-10-telemetry-in-the-browser.md,
# docs/runbooks/product-analytics.md). The site has no server: nginx fills the
# write key into GET /api/telemetry when the container starts, and the browser
# sends its events to the public Ingest path on its own host. Browser errors
# use the build-time GlitchTip DSN, so there is no SENTRY_DSN here.
#
# An ExternalSecret writes the Secret from Vault (secret/rybbit write_keys), so
# no state holds the value (ADR-0046).

locals {
  telemetry_secret = "interview-prep-app-telemetry"
}

resource "kubernetes_manifest" "telemetry_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.telemetry_secret
      namespace = kubernetes_namespace.interview-prep-app.metadata[0].name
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
          type = "Opaque"
          data = {
            write_key = "{{ index (fromJson .write_keys) \"interview-prep\" }}"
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
