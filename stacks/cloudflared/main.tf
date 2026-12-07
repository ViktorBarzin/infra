# =============================================================================
# Cloudflared Stack — Cloudflare tunnel + DNS records
# =============================================================================

variable "tls_secret_name" { type = string }
variable "cloudflare_email" { type = string }
variable "cloudflare_account_id" { type = string }
variable "cloudflare_zone_id" { type = string }
variable "cloudflare_tunnel_id" { type = string }
variable "public_ip" { type = string }
variable "public_ipv6" { type = string }
variable "cloudflare_proxied_names" {}
variable "cloudflare_non_proxied_names" {}

# Public subdomains of namespace-owner tenants, from secret/platform ->
# k8s_users. for_each needs a value that state can hold, and an ephemeral read
# cannot give one, so this program reads the one field and returns only the
# domain names (ADR-0046). It runs with the Vault token of scripts/tg.
data "external" "tenant_domains" {
  program = ["bash", "-c", <<-EOT
    set -euo pipefail
    vault kv get -field=k8s_users secret/platform |
      jq -c '{domains: ([.[] | select(.role == "namespace-owner") | .domains // []] | add // [] | join(","))}'
  EOT
  ]
}

locals {
  user_domains = compact(split(",", data.external.tenant_domains.result.domains))
}

module "cloudflared" {
  source          = "./modules/cloudflared"
  tier            = local.tiers.core
  tls_secret_name = var.tls_secret_name

  cloudflare_account_id        = var.cloudflare_account_id
  cloudflare_zone_id           = var.cloudflare_zone_id
  cloudflare_tunnel_id         = var.cloudflare_tunnel_id
  public_ip                    = var.public_ip
  public_ipv6                  = var.public_ipv6
  cloudflare_proxied_names     = concat(var.cloudflare_proxied_names, local.user_domains)
  cloudflare_non_proxied_names = var.cloudflare_non_proxied_names
}
