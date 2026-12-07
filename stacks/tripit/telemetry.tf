# Telemetry for tripit (infra ADR-0041, tripit ADR-0076 and ADR-0077,
# docs/runbooks/product-analytics.md). The backend sends Product events to the
# Event pipeline in rybbit and errors to GlitchTip, both over the cluster
# network rather than the public Ingest path. The Deployment, the mail listener
# and every worker CronJob read this Secret through an optional env_from, so a
# missing Secret changes nothing, and Reloader restarts the long-running pods
# when it changes.
#
# An ExternalSecret writes the Secret from Vault (secret/rybbit write_keys and
# secret/glitchtip), so no state holds the values (ADR-0046).

locals {
  telemetry_secret = "tripit-telemetry"
}

# dsn_tripit is the browser form,
# https://<key>@tripit.viktorbarzin.me/_t/x/<id>. The backend hands it to the
# website in GET /api/analytics (SENTRY_BROWSER_DSN), so browser errors reach
# the tripit web project through the same-origin /_t/x/ tunnel. The server
# sends to its own project, tripit-server, with a key that only the cluster holds
# (dsn_tripit_server), so a server Error can be trusted to come from the
# server (infra plan 2026-12-03).

resource "kubernetes_manifest" "telemetry_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.telemetry_secret
      namespace = kubernetes_namespace.tripit.metadata[0].name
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
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            TELEMETRY_WRITE_KEY = "{{ index (fromJson .write_keys) \"tripit\" }}"
            SENTRY_DSN          = "{{ .dsn_server }}"
            SENTRY_BROWSER_DSN  = "{{ .dsn_browser }}"
          }
        }
      }
      data = [
        { secretKey = "write_keys", remoteRef = { key = "rybbit", property = "write_keys" } },
        { secretKey = "dsn_server", remoteRef = { key = "glitchtip", property = "dsn_tripit_server" } },
        { secretKey = "dsn_browser", remoteRef = { key = "glitchtip", property = "dsn_tripit" } },
      ]
    }
  }
}

removed {
  from = kubernetes_secret.tripit_telemetry
  lifecycle {
    destroy = false
  }
}
