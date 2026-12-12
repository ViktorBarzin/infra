# ha-fleet: the per-site resources of the Home Assistant fleet
# (https://pages.viktorbarzin.me/shared/2026-12-08-ha-fleet/, docs/architecture/ha-fleet.md).
#
# A site is one Home Assistant box at a client. Its list lives in Vault, not
# here: secret/ha-fleet/_sites, key "sites", a JSON map of slug -> {serial,
# profile, location, timezone, own_domain, tunnels, exempt,
# store_login_version, store_id, renaming_to, renamed_from}. This repo is
# public and a site is a client's home, so the repo holds no site.
# `homelab fleet` edits that map and applies this stack.
#
# Per site this makes the private site repo with its site.yml and deploy
# key, the site's Home Assistant admin login and Installer login, its backup
# key, reset token and backup store login, and one Cloudflare Tunnel with its
# hostname per element of the site's "tunnels" list. It writes them to
# secret/ha-fleet/<slug>, and the logins, backup key and store login with the
# hostname to secret/ha-fleet-login/<slug>, the only path the fleet manager
# web app reads. The Cloudflare rate limit on the login flow is one ruleset
# per zone.

# ---- Cloudflare ------------------------------------------------------------------

# The fleet's one Cloudflare token, made by stacks/cloudflared
# (ha-fleet-token.tf): a user token of Viktor's Cloudflare login with Tunnel
# Write on every account and DNS Write, Zone WAF Write and Zone Read on every
# zone, so one provider reaches every client's account. Each tunnel element
# names its own account and zone. The stack never uses the Global API key of
# the generated cloudflare_provider.tf.
ephemeral "vault_kv_secret_v2" "cf_seed" {
  mount = "secret"
  name  = "ha-fleet/_cf_seed"
}

