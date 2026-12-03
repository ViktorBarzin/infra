# Telemetry for Cloud's console (infra ADR-0041, app-kit ADR-0002, cloud
# ADR-0007, docs/runbooks/product-analytics.md). The console server sends
# Product events to the Event pipeline in rybbit and errors to GlitchTip over
# the cluster network; the browser sends through the Ingest path on its own
# host, so it gets the public DSN. The console reads these keys through
# secret_env (console.tf). The event pipeline's address and the environment
# come from the app's defaults (TELEMETRY_EVENTS_URL, DEPLOYMENT_ENVIRONMENT).
# The reconciler sends nothing.

data "vault_kv_secret_v2" "rybbit" {
  mount = "secret"
  name  = "rybbit"
}

data "vault_kv_secret_v2" "glitchtip" {
  mount = "secret"
  name  = "glitchtip"
}

locals {
  # dsn_cloud is the browser form,
  # https://<key>@cloud.viktorbarzin.me/_t/x/<project>. The server sends to its
  # own project, cloud-server, with a key that only the cluster holds
  # (dsn_cloud_server), so a server Error can be trusted to come from the server
  # (infra plan 2026-12-03).
  glitchtip_dsn = data.vault_kv_secret_v2.glitchtip.data["dsn_cloud"]

  telemetry_secret = "cloud-telemetry"
  telemetry_secret_env = [
    { name = "TELEMETRY_WRITE_KEY", secret = local.telemetry_secret, key = "write_key" },
    { name = "SENTRY_DSN", secret = local.telemetry_secret, key = "sentry_dsn" },
    { name = "SENTRY_BROWSER_DSN", secret = local.telemetry_secret, key = "sentry_browser_dsn" },
  ]
}

resource "kubernetes_secret" "telemetry" {
  metadata {
    name      = local.telemetry_secret
    namespace = module.console.namespace
  }
  data = {
    write_key          = jsondecode(data.vault_kv_secret_v2.rybbit.data["write_keys"])["cloud"]
    sentry_dsn         = data.vault_kv_secret_v2.glitchtip.data["dsn_cloud_server"]
    sentry_browser_dsn = local.glitchtip_dsn
  }
}
