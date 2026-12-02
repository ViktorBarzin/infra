# Telemetry for wrongmove (infra ADR-0041, docs/runbooks/product-analytics.md;
# realestate-crawler docs/adr/0004-product-events.md). The API sends Product
# events to the Event pipeline in rybbit, and the API and Celery processes send
# errors to GlitchTip, both over the cluster network rather than the public
# Ingest path.

data "vault_kv_secret_v2" "rybbit" {
  mount = "secret"
  name  = "rybbit"
}

data "vault_kv_secret_v2" "glitchtip" {
  mount = "secret"
  name  = "glitchtip"
}

locals {
  # dsn_wrongmove is the browser form, https://<key>@wrongmove.viktorbarzin.me/_t/x/<id>.
  # The backend uses the same key and project against the in-cluster Service.
  glitchtip_wrongmove_key     = regex("^https://([^@]+)@", data.vault_kv_secret_v2.glitchtip.data["dsn_wrongmove"])[0]
  glitchtip_wrongmove_project = regex("/([0-9]+)$", data.vault_kv_secret_v2.glitchtip.data["dsn_wrongmove"])[0]
}

resource "kubernetes_secret" "wrongmove_telemetry" {
  metadata {
    name      = "wrongmove-telemetry"
    namespace = kubernetes_namespace.realestate-crawler.metadata[0].name
  }
  data = {
    write_key  = jsondecode(data.vault_kv_secret_v2.rybbit.data["write_keys"])["wrongmove"]
    sentry_dsn = "http://${local.glitchtip_wrongmove_key}@glitchtip.glitchtip.svc.cluster.local/${local.glitchtip_wrongmove_project}"
  }
}

# The same telemetry for the new app (wrongmove.tf), in its own namespace: a
# pod reads a Secret only from its own namespace. The browser sends through
# the Ingest path on the app's host, so it gets dsn_wrongmove itself. The
# module reads these keys through secret_env.
locals {
  wrongmove_telemetry_secret = "wrongmove-telemetry"
  wrongmove_telemetry_secret_env = [
    { name = "TELEMETRY_WRITE_KEY", secret = local.wrongmove_telemetry_secret, key = "write_key" },
    { name = "SENTRY_DSN", secret = local.wrongmove_telemetry_secret, key = "sentry_dsn" },
    { name = "SENTRY_BROWSER_DSN", secret = local.wrongmove_telemetry_secret, key = "sentry_browser_dsn" },
  ]
}

resource "kubernetes_secret" "wrongmove_web_telemetry" {
  metadata {
    name      = local.wrongmove_telemetry_secret
    namespace = module.wrongmove.namespace
  }
  data = {
    write_key          = jsondecode(data.vault_kv_secret_v2.rybbit.data["write_keys"])["wrongmove"]
    sentry_dsn         = "http://${local.glitchtip_wrongmove_key}@glitchtip.glitchtip.svc.cluster.local/${local.glitchtip_wrongmove_project}"
    sentry_browser_dsn = data.vault_kv_secret_v2.glitchtip.data["dsn_wrongmove"]
  }
}