provider "cloudflare" {
  api_token = ephemeral.vault_kv_secret_v2.cf_seed.data["api_token"]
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

# The same bot through Gitea's API, for the one file svalabs/forgejo cannot
# write: the site repo's site.yml (terragrunt.hcl adds the provider).
provider "gitea" {
  base_url = "https://forgejo.viktorbarzin.me"
  token    = ephemeral.vault_kv_secret_v2.forgejo.data["forgejo_token"]
}

# The site list is private but not a Secret value: kv_field keeps only it.
module "sites" {
  source = "../../modules/vault/kv_field"
  path   = "ha-fleet/_sites"
  field  = "sites"
}

locals {
  # Only the slugs and the tunnel lists reach this stack's plan. A neutral
  # code is the advised slug: CI logs and resource names show it.
  site_map = jsondecode(module.sites.value)
  sites    = toset(keys(local.site_map))

  # `homelab fleet rename <old> <new>` marks the old entry with renaming_to
  # before it moves this stack's state to the new keys, and clears the mark
  # when it writes the entry under the new slug. In between, the state and
  # the site list disagree, and a plan would destroy the Site: the repo, the
  # tunnel and the logins. The precondition on forgejo_organization.ha_fleet
  # fails every plan while a mark is set. renamed_from is the rename's own
  # record for a rerun until its last step; a second precondition fails a
  # plan that brings the old slug back before then.
  renaming = { for slug, site in local.site_map : slug => site.renaming_to if try(site.renaming_to, "") != "" }
  reused   = { for slug, site in local.site_map : slug => site.renamed_from if contains(keys(local.site_map), coalesce(try(site.renamed_from, null), "-")) }

  # A site's tunnels: [{gen, rotation, domain, host_prefix, account_id,
  # zone_id}], written by `homelab fleet`. The LAST element is the live one:
  # the site's hostname points at it. A rotation bumps the live element's
  # rotation (same tunnel, new secret); a move appends an element with the
  # next gen where the box now belongs, and drops the old one once the box
  # runs the new one.
  tunnels = merge({}, [
    for slug, site in local.site_map : {
      for t in site.tunnels : "${slug}/${t.gen}" => merge(t, { slug = slug })
    }
  ]...)
  live = { for slug, site in local.site_map : slug => "${slug}/${site.tunnels[length(site.tunnels) - 1].gen}" }

  # The hostname of a tunnel is <host_prefix><slug>.<domain>.
  hosts = { for key, t in local.tunnels : key => "${t.host_prefix}${t.slug}.${t.domain}" }

  # One login rate limit per zone in use, over the hosts of every tunnel in it.
  zones = {
    for zone in distinct([for t in values(local.tunnels) : t.zone_id]) : zone =>
    sort([for key, t in local.tunnels : local.hosts[key] if t.zone_id == zone])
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

  lifecycle {
    precondition {
      condition = length(local.renaming) == 0
      error_message = join("; ", [
        for old, new in local.renaming : "a rename of ${old} to ${new} is unfinished; finish it with homelab fleet rename ${old} ${new}"
      ])
    }
    precondition {
      condition = length(local.reused) == 0
      error_message = join("; ", [
        for new, old in local.reused : "site ${old} was renamed to ${new} and that rename is unfinished; finish it with homelab fleet rename ${old} ${new} before you use the slug ${old} again"
      ])
    }
  }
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

# The site's settings, which the Box reads at each Run. fleet_guard_exempt is
# the site's "exempt" list from _sites (homelab fleet exempt): the sources the
# Box's guard never blocks. The content is sensitive because an IPv6 /64 can
# be the client's public prefix, and plans print to CI logs.
resource "gitea_repository_file" "site_settings" {
  for_each       = local.sites
  username       = forgejo_organization.ha_fleet.name
  name           = forgejo_repository.site[each.key].name
  branch         = "main"
  file_path      = "site.yml"
  overwrite      = true
  commit_message = "site.yml: the site's settings from the site list (stacks/ha-fleet)"
  content = sensitive(join("", [
    "# Written by infra stacks/ha-fleet from the site list; an edit here is overwritten.\n",
    yamlencode({ fleet_guard_exempt = try(local.site_map[each.key].exempt, []) }),
  ]))
}

resource "tls_private_key" "deploy" {
  for_each  = local.sites
  algorithm = "ED25519"
}

# Read-write: the box pushes its configuration export here. The title is the
# same for every site: a title change replaces the key destroy-first, so a
# title that named the slug would leave a renamed Site's Box without a key
# if the create failed.
resource "forgejo_deploy_key" "site" {
  for_each      = local.sites
  repository_id = forgejo_repository.site[each.key].id
  key           = trimspace(tls_private_key.deploy[each.key].public_key_openssh)
  title         = "Box deploy key"
  read_only     = false
}

# ---- tunnels ---------------------------------------------------------------------

# One tunnel per element of a site's tunnels list, keyed "<slug>/<gen>". The
# secret is new for each rotation: a rotation PATCHes the same tunnel with it
# (tunnel_secret does not force a new tunnel in provider 5.28.1).
resource "random_bytes" "tunnel_secret" {
  for_each = local.tunnels
  length   = 32
  keepers = {
    rotation = each.value.rotation
  }
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "site" {
  for_each      = local.tunnels
  account_id    = each.value.account_id
  name          = "ha-fleet-${each.value.slug}-${each.value.gen}"
  config_src    = "cloudflare"
  tunnel_secret = random_bytes.tunnel_secret[each.key].base64

  lifecycle {
    precondition {
      condition     = each.value.domain != "" && can(regex("^[0-9a-f]{32}$", each.value.account_id)) && can(regex("^[0-9a-f]{32}$", each.value.zone_id))
      error_message = "A tunnel needs a domain and a 32-hex account_id and zone_id."
    }
  }
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "site" {
  for_each   = local.tunnels
  account_id = each.value.account_id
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
  zone_id  = each.value.zone_id
  name     = local.hosts[each.key]
  type     = "CNAME"
  content  = "${cloudflare_zero_trust_tunnel_cloudflared.site[each.key].id}.cfargotunnel.com"
  proxied  = true
  ttl      = 1
  comment  = "ha-fleet site ${each.value.slug}, tunnel ${each.value.gen} (stacks/ha-fleet)"

  lifecycle {
    precondition {
      condition     = length(distinct(values(local.hosts))) == length(local.hosts)
      error_message = "Two tunnels have the same hostname: a site lists the same domain and host prefix twice."
    }
  }
}

# depends_on: a rotation changes the secret in place, and the token must be
# read after that change, not at plan time from the old secret.
data "cloudflare_zero_trust_tunnel_cloudflared_token" "site" {
  for_each   = local.tunnels
  account_id = each.value.account_id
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

# The fleet user's console password, one per site, for a keyboard at the
# box when nothing else gets in. SSH stays key-only. The box gets only the
# bcrypt hash (bundle console_password_hash); Ubuntu's crypt reads $2a$.
resource "random_password" "console" {
  for_each = local.sites
  length   = 24
  special  = false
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
      console_username   = "fleet"
      console_password   = random_password.console[slug].result
    }
  }
}

# ---- backups and Reset -----------------------------------------------------------

# The backup store's secrets (stacks/ha-fleet-backups). Only master is used:
# each Site's store password is derived from it. A data source, not an
# ephemeral read, because the password goes into the two site secrets below,
# which are not write-only; the state also holds url and admin_password.
data "vault_kv_secret_v2" "backups" {
  mount = "secret"
  name  = "ha-fleet-backups"
}

# The key every backup of the Site is encrypted with (Home Assistant's backup
# password). No keepers: a new key would leave the Site's older backups
# unreadable to its Home Assistant.
resource "random_password" "backup_key" {
  for_each = local.sites
  length   = 32
  special  = false
}

# The token the Site's Home Assistant sends to its Box to ask for a Reset.
resource "random_password" "reset_token" {
  for_each = local.sites
  length   = 48
  special  = false
}

locals {
  # A Site's store login is site-<id>-v<N>, its password the lowercase hex
  # sha256 of "<master>:<id>:<N>", with <id> its store id, as the store's fleet_auth.py checks it.
  # N is the site entry's store_login_version, 1 when absent; raising it
  # replaces that Site's login only (docs/architecture/ha-fleet.md, "Backups").
  store_login_version = { for slug in local.sites : slug => try(local.site_map[slug].store_login_version, 1) }
  # The store id is the slug the Site was added with (_sites store_id,
  # absent means the slug). It names the Site's store folder and login, and
  # a rename keeps it, so Home Assistant's backup location keeps working.
  store_id = { for slug in local.sites : slug => try(local.site_map[slug].store_id, slug) }
  backups = {
    for slug in local.sites : slug => {
      backup_key     = random_password.backup_key[slug].result
      store_username = "site-${local.store_id[slug]}-v${local.store_login_version[slug]}"
      store_password = sha256("${data.vault_kv_secret_v2.backups.data["master"]}:${local.store_id[slug]}:${local.store_login_version[slug]}")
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
    local.backups[each.key],
    {
      reset_token        = random_password.reset_token[each.key].result
      hostname           = local.hosts[local.live[each.key]]
      url                = "https://${local.hosts[local.live[each.key]]}"
      tunnel_id          = cloudflare_zero_trust_tunnel_cloudflared.site[local.live[each.key]].id
      tunnel_token       = data.cloudflare_zero_trust_tunnel_cloudflared_token.site[local.live[each.key]].token
      site_repo_ssh      = "ssh://git@git.viktorbarzin.me/ha-fleet/site-${each.key}.git"
      deploy_key_private = tls_private_key.deploy[each.key].private_key_openssh
      # The bundle's copy; the web app's login path does not need it.
      console_password_hash = random_password.console[each.key].bcrypt_hash
    },
    { for key, t in local.tunnels : "tunnel_token_${t.gen}" => data.cloudflare_zero_trust_tunnel_cloudflared_token.site[key].token if t.slug == each.key },
    { for key, t in local.tunnels : "tunnel_id_${t.gen}" => cloudflare_zero_trust_tunnel_cloudflared.site[key].id if t.slug == each.key },
  ))

  lifecycle {
    # A rename changes the path: write the new one before the old one goes.
    create_before_destroy = true
    precondition {
      condition     = can(regex("^[1-9][0-9]{0,5}$", tostring(local.store_login_version[each.key])))
      error_message = "store_login_version must be a whole number of at least 1."
    }
  }
}

# What the fleet manager web app may read: the logins, the backup key, the
# store login and the hostname; no tunnel token, no deploy key and no reset
# token.
resource "vault_kv_secret_v2" "login" {
  for_each            = local.sites
  mount               = "secret"
  name                = "ha-fleet-login/${each.key}"
  delete_all_versions = true
  lifecycle {
    create_before_destroy = true
  }
  data_json = jsonencode(merge(local.logins[each.key], local.backups[each.key], {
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
  zone_id     = each.key
  name        = "ha-fleet login rate limit"
  description = "Caps Home Assistant login attempts on the ha-fleet hosts (stacks/ha-fleet)."
  kind        = "zone"
  phase       = "http_ratelimit"
  rules = [
    {
      ref         = "ha_fleet_login"
      description = "ha-fleet /auth/login_flow: 5 requests per 10 s per IP"
      expression  = "(http.host in {${join(" ", [for h in each.value : "\"${h}\""])}} and starts_with(http.request.uri.path, \"/auth/login_flow\"))"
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
