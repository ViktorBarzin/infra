# Telemetry for nextcloud-todos (infra ADR-0041, nextcloud-todos docs/adr/0001,
# docs/runbooks/product-analytics.md). The service sends Product events to the
# Event pipeline in rybbit and errors to GlitchTip, both over the cluster
# network rather than the public Ingest path.
#
# An ExternalSecret writes the Secret from Vault (secret/rybbit write_keys and
# secret/glitchtip), so no state holds the values (ADR-0046). Nothing here
# reads the browser DSN, dsn_nextcloud-todos.

locals {
  telemetry_secret = "nextcloud-todos-telemetry"

  # The Person every event names: the Authentik hashed user id (User.uid) of
  # vbarzin@gmail.com, whose Nextcloud lists (user admin) this service watches.
  # Nobody signs in to the service, so there is no request to read it from.
  telemetry_person_id = "5e9a0647161c18dc66dbbb3d9a876eced545f27cca7a24e8cf54c11beaaf6480"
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
      namespace = kubernetes_namespace.nextcloud_todos.metadata[0].name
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
            write_key  = "{{ index (fromJson .write_keys) \"nextcloud-todos\" }}"
            sentry_dsn = "{{ .dsn_server }}"
          }
        }
      }
      data = [
        { secretKey = "write_keys", remoteRef = { key = "rybbit", property = "write_keys" } },
        { secretKey = "dsn_server", remoteRef = { key = "glitchtip", property = "dsn_nextcloud-todos_server" } },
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
