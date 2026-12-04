# Telemetry for health (infra ADR-0041, health ADR-0014,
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

# dsn_health is the browser form,
# https://<key>@health.viktorbarzin.me/_t/x/<id>. The backend hands it to the
# website in GET /api/auth/me (SENTRY_BROWSER_DSN), so browser errors reach
# the health web project through the same-origin /_t/x/ tunnel. The server
# sends to its own project, health-server, with a key that only the cluster
# holds (dsn_health_server), so a server Error can be trusted to come from the
# server (infra plan 2026-12-03).

resource "kubernetes_secret" "health_telemetry" {
  metadata {
    name      = "health-telemetry"
    namespace = kubernetes_namespace.health.metadata[0].name
  }
  data = {
    write_key   = jsondecode(data.vault_kv_secret_v2.rybbit.data["write_keys"])["health"]
    sentry_dsn  = data.vault_kv_secret_v2.glitchtip.data["dsn_health_server"]
    browser_dsn = data.vault_kv_secret_v2.glitchtip.data["dsn_health"]
  }
}
