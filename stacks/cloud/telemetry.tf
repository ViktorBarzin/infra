# Telemetry for Cloud's console (infra ADR-0041, app-kit ADR-0002, cloud
# ADR-0007, docs/runbooks/product-analytics.md). The console server sends
# Product events to the Event pipeline in rybbit; the console reads the Write
# key through secret_env (console.tf). The GlitchTip DSNs come from the module
# itself (error_reports, modules/kubernetes/tanstack_app/errors.tf). The event
# pipeline's address and the environment come from the app's defaults
# (TELEMETRY_EVENTS_URL, DEPLOYMENT_ENVIRONMENT). The reconciler sends nothing.

data "vault_kv_secret_v2" "rybbit" {
  mount = "secret"
  name  = "rybbit"
}

locals {
  telemetry_secret = "cloud-telemetry"
  telemetry_secret_env = [
    { name = "TELEMETRY_WRITE_KEY", secret = local.telemetry_secret, key = "write_key" },
  ]
}

resource "kubernetes_secret" "telemetry" {
  metadata {
    name      = local.telemetry_secret
    namespace = module.console.namespace
  }
  data = {
    write_key = jsondecode(data.vault_kv_secret_v2.rybbit.data["write_keys"])["cloud"]
  }
}
