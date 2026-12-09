# ha-fleet: the per-site resources of the Home Assistant fleet
# (docs/plans/2026-12-08-ha-fleet-design.md, docs/architecture/ha-fleet.md).
#
# A site is one Home Assistant box at a client. Its list lives in Vault, not
# here: secret/ha-fleet/_sites, key "sites", a JSON map of slug -> {serial,
# profile, location, timezone, tunnels}. This repo is public and a site is a
# client's home, so the repo holds no site. `homelab fleet` edits that map and
# applies this stack.
#
# Per site this makes the private site repo and its deploy key, the site's
# Home Assistant admin login and Installer login, and one Cloudflare Tunnel
# with its hostname per element of the site's "tunnels" list. It writes them
# to secret/ha-fleet/<slug>, and the two logins with the hostname to
# secret/ha-fleet-login/<slug>, the only path the fleet manager web app reads.
# The Cloudflare rate limit on the login flow is one ruleset per zone.

# ---- Cloudflare connections -----------------------------------------------------

# A connection is one Cloudflare account and zone, kept in Vault at
# secret/ha-fleet/_cloudflare/<slot> (state, domain, host_prefix, account_id,
# zone_id, api_token) and written by `homelab fleet connection save`. Slot
# "a" and slot "b" always both exist: an empty slot carries a copy of the
# current slot's ids and token, so both provider instances stay valid. The
# stack never uses the Global API key of the generated cloudflare_provider.tf.
locals {
  slots             = toset(["a", "b"])
  connection_fields = toset(["domain", "host_prefix", "account_id", "zone_id"])
}

ephemeral "vault_kv_secret_v2" "connection" {
  for_each = local.slots
  mount    = "secret"
  name     = "ha-fleet/_cloudflare/${each.key}"
}

provider "cloudflare" {
  alias     = "slot"
  for_each  = local.slots
  api_token = ephemeral.vault_kv_secret_v2.connection[each.key].data["api_token"]
}

# The non-secret fields, one each, so the state holds no API token.
module "connection_field" {
  source   = "../../modules/vault/kv_field"
  for_each = { for pair in setproduct(local.slots, local.connection_fields) : "${pair[0]}/${pair[1]}" => { slot = pair[0], field = pair[1] } }
  path     = "ha-fleet/_cloudflare/${each.value.slot}"
  field    = each.value.field
}

# ha-fleet-bot, an Owner of the ha-fleet org and of nothing else
# (stacks/forgejo-acl).
ephemeral "vault_kv_secret_v2" "forgejo" {
  mount = "secret"
  name  = "ha-fleet/_forgejo"
}

provider "forgejo" {
  host      = "https://forgejo.viktorbarzin.me"
  api_token = ephemeral.vault_kv_secret_v2.forgejo.data["forgejo_token"]
}

# The site list is private but not a Secret value: kv_field keeps only it.
module "sites" {
  source = "../../modules/vault/kv_field"
  path   = "ha-fleet/_sites"
  field  = "sites"
}

