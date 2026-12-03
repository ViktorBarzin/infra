# Telemetry for Reels (infra ADR-0041, app-kit ADR-0002, trip-reel ADR-0002,
# docs/runbooks/product-analytics.md). The web server sends Product events to
# the Event pipeline in rybbit and errors to GlitchTip over the cluster
# network; the browser sends through the Ingest path on its own host, so it
# gets the public DSN. The module reads these keys through secret_env
# (main.tf). The Python worker sends nothing yet.

data "vault_kv_secret_v2" "rybbit" {
  mount = "secret"
  name  = "rybbit"
}

data "vault_kv_secret_v2" "glitchtip" {
  mount = "secret"
  name  = "glitchtip"
}

locals {
  # dsn_reels is the browser form,
  # https://<key>@reels.viktorbarzin.me/_t/x/<project>. The server sends to its
  # own project, reels-server, with a key that only the cluster holds
  # (dsn_reels_server), so a server Error can be trusted to come from the server
  # (infra plan 2026-12-03).
  glitchtip_dsn = data.vault_kv_secret_v2.glitchtip.data["dsn_reels"]

  telemetry_secret = "reels-telemetry"
  telemetry_env = [
    { name = "TELEMETRY_HOST", value = "http://event-pipeline.rybbit.svc.cluster.local" },
    { name = "TELEMETRY_ENVIRONMENT", value = "production" },
  ]
  telemetry_secret_env = [
    { name = "TELEMETRY_WRITE_KEY", secret = local.telemetry_secret, key = "write_key" },
    { name = "SENTRY_DSN", secret = local.telemetry_secret, key = "sentry_dsn" },
    { name = "SENTRY_BROWSER_DSN", secret = local.telemetry_secret, key = "sentry_browser_dsn" },
  ]
}

resource "kubernetes_secret" "telemetry" {
  metadata {
    name      = local.telemetry_secret
    namespace = module.app.namespace
  }
  data = {
    write_key          = jsondecode(data.vault_kv_secret_v2.rybbit.data["write_keys"])["reels"]
    sentry_dsn         = data.vault_kv_secret_v2.glitchtip.data["dsn_reels_server"]
    sentry_browser_dsn = local.glitchtip_dsn
  }
}
