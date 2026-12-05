# Telemetry for Reels (infra ADR-0041, app-kit ADR-0002, trip-reel ADR-0002,
# docs/runbooks/product-analytics.md). The web server sends Product events to
# the Event pipeline in rybbit; the module reads the Write key through
# secret_env (main.tf). The GlitchTip DSNs come from the module itself
# (error_reports, modules/kubernetes/tanstack_app/errors.tf). The Python worker
# sends nothing yet.

data "vault_kv_secret_v2" "rybbit" {
  mount = "secret"
  name  = "rybbit"
}

locals {
  telemetry_secret = "reels-telemetry"
  telemetry_env = [
    { name = "TELEMETRY_HOST", value = "http://event-pipeline.rybbit.svc.cluster.local" },
    { name = "TELEMETRY_ENVIRONMENT", value = "production" },
  ]
  telemetry_secret_env = [
    { name = "TELEMETRY_WRITE_KEY", secret = local.telemetry_secret, key = "write_key" },
  ]
}

resource "kubernetes_secret" "telemetry" {
  metadata {
    name      = local.telemetry_secret
    namespace = module.app.namespace
  }
  data = {
    write_key = jsondecode(data.vault_kv_secret_v2.rybbit.data["write_keys"])["reels"]
  }
}
