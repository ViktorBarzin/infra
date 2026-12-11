# Read-only Cloudflare token for internal-view-sync (ADR-0047). It reads the
# viktorbarzin.me records and Worker routes, the Public view the Internal view
# is derived from, so the job needs no write access to Cloudflare.
#
# Cloudflare returns the token value once, at creation, so the state keeps it
# (a Residual secret, ADR-0046, docs/agents/residual-secrets.md). The stack
# writes it to Vault secret/generated/technitium/internal-view-cloudflare, and
# ESO copies it into the technitium namespace (modules/technitium/
# internal_view.tf). Rotate by tainting cloudflare_api_token.internal_view and
# bumping data_json_wo_version below.

locals {
  # Permission group ids, zone scope; read with the Global key from
  # /user/tokens/permission_groups on 2026-12-11.
  cloudflare_dns_read           = "82e64a83756745bbbb1c9c2701bf816b"
  cloudflare_zone_read          = "c8fed203ed3043cba015a93ad1616f1f"
  cloudflare_workers_route_read = "2072033d694d415a936eaeb94e6405b8"
}

resource "cloudflare_api_token" "internal_view" {
  name = "internal-view-sync (read only, managed by infra/stacks/technitium)"

  policies = [{
    effect = "allow"
    permission_groups = [
      { id = local.cloudflare_dns_read },
      { id = local.cloudflare_zone_read },
      { id = local.cloudflare_workers_route_read },
    ]
    resources = jsonencode({
      "com.cloudflare.api.account.zone.${var.cloudflare_zone_id}" = "*"
    })
  }]
}

resource "vault_kv_secret_v2" "internal_view_cloudflare" {
  mount                = "secret"
  name                 = "generated/technitium/internal-view-cloudflare"
  data_json_wo         = jsonencode({ token = cloudflare_api_token.internal_view.value })
  data_json_wo_version = 1
  disable_read         = true
}
