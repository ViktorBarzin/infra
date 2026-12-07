# Telemetry for vpn-portal (infra ADR-0041, vpn-portal
# docs/adr/2026-11-10-telemetry-in-the-browser.md,
# docs/runbooks/product-analytics.md). The server sends Product events to the
# Event pipeline in rybbit and errors to GlitchTip, both over the cluster
# network rather than the public Ingest path. The browser gets the write key
# from the server at page load.

# The values stay in Vault (ADR-0046): this ExternalSecret copies the app's
# write key out of secret/rybbit write_keys and its DSNs out of
# secret/glitchtip, so the stack state holds only their names.
#
# dsn_vpn-portal is the browser form,
# https://<key>@vpn.viktorbarzin.me/_t/x/<project>. The server sends to its
# own project, vpn-portal-server, with a key that only the cluster holds
# (dsn_vpn-portal_server), so a server Error can be trusted to come from the
# server (infra plan 2026-12-03).

locals {
  telemetry_secret = "vpn-portal-telemetry"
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
      namespace = kubernetes_namespace.vpn_portal.metadata[0].name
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
            write_key  = "{{ index (fromJson .write_keys) \"vpn-portal\" }}"
            sentry_dsn = "{{ .dsn_server }}"
          }
        }
      }
      data = [
        { secretKey = "write_keys", remoteRef = { key = "rybbit", property = "write_keys" } },
        { secretKey = "dsn_server", remoteRef = { key = "glitchtip", property = "dsn_vpn-portal_server" } },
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
