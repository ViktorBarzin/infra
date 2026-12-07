# Telemetry for health (infra ADR-0041, health ADR-0014,
# docs/runbooks/product-analytics.md). The backend sends Product events to the
# Event pipeline in rybbit and errors to GlitchTip, both over the cluster
# network rather than the public Ingest path.

# The values stay in Vault (ADR-0046): this ExternalSecret copies the app's
# write key out of secret/rybbit write_keys and its DSNs out of
# secret/glitchtip, so the stack state holds only their names.
#
# dsn_health is the browser form,
# https://<key>@health.viktorbarzin.me/_t/x/<id>. The backend hands it to the
# website in GET /api/auth/me (SENTRY_BROWSER_DSN), so browser errors reach
# the health web project through the same-origin /_t/x/ tunnel. The server
# sends to its own project, health-server, with a key that only the cluster
# holds (dsn_health_server), so a server Error can be trusted to come from the
# server (infra plan 2026-12-03).

locals {
  telemetry_secret = "health-telemetry"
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
      namespace = kubernetes_namespace.health.metadata[0].name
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
            write_key   = "{{ index (fromJson .write_keys) \"health\" }}"
            sentry_dsn  = "{{ .dsn_server }}"
            browser_dsn = "{{ .dsn_browser }}"
          }
        }
      }
      data = [
        { secretKey = "write_keys", remoteRef = { key = "rybbit", property = "write_keys" } },
        { secretKey = "dsn_server", remoteRef = { key = "glitchtip", property = "dsn_health_server" } },
        { secretKey = "dsn_browser", remoteRef = { key = "glitchtip", property = "dsn_health" } },
      ]
    }
  }
}

# Until 2026-12-07 Terraform wrote this Secret from whole-path Vault reads.
# ESO adopted it with the same data, so Terraform forgets it without deleting it.
removed {
  from = kubernetes_secret.health_telemetry
  lifecycle {
    destroy = false
  }
}
