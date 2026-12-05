# Telemetry for offline-reader (infra ADR-0041, offline-reader ADR-0007,
# docs/runbooks/product-analytics.md). The backend sends Product events to the
# Event pipeline in rybbit and errors to GlitchTip, both over the cluster
# network rather than the public Ingest path.

data "vault_kv_secret_v2" "rybbit" {
  mount = "secret"
  name  = "rybbit"
}

data "vault_kv_secret_v2" "glitchtip" {
  mount = "secret"
  name  = "glitchtip"
}

locals {
  # dsn_offline-reader is the browser form,
  # https://<key>@offline-reader.viktorbarzin.me/_t/x/<project>. The backend
  # hands it to the PWA in GET /api/me (SENTRY_BROWSER_DSN), so browser errors
  # reach the web project through the same-origin /_t/x/ tunnel. The server
  # sends to its own project, offline-reader-server, with a key that only the
  # cluster holds (dsn_offline-reader_server), so a server Error can be trusted
  # to come from the server (infra plan 2026-12-03).
  glitchtip_dsn = data.vault_kv_secret_v2.glitchtip.data["dsn_offline-reader"]
}

resource "kubernetes_secret" "telemetry" {
  metadata {
    name      = "offline-reader-telemetry"
    namespace = kubernetes_namespace.offline_reader.metadata[0].name
  }
  data = {
    write_key   = jsondecode(data.vault_kv_secret_v2.rybbit.data["write_keys"])["offline-reader"]
    sentry_dsn  = data.vault_kv_secret_v2.glitchtip.data["dsn_offline-reader_server"]
    browser_dsn = local.glitchtip_dsn
  }
}
