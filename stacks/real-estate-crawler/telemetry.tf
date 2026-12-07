# Telemetry for wrongmove (infra ADR-0041, docs/runbooks/product-analytics.md;
# realestate-crawler docs/adr/0004-product-events.md). The API sends Product
# events to the Event pipeline in rybbit, and the API and Celery processes send
# errors to GlitchTip, both over the cluster network rather than the public
# Ingest path.

# ESO copies the values from Vault secret/rybbit and secret/glitchtip, so no
# state holds them (ADR-0046). dsn_wrongmove is the browser form,
# https://<key>@wrongmove.viktorbarzin.me/_t/x/<id>; the backend uses the same
# key and project against the in-cluster Service.
locals {
  wrongmove_telemetry_template = {
    write_key  = "{{ index (fromJson .write_keys) \"wrongmove\" }}"
    sentry_dsn = "{{ regexReplaceAll \"^https://([^@]+)@.*/([0-9]+)$\" .dsn_wrongmove \"http://$${1}@glitchtip.glitchtip.svc.cluster.local/$${2}\" }}"
  }
  wrongmove_telemetry_data = [
    { secretKey = "write_keys", remoteRef = { key = "rybbit", property = "write_keys" } },
    { secretKey = "dsn_wrongmove", remoteRef = { key = "glitchtip", property = "dsn_wrongmove" } },
  ]
  wrongmove_telemetry_secrets = {
    # The API and Celery processes of the old app.
    crawler = {
      namespace = kubernetes_namespace.realestate-crawler.metadata[0].name
      data      = local.wrongmove_telemetry_template
    }
    # The new app (wrongmove.tf), in its own namespace: a pod reads a Secret
    # only from its own namespace. The browser sends through the Ingest path
    # on the app's host, so it gets dsn_wrongmove itself.
    web = {
      namespace = module.wrongmove.namespace
      data = merge(local.wrongmove_telemetry_template, {
        sentry_browser_dsn = "{{ .dsn_wrongmove }}"
      })
    }
  }
}

resource "kubernetes_manifest" "wrongmove_telemetry" {
  for_each = local.wrongmove_telemetry_secrets

  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "wrongmove-telemetry"
      namespace = each.value.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "wrongmove-telemetry"
        template = {
          type          = "Opaque"
          engineVersion = "v2"
          data          = each.value.data
        }
      }
      data = local.wrongmove_telemetry_data
    }
  }
}

removed {
  from = kubernetes_secret.wrongmove_telemetry
  lifecycle {
    destroy = false
  }
}

removed {
  from = kubernetes_secret.wrongmove_web_telemetry
  lifecycle {
    destroy = false
  }
}

locals {
  wrongmove_telemetry_secret = "wrongmove-telemetry"
  wrongmove_telemetry_secret_env = [
    { name = "TELEMETRY_WRITE_KEY", secret = local.wrongmove_telemetry_secret, key = "write_key" },
    { name = "SENTRY_DSN", secret = local.wrongmove_telemetry_secret, key = "sentry_dsn" },
    { name = "SENTRY_BROWSER_DSN", secret = local.wrongmove_telemetry_secret, key = "sentry_browser_dsn" },
  ]
}
