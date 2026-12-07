# Telemetry for offline-reader (infra ADR-0041, offline-reader ADR-0007,
# docs/runbooks/product-analytics.md). The backend sends Product events to the
# Event pipeline in rybbit and errors to GlitchTip, both over the cluster
# network rather than the public Ingest path.

# The values stay in Vault (ADR-0046): this ExternalSecret copies the app's
# write key out of secret/rybbit write_keys and its DSNs out of
# secret/glitchtip, so the stack state holds only their names.
#
# dsn_offline-reader is the browser form,
# https://<key>@offline-reader.viktorbarzin.me/_t/x/<project>. The backend
# hands it to the PWA in GET /api/me (SENTRY_BROWSER_DSN), so browser errors
# reach the web project through the same-origin /_t/x/ tunnel. The server
# sends to its own project, offline-reader-server, with a key that only the
# cluster holds (dsn_offline-reader_server), so a server Error can be trusted
# to come from the server (infra plan 2026-12-03).

locals {
  telemetry_secret = "offline-reader-telemetry"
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
      namespace = kubernetes_namespace.offline_reader.metadata[0].name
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
            write_key   = "{{ index (fromJson .write_keys) \"offline-reader\" }}"
            sentry_dsn  = "{{ .dsn_server }}"
            browser_dsn = "{{ .dsn_browser }}"
          }
        }
      }
      data = [
        { secretKey = "write_keys", remoteRef = { key = "rybbit", property = "write_keys" } },
        { secretKey = "dsn_server", remoteRef = { key = "glitchtip", property = "dsn_offline-reader_server" } },
        { secretKey = "dsn_browser", remoteRef = { key = "glitchtip", property = "dsn_offline-reader" } },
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
