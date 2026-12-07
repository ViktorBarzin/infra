# Telemetry for plotting-book (infra ADR-0041, Plotting-Your-Dream-Book
# docs/adr/2026-11-10-telemetry-in-the-browser.md,
# docs/runbooks/product-analytics.md). The Express server sends Product events
# to the Event pipeline in rybbit and errors to GlitchTip, both over the
# cluster network rather than the public Ingest path. The browser gets the
# write key from the server (GET /api/telemetry).

# The values stay in Vault (ADR-0046). plotting-book is a tenant namespace:
# its SecretStore vault-tenant reads only secret/plotting-book and
# secret/plotting-book/*, so it cannot read secret/rybbit or secret/glitchtip.
# The stack therefore copies the app's two values to
# secret/plotting-book/telemetry. The source reads are ephemeral and the write
# is write-only (data_json_wo, disable_read), so no state or plan holds a
# value. The ci and terraform-state Vault policies may write that one path.
#
# dsn_plotting-book is the browser form,
# https://<key>@plotting-book.viktorbarzin.me/_t/x/<project>. The server uses
# the same key and project against the in-cluster Service.
#
# The copy is written only when telemetry_copy_version changes. Bump it after
# the plotting-book write key in secret/rybbit or dsn_plotting-book in
# secret/glitchtip changes.

locals {
  telemetry_secret       = "plotting-book-telemetry"
  telemetry_copy_version = 1
}

ephemeral "vault_kv_secret_v2" "telemetry_rybbit" {
  mount = "secret"
  name  = "rybbit"
}

ephemeral "vault_kv_secret_v2" "telemetry_glitchtip" {
  mount = "secret"
  name  = "glitchtip"
}

locals {
  telemetry_browser_dsn = ephemeral.vault_kv_secret_v2.telemetry_glitchtip.data["dsn_plotting-book"]
}

resource "vault_kv_secret_v2" "telemetry" {
  mount = "secret"
  name  = "plotting-book/telemetry"
  data_json_wo = jsonencode({
    write_key  = jsondecode(ephemeral.vault_kv_secret_v2.telemetry_rybbit.data["write_keys"])["plotting-book"]
    sentry_dsn = "http://${regex("^https://([^@]+)@", local.telemetry_browser_dsn)[0]}@glitchtip.glitchtip.svc.cluster.local/${regex("/([0-9]+)$", local.telemetry_browser_dsn)[0]}"
  })
  data_json_wo_version = local.telemetry_copy_version
  disable_read         = true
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
      namespace = local.namespace
      annotations = {
        # A new copy version makes ESO sync at once.
        "force-sync" = tostring(local.telemetry_copy_version)
      }
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-tenant"
        kind = "SecretStore"
      }
      target = {
        name     = local.telemetry_secret
        template = { type = "Opaque" }
      }
      dataFrom = [{
        extract = {
          key = vault_kv_secret_v2.telemetry.name
        }
      }]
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
