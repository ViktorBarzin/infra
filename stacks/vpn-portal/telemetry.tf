# Telemetry for vpn-portal (infra ADR-0041, vpn-portal
# docs/adr/2026-11-10-telemetry-in-the-browser.md,
# docs/runbooks/product-analytics.md). The server sends Product events to the
# Event pipeline in rybbit and errors to GlitchTip, both over the cluster
# network rather than the public Ingest path. The browser gets the write key
# from the server at page load.

data "vault_kv_secret_v2" "rybbit" {
  mount = "secret"
  name  = "rybbit"
}

data "vault_kv_secret_v2" "glitchtip" {
  mount = "secret"
  name  = "glitchtip"
}

locals {
  # dsn_vpn-portal is the browser form,
  # https://<key>@vpn.viktorbarzin.me/_t/x/<project>. The server sends to its
  # own project, vpn-portal-server, with a key that only the cluster holds
  # (dsn_vpn-portal_server), so a server Error can be trusted to come from the
  # server (infra plan 2026-12-03).
  glitchtip_dsn = data.vault_kv_secret_v2.glitchtip.data["dsn_vpn-portal"]
}

resource "kubernetes_secret" "telemetry" {
  metadata {
    name      = "vpn-portal-telemetry"
    namespace = kubernetes_namespace.vpn_portal.metadata[0].name
  }
  data = {
    write_key  = jsondecode(data.vault_kv_secret_v2.rybbit.data["write_keys"])["vpn-portal"]
    sentry_dsn = data.vault_kv_secret_v2.glitchtip.data["dsn_vpn-portal_server"]
  }
}
