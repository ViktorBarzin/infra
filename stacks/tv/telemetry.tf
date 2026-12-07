# Telemetry for tv, the pilot app of the analytics pipeline (infra ADR-0041,
# docs/runbooks/product-analytics.md). The backend sends Product events to the
# Event pipeline in rybbit and errors to GlitchTip, both over the cluster
# network rather than the public Ingest path. ESO copies the values from Vault
# secret/rybbit and secret/glitchtip, so no state holds them (ADR-0046).

# dsn_tv is the browser form, https://<key>@tv.viktorbarzin.me/_t/x/1. The
# server sends to its own project, tv-server, with a key that only the cluster
# holds (dsn_tv_server), so a server Error can be trusted to come from the
# server (infra plan 2026-12-03).

resource "kubernetes_manifest" "tv_telemetry" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "tv-telemetry"
      namespace = kubernetes_namespace.tv.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "tv-telemetry"
        template = {
          type          = "Opaque"
          engineVersion = "v2"
          data = {
            write_key  = "{{ index (fromJson .write_keys) \"tv\" }}"
            sentry_dsn = "{{ .dsn_tv_server }}"
          }
        }
      }
      data = [
        { secretKey = "write_keys", remoteRef = { key = "rybbit", property = "write_keys" } },
        { secretKey = "dsn_tv_server", remoteRef = { key = "glitchtip", property = "dsn_tv_server" } },
      ]
    }
  }
}

removed {
  from = kubernetes_secret.tv_telemetry
  lifecycle {
    destroy = false
  }
}

# The website's own DSN, dsn_tv. The Edge hands it to the browser in the HTML
# shell (SENTRY_BROWSER_DSN), so browser errors reach the tv web project
# through the same-origin /_t/x/ tunnel. A Secret of its own, read by the Edge
# only: Reloader rolls every Role that reads a Secret when it changes, and the
# Worker has no use for this one.
resource "kubernetes_manifest" "tv_browser_telemetry" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "tv-browser-telemetry"
      namespace = kubernetes_namespace.tv.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "tv-browser-telemetry"
        template = {
          type          = "Opaque"
          engineVersion = "v2"
          data = {
            dsn = "{{ .dsn_tv }}"
          }
        }
      }
      data = [
        { secretKey = "dsn_tv", remoteRef = { key = "glitchtip", property = "dsn_tv" } },
      ]
    }
  }
}

removed {
  from = kubernetes_secret.tv_browser_telemetry
  lifecycle {
    destroy = false
  }
}
