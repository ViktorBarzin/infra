# Telemetry for learning (infra ADR-0041, learning ADR-0005,
# docs/runbooks/product-analytics.md). The backend sends Product events to the
# Event pipeline in rybbit and errors to GlitchTip, both over the cluster
# network rather than the public Ingest path.

# The values stay in Vault (ADR-0046): this ExternalSecret copies the app's
# write key out of secret/rybbit write_keys and its DSNs out of
# secret/glitchtip, so the stack state holds only their names.
#
# dsn_learning is the browser form,
# https://<key>@learn.viktorbarzin.me/_t/x/<project>. The backend uses the same
# key and project against the in-cluster Service, so the template rewrites it
# to http://<key>@glitchtip.glitchtip.svc.cluster.local/<project>.

locals {
  telemetry_secret = "learning-telemetry"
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
      namespace = kubernetes_namespace.learning.metadata[0].name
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
            write_key  = "{{ index (fromJson .write_keys) \"learning\" }}"
            sentry_dsn = "{{ regexReplaceAll \"^https://([^@]+)@.*/([0-9]+)$\" .dsn_browser \"http://$${1}@glitchtip.glitchtip.svc.cluster.local/$${2}\" }}"
          }
        }
      }
      data = [
        { secretKey = "write_keys", remoteRef = { key = "rybbit", property = "write_keys" } },
        { secretKey = "dsn_browser", remoteRef = { key = "glitchtip", property = "dsn_learning" } },
      ]
    }
  }
}

# Until 2026-12-07 Terraform wrote this Secret from whole-path Vault reads.
# ESO adopted it with the same data, so Terraform forgets it without deleting it.
removed {
  from = kubernetes_secret.telemetry
  lifecycle {
    destroy = false
  }
}
