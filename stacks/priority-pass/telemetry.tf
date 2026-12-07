# Telemetry for priority-pass (infra ADR-0041, priority-pass docs/adr/0001,
# docs/runbooks/product-analytics.md). The backend sends Product events to the
# Event pipeline in rybbit and errors to GlitchTip, both over the cluster
# network rather than the public Ingest path.

# The values stay in Vault (ADR-0046): this ExternalSecret copies the app's
# write key out of secret/rybbit write_keys and its DSNs out of
# secret/glitchtip, so the stack state holds only their names.
#
# dsn_priority-pass is the browser form,
# https://<key>@priority-pass.viktorbarzin.me/_t/x/<project>. The backend
# hands it to the website in GET /api/me (SENTRY_BROWSER_DSN), so browser
# errors reach the web project through the same-origin /_t/x/ tunnel. The
# server sends to its own project, priority-pass-server, with a key that only
# the cluster holds (dsn_priority-pass_server), so a server Error can be
# trusted to come from the server (infra plan 2026-12-03).

locals {
  telemetry_secret = "priority-pass-telemetry"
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
      namespace = kubernetes_namespace.priority-pass.metadata[0].name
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
            write_key   = "{{ index (fromJson .write_keys) \"priority-pass\" }}"
            sentry_dsn  = "{{ .dsn_server }}"
            browser_dsn = "{{ .dsn_browser }}"
          }
        }
      }
      data = [
        { secretKey = "write_keys", remoteRef = { key = "rybbit", property = "write_keys" } },
        { secretKey = "dsn_server", remoteRef = { key = "glitchtip", property = "dsn_priority-pass_server" } },
        { secretKey = "dsn_browser", remoteRef = { key = "glitchtip", property = "dsn_priority-pass" } },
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
