# The Maintenance window marker in Workers KV (ADR-0053, specs/005 and
# specs/004-saved-pages serve.5xx-passthrough). The outage Worker binds this
# namespace as MAINTENANCE (worker.tf). While a window is open, a 502-504
# with no Saved page gives the outage page instead of passing through.
#
# The "active" key belongs to `homelab maintenance`: start writes it, end and
# abort delete it, and scripts/tg reads it. Terraform must never manage that
# key (no cloudflare_workers_kv resource here), or an apply would close or
# open a window.
resource "cloudflare_workers_kv_namespace" "maintenance" {
  account_id = nonsensitive(var.cloudflare_account_id)
  title      = "maintenance-marker"
}

# Where readers find the namespace. The values are not secret; Vault is only
# the discovery path for the homelab CLI and scripts/tg, which call
# GET /accounts/{account_id}/storage/kv/namespaces/{namespace_id}/values/active.
resource "vault_kv_secret_v2" "maintenance_kv" {
  mount = "secret"
  name  = "generated/cloudflared/maintenance-kv"
  data_json = jsonencode({
    account_id   = nonsensitive(var.cloudflare_account_id)
    namespace_id = cloudflare_workers_kv_namespace.maintenance.id
    key          = "active"
  })
}