locals {
  connections = {
    for slot in local.slots : slot => {
      for field in local.connection_fields : field => module.connection_field["${slot}/${field}"].value
    }
  }

  # Only the slugs and the tunnel lists reach this stack's plan. Name a site
  # with a neutral code, never the client: CI logs and resource names show
  # the slug.
  site_map = jsondecode(module.sites.value)
  sites    = toset(keys(local.site_map))

  # A site's tunnels: [{slot, gen}], absent means [{slot = "a", gen = 1}].
  # The LAST element is the live one: the site's hostname points at it. A
  # rotation bumps the live element's gen (same tunnel, new secret); a move
  # appends an element in the other slot and later drops the old one.
  site_tunnels = {
    for slug, site in local.site_map : slug => try(site.tunnels, [{ slot = "a", gen = 1 }])
  }
  tunnels = merge({}, [
    for slug, list in local.site_tunnels : {
      for t in list : "${t.slot}/${slug}" => { slug = slug, slot = t.slot, gen = t.gen }
    }
  ]...)
  live = { for slug, list in local.site_tunnels : slug => "${list[length(list) - 1].slot}/${slug}" }

  # The hostname of a tunnel is <host_prefix><slug>.<domain> of its slot.
  hosts = {
    for key, t in local.tunnels : key => "${local.connections[t.slot].host_prefix}${t.slug}.${local.connections[t.slot].domain}"
  }

  # One login rate limit per zone, over the hosts of both slots. When two
  # slots name the same zone, the first slot in use there makes the ruleset.
  zones = {
    for zone in distinct([for t in values(local.tunnels) : local.connections[t.slot].zone_id]) : zone => {
      slot  = sort([for t in values(local.tunnels) : t.slot if local.connections[t.slot].zone_id == zone])[0]
      hosts = sort([for key, t in local.tunnels : local.hosts[key] if local.connections[t.slot].zone_id == zone])
    }
  }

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

# ---- tunnels ---------------------------------------------------------------------

# One tunnel per element of a site's tunnels list, keyed "<slot>/<slug>". The
# secret is new for each gen: a rotation PATCHes the same tunnel with it
# (tunnel_secret does not force a new tunnel in provider 5.28.1).
resource "random_bytes" "tunnel_secret" {
  for_each = local.tunnels
  length   = 32
  keepers = {
    gen = each.value.gen
  }
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "site" {
  for_each      = local.tunnels
  provider      = cloudflare.slot[each.value.slot]
  account_id    = local.connections[each.value.slot].account_id
  name          = "ha-fleet-${each.value.slug}-${each.value.slot}"
  config_src    = "cloudflare"
  tunnel_secret = random_bytes.tunnel_secret[each.key].base64

  lifecycle {
    precondition {
      condition     = contains(local.slots, each.value.slot) && local.connections[each.value.slot].domain != ""
      error_message = "A tunnel's slot must be a or b and hold a connection with a domain."
    }
  }
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "site" {
  for_each   = local.tunnels
  provider   = cloudflare.slot[each.value.slot]
  account_id = local.connections[each.value.slot].account_id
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
  for_each = local.tunnels
  provider = cloudflare.slot[each.value.slot]
  zone_id  = local.connections[each.value.slot].zone_id
  name     = local.hosts[each.key]
  type     = "CNAME"
  content  = "${cloudflare_zero_trust_tunnel_cloudflared.site[each.key].id}.cfargotunnel.com"
  proxied  = true
  ttl      = 1
  comment  = "ha-fleet site ${each.value.slug}, slot ${each.value.slot} (stacks/ha-fleet)"

  lifecycle {
    precondition {
      condition     = length(distinct(values(local.hosts))) == length(local.hosts)
      error_message = "Two tunnels have the same hostname: two slots name the same zone with the same host prefix."
    }
  }
}

# depends_on: a rotation changes the secret in place, and the token must be
# read after that change, not at plan time from the old secret.
data "cloudflare_zero_trust_tunnel_cloudflared_token" "site" {
  for_each   = local.tunnels
  provider   = cloudflare.slot[each.value.slot]
  account_id = local.connections[each.value.slot].account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.site[each.key].id
  depends_on = [cloudflare_zero_trust_tunnel_cloudflared.site]
}

# ---- logins ----------------------------------------------------------------------

# random_password, not random_string: a random_string's id is its value,
# and plans and applies print ids, CI logs included. A TOTP secret is 32
# base32 characters (160 bits).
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

# The Installer's login, one per site: a leaked one opens one site only.
resource "random_password" "installer" {
  for_each = local.sites
  length   = 24
  special  = false
}

resource "random_password" "installer_totp" {
  for_each         = local.sites
  length           = 32
  upper            = true
  lower            = false
  numeric          = false
  special          = true
  override_special = "234567"
}

locals {
  logins = {
    for slug in local.sites : slug => {
      ha_admin_username  = "fleet-admin"
      ha_admin_password  = random_password.admin[slug].result
      ha_admin_totp      = random_password.admin_totp[slug].result
      installer_username = "installer"
      installer_password = random_password.installer[slug].result
      installer_totp     = random_password.installer_totp[slug].result
    }
  }
}

# ---- site secrets ----------------------------------------------------------------

resource "vault_kv_secret_v2" "site" {
  for_each = local.sites
  mount    = "secret"
  name     = "ha-fleet/${each.key}"
  # Removing a site purges every version: a soft delete keeps the old
  # passwords recoverable with `vault kv undelete`.
  delete_all_versions = true
  data_json = jsonencode(merge(
    local.logins[each.key],
    {
      hostname           = local.hosts[local.live[each.key]]
      url                = "https://${local.hosts[local.live[each.key]]}"
      tunnel_id          = cloudflare_zero_trust_tunnel_cloudflared.site[local.live[each.key]].id
      tunnel_token       = data.cloudflare_zero_trust_tunnel_cloudflared_token.site[local.live[each.key]].token
      site_repo_ssh      = "ssh://git@git.viktorbarzin.me/ha-fleet/site-${each.key}.git"
      deploy_key_private = tls_private_key.deploy[each.key].private_key_openssh
    },
    { for key, t in local.tunnels : "tunnel_token_${t.slot}" => data.cloudflare_zero_trust_tunnel_cloudflared_token.site[key].token if t.slug == each.key },
    { for key, t in local.tunnels : "tunnel_id_${t.slot}" => cloudflare_zero_trust_tunnel_cloudflared.site[key].id if t.slug == each.key },
  ))
}

# What the fleet manager web app may read: the two logins and the hostname,
# no tunnel token and no deploy key.
resource "vault_kv_secret_v2" "login" {
  for_each            = local.sites
  mount               = "secret"
  name                = "ha-fleet-login/${each.key}"
  delete_all_versions = true
  data_json = jsonencode(merge(local.logins[each.key], {
    hostname = local.hosts[local.live[each.key]]
  }))
}

# ---- login brute-force limit ---------------------------------------------------

# A zone's one free rate-limit rule (Free plan: 10 s period and block), on
# the Home Assistant login flow of every fleet host in that zone. HA's own
# ip_ban bans an address after 5 failed logins; this stops a burst before it
# reaches the box. A cloudflare_ruleset owns its whole phase, so this is the
# only http_ratelimit rule on the zone while a fleet host is in it.
resource "cloudflare_ruleset" "login_ratelimit" {
  for_each    = local.zones
  provider    = cloudflare.slot[each.value.slot]
  zone_id     = each.key
  name        = "ha-fleet login rate limit"
  description = "Caps Home Assistant login attempts on the ha-fleet hosts (stacks/ha-fleet)."
  kind        = "zone"
  phase       = "http_ratelimit"
  rules = [
    {
      ref         = "ha_fleet_login"
      description = "ha-fleet /auth/login_flow: 5 requests per 10 s per IP"
      expression  = "(http.host in {${join(" ", [for h in each.value.hosts : "\"${h}\""])}} and starts_with(http.request.uri.path, \"/auth/login_flow\"))"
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
  value = {
    for slug in local.sites : slug => {
      url       = "https://${local.hosts[local.live[slug]]}"
      tunnel_id = cloudflare_zero_trust_tunnel_cloudflared.site[local.live[slug]].id
    }
  }
}
