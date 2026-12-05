# Telemetry for tv, the pilot app of the analytics pipeline (infra ADR-0041,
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

# dsn_tv is the browser form, https://<key>@tv.viktorbarzin.me/_t/x/1. The
# server sends to its own project, tv-server, with a key that only the cluster
# holds (dsn_tv_server), so a server Error can be trusted to come from the
# server (infra plan 2026-12-03).

resource "kubernetes_secret" "tv_telemetry" {
  metadata {
    name      = "tv-telemetry"
    namespace = kubernetes_namespace.tv.metadata[0].name
  }
  data = {
    write_key  = jsondecode(data.vault_kv_secret_v2.rybbit.data["write_keys"])["tv"]
    sentry_dsn = data.vault_kv_secret_v2.glitchtip.data["dsn_tv_server"]
  }
}

# The website's own DSN, dsn_tv. The Edge hands it to the browser in the HTML
# shell (SENTRY_BROWSER_DSN), so browser errors reach the tv web project
# through the same-origin /_t/x/ tunnel. A Secret of its own, read by the Edge
# only: Reloader rolls every Role that reads a Secret when it changes, and the
# Worker has no use for this one.
resource "kubernetes_secret" "tv_browser_telemetry" {
  metadata {
    name      = "tv-browser-telemetry"
    namespace = kubernetes_namespace.tv.metadata[0].name
  }
  data = {
    dsn = data.vault_kv_secret_v2.glitchtip.data["dsn_tv"]
  }
}
