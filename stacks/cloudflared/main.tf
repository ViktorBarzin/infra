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

# k8s_users is not a Secret value. kv_field reads that one field, so the state
# holds it and not the rest of secret/platform (ADR-0046).
module "k8s_users" {
  source = "../../modules/vault/kv_field"
  path   = "platform"
  field  = "k8s_users"
}

locals {
  k8s_users = jsondecode(module.k8s_users.value)

  user_domains = flatten([
    for name, user in local.k8s_users : lookup(user, "domains", [])
    if user.role == "namespace-owner"
  ])
}

module "cloudflared" {
  source          = "./modules/cloudflared"
  tier            = local.tiers.core
  restart_group   = local.restart_groups.critical
  tls_secret_name = var.tls_secret_name

  cloudflare_account_id        = var.cloudflare_account_id
  cloudflare_zone_id           = var.cloudflare_zone_id
  cloudflare_tunnel_id         = var.cloudflare_tunnel_id
  public_ip                    = var.public_ip
  public_ipv6                  = var.public_ipv6
  cloudflare_proxied_names     = concat(var.cloudflare_proxied_names, local.user_domains)
  cloudflare_non_proxied_names = var.cloudflare_non_proxied_names
  cloud_zone_ingress           = module.cloud_domains.tunnel_ingress
  kube_config_path             = var.kube_config_path
}

# Cache and redirect rulesets adopted from stacks/tv (which now carries the
# matching removed blocks). Delete these blocks once applied.
import {
  to = module.cloudflared.cloudflare_ruleset.cache_rules
  id = "zones/fd2c5dd4efe8fe38958944e74d0ced6d/71a8f64d3dee4b6591ea6e077acc7e18"
}

import {
  to = module.cloudflared.cloudflare_ruleset.redirect_rules
  id = "zones/fd2c5dd4efe8fe38958944e74d0ced6d/c0cbd8386e864c658be642950599f4a0"
}
