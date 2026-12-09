# ha-fleet: the per-site resources of the Home Assistant fleet
# (docs/plans/2026-12-08-ha-fleet-design.md, docs/architecture/ha-fleet.md).
#
# A site is one Home Assistant box at a client. Its list lives in Vault, not
# here: secret/ha-fleet/_sites, key "sites", a JSON map of slug -> {serial,
# profile, location}. This repo is public and a site is a client's home, so the
# repo holds no site. `homelab fleet add` and `homelab fleet remove` edit that
# map and apply this stack.
#
# Per site this makes the Cloudflare Tunnel and its hostname, the private
# site repo and its deploy key, and the site's Home Assistant admin login, and
# writes them to secret/ha-fleet/<slug>. The boxes' shared installer login
# and the Cloudflare rate limit on the login flow are made once for the fleet.

variable "cloudflare_account_id" { type = string }
variable "cloudflare_zone_id" { type = string }

ephemeral "vault_kv_secret_v2" "ci_global" {
  mount = "secret"
  name  = "ci/global"
}

provider "forgejo" {
  host      = "https://forgejo.viktorbarzin.me"
  api_token = ephemeral.vault_kv_secret_v2.ci_global.data["forgejo_repo_token"]
}

data "vault_kv_secret_v2" "sites" {
  mount = "secret"
  name  = "ha-fleet/_sites"
}

locals {
  # The client hostname is <slug>.<fleet_domain>. Until the fleet's own
  # domain exists the sites live under viktorbarzin.me with a prefix, so one
  # Universal SSL wildcard still covers them.
  fleet_domain = "viktorbarzin.me"
  host_prefix  = "fleet-"
  # Only the slugs reach this stack's plan. Name a site with a neutral code,
  # never the client: CI logs and resource names show the slug.
  sites = toset(nonsensitive(keys(jsondecode(data.vault_kv_secret_v2.sites.data["sites"]))))
  hosts = { for slug in local.sites : slug => "${local.host_prefix}${slug}.${local.fleet_domain}" }

  # Home Assistant runs in a VM on the box's host-only network; cloudflared
  # on the host reaches it there (fleet repo, roles/haos).
  # Home Assistant 2026.12 and later listen on port 80; 8123 only redirects.
  ha_origin = "http://192.168.100.10"
}

# ---- the fleet ---------------------------------------------------------------

resource "forgejo_organization" "ha_fleet" {
  name        = "ha-fleet"
  full_name   = "Home Assistant fleet"
  description = "Configuration of the Home Assistant boxes at client sites."
  visibility  = "public"
}

# The shared playbook every box pulls. Public on purpose: it holds no secret,
# and every commit on main must carry the fleet release signature
# (secret/ha-fleet/_signing) or the boxes refuse it.
resource "forgejo_repository" "fleet" {
  owner          = forgejo_organization.ha_fleet.name
  name           = "fleet"
  description    = "The signed playbook every ha-fleet box applies every 30 minutes."
  private        = false
  default_branch = "main"
  has_wiki       = false
  has_projects   = false
  has_releases   = true
}

# One installer login for every site, with one pre-seeded TOTP secret, so the
# Installer keeps a single entry in his authenticator. A TOTP secret is 32
# base32 characters (160 bits).
resource "random_password" "installer" {
  length  = 24
  special = false
}

# random_password, not random_string: a random_string's id is its value,
# and plans and applies print ids, CI logs included.
resource "random_password" "installer_totp" {
  length           = 32
  upper            = true
  lower            = false
  numeric          = false
  special          = true
  override_special = "234567"
}

resource "vault_kv_secret_v2" "installer" {
  mount = "secret"
  name  = "ha-fleet/_installer"
  data_json = jsonencode({
    username    = "installer"
    password    = random_password.installer.result
    totp_secret = random_password.installer_totp.result
  })
}

# ---- per site ------------------------------------------------------------------

resource "forgejo_repository" "site" {
  for_each       = local.sites
  owner          = forgejo_organization.ha_fleet.name
  name           = "site-${each.key}"
  description    = "Site settings and the daily Home Assistant configuration export of one box."
  private        = true
  default_branch = "main"
  auto_init      = true
  readme         = "Default"
  has_wiki       = false
  has_projects   = false
}

resource "tls_private_key" "deploy" {
  for_each  = local.sites
  algorithm = "ED25519"
}

