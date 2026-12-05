# Telemetry for priority-pass (infra ADR-0041, priority-pass docs/adr/0001,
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
  # dsn_priority-pass is the browser form,
  # https://<key>@priority-pass.viktorbarzin.me/_t/x/<project>. The backend
  # hands it to the website in GET /api/me (SENTRY_BROWSER_DSN), so browser
  # errors reach the web project through the same-origin /_t/x/ tunnel. The
  # server sends to its own project, priority-pass-server, with a key that only
  # the cluster holds (dsn_priority-pass_server), so a server Error can be
  # trusted to come from the server (infra plan 2026-12-03).
  glitchtip_dsn = data.vault_kv_secret_v2.glitchtip.data["dsn_priority-pass"]
}

resource "kubernetes_secret" "telemetry" {
  metadata {
    name      = "priority-pass-telemetry"
    namespace = kubernetes_namespace.priority-pass.metadata[0].name
  }
  data = {
    write_key   = jsondecode(data.vault_kv_secret_v2.rybbit.data["write_keys"])["priority-pass"]
    sentry_dsn  = data.vault_kv_secret_v2.glitchtip.data["dsn_priority-pass_server"]
    browser_dsn = local.glitchtip_dsn
  }
}