# Read-write: the box pushes its configuration export here.
resource "forgejo_deploy_key" "site" {
  for_each      = local.sites
  repository_id = forgejo_repository.site[each.key].id
  key           = trimspace(tls_private_key.deploy[each.key].public_key_openssh)
  title         = "box ${each.key}"
  read_only     = false
}

resource "random_bytes" "tunnel_secret" {
  for_each = local.sites
  length   = 32
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "site" {
  for_each      = local.sites
  account_id    = var.cloudflare_account_id
  name          = "ha-fleet-${each.key}"
  config_src    = "cloudflare"
  tunnel_secret = random_bytes.tunnel_secret[each.key].base64
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "site" {
  for_each   = local.sites
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.site[each.key].id
  config = {
    ingress = [
      {
        hostname = local.hosts[each.key]
        service  = local.ha_origin
      },
      {
        service = "http_status:404"
      },
    ]
  }
}

resource "cloudflare_dns_record" "site" {
  for_each = local.sites
  zone_id  = var.cloudflare_zone_id
  name     = local.hosts[each.key]
  type     = "CNAME"
  content  = "${cloudflare_zero_trust_tunnel_cloudflared.site[each.key].id}.cfargotunnel.com"
  proxied  = true
  ttl      = 1
  comment  = "ha-fleet site ${each.key} (stacks/ha-fleet)"
}

data "cloudflare_zero_trust_tunnel_cloudflared_token" "site" {
  for_each   = local.sites
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.site[each.key].id
}

resource "random_password" "admin" {
  for_each = local.sites
  length   = 24
  special  = false
}

resource "random_password" "admin_totp" {
  for_each         = local.sites
  length           = 32
  upper            = true
  lower            = false
  numeric          = false
  special          = true
  override_special = "234567"
}

resource "vault_kv_secret_v2" "site" {
  for_each = local.sites
  mount    = "secret"
  name     = "ha-fleet/${each.key}"
  # Removing a site purges every version: a soft delete keeps the old
  # passwords recoverable with `vault kv undelete`.
  delete_all_versions = true
  data_json = jsonencode({
    hostname           = local.hosts[each.key]
    url                = "https://${local.hosts[each.key]}"
    ha_admin_username  = "fleet-admin"
    ha_admin_password  = random_password.admin[each.key].result
    ha_admin_totp      = random_password.admin_totp[each.key].result
    tunnel_id          = cloudflare_zero_trust_tunnel_cloudflared.site[each.key].id
    tunnel_token       = data.cloudflare_zero_trust_tunnel_cloudflared_token.site[each.key].token
    site_repo_ssh      = "ssh://git@git.viktorbarzin.me/ha-fleet/site-${each.key}.git"
    deploy_key_private = tls_private_key.deploy[each.key].private_key_openssh
  })
}

# ---- login brute-force limit ---------------------------------------------------

# The zone's one free rate-limit rule (Free plan: 10 s period and block), on
# the Home Assistant login flow of every fleet host. HA's own ip_ban bans an
# address after 5 failed logins; this stops a burst before it reaches the box.
# A cloudflare_ruleset owns its whole phase, so this is the only
# http_ratelimit rule on the zone while a site exists.
resource "cloudflare_ruleset" "login_ratelimit" {
  count       = length(local.sites) > 0 ? 1 : 0
  zone_id     = var.cloudflare_zone_id
  name        = "ha-fleet login rate limit"
  description = "Caps Home Assistant login attempts on the ha-fleet hosts (stacks/ha-fleet)."
  kind        = "zone"
  phase       = "http_ratelimit"
  rules = [
    {
      ref         = "ha_fleet_login"
      description = "ha-fleet /auth/login_flow: 5 requests per 10 s per IP"
      expression  = "(http.host in {${join(" ", [for h in values(local.hosts) : "\"${h}\""])}} and starts_with(http.request.uri.path, \"/auth/login_flow\"))"
      action      = "block"
      enabled     = true
      ratelimit = {
        characteristics     = ["cf.colo.id", "ip.src"]
        period              = 10
        requests_per_period = 5
        mitigation_timeout  = 10
      }
    },
  ]
}

output "sites" {
  value = { for slug, h in local.hosts : slug => { url = "https://${h}", tunnel_id = cloudflare_zero_trust_tunnel_cloudflared.site[slug].id } }
}
