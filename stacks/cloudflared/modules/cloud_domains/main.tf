# Cloud's custom zones and DNS-only hosts (Cloud spec 001-grants: I11, I12,
# I16; decisions D18 and D35; build decisions BD20 and BD22).
#
# The lists come from modules/cloud_homelab_services/lists.tf through the
# stack's homelab_lists.tf. Both are empty until an app that needs them moves
# to Cloud (BD20), so this module makes nothing today.
#
#   zones           for each zone whose names go through the cluster tunnel,
#                   tunnel rules for <zone> and *.<zone> to Traefik (output
#                   tunnel_ingress, which modules/cloudflared adds to the
#                   cluster tunnel's config). A zone in another Cloudflare
#                   account has its own tunnel, as tatkovagradina.com does
#                   (stacks/tatkovagradina/domain.tf), and gets its rules in the
#                   stack that runs that tunnel.
#                   One Cloudflare API token with DNS Write on exactly these
#                   zones, for Cloud's reconciler (modules/dns in the cloud
#                   repo makes a proxied CNAME per granted host). It never
#                   names the base domain zone (D35, domain.token-scope): the
#                   preconditions below refuse a plan that would.
#   dns_only_hosts  hosts of the base domain that a dnsOnly Grant serves
#                   without Cloudflare's proxy: a non-proxied A record to the
#                   home address, and AAAA where the home IPv6 ingress serves
#                   it. Infra makes these records, never Cloud. An Operator
#                   adds a host in the commit that goes with approving its
#                   Grant, and removes it after a revoke.

terraform {
  required_providers {
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5"
    }
    vault = {
      source = "hashicorp/vault"
    }
  }
}

variable "zones" {
  description = "Custom zones, zone name => zoneId, tunnel (the tunnel id its names go through) and dnsOnlyCertificate."
  type = map(object({
    zoneId             = string
    tunnel             = string
    dnsOnlyCertificate = bool
  }))

  # lists.tf publishes the same map as the Homelab Service list's zones[]
  # (modules/cloud_homelab_services), and Cloud refuses the whole list unless
  # each tunnel is a bare 8-4-4-4-12 hex id (homelabServiceListSchema). Cloud
  # writes the CNAME as <tunnel>.cfargotunnel.com itself.
  validation {
    condition     = alltrue([for z in values(var.zones) : can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", z.tunnel))])
    error_message = "Each zone's tunnel is the bare Cloudflare Tunnel id (8-4-4-4-12 lowercase hex), never <id>.cfargotunnel.com: Cloud refuses any other shape."
  }
}

variable "dns_only_hosts" {
  description = "Base domain hosts that get a non-proxied record to the home address."
  type        = list(string)
}

variable "home" {
  description = "The home addresses DNS-only records name. ipv6 null makes no AAAA record."
  type = object({
    ipv4 = string
    ipv6 = optional(string)
  })
}

variable "base_domain" {
  description = "The base domain (viktorbarzin.me). Never a Cloud zone."
  type        = string
}

variable "base_zone_id" {
  description = "The base domain's Cloudflare zone id. The DNS token must never name it."
  type        = string
}

variable "cluster_tunnel_id" {
  description = "The cluster tunnel (stacks/cloudflared). Zones whose tunnel is this one get rules in its config."
  type        = string
}

locals {
  # cloudflared's own defaults, spelled out as in modules/cloudflared: the v5
  # provider would otherwise plan them to null on every apply.
  origin_request = {
    no_tls_verify            = true
    connect_timeout          = 30
    disable_chunked_encoding = false
    http2_origin             = false
    keep_alive_connections   = 100
    keep_alive_timeout       = 90
    no_happy_eyeballs        = false
    tcp_keep_alive           = 30
    tls_timeout              = 10
    ca_pool                  = ""
    http_host_header         = ""
    origin_server_name       = ""
    proxy_type               = ""
  }

  # Traefik routes by host to each App's Ingress; behind the tunnel its default
  # certificate is enough (no_tls_verify), as for the base domain.
  tunnel_ingress = flatten([
    for zone in sort(keys(var.zones)) : [
      for hostname in [zone, "*.${zone}"] : {
        hostname       = hostname
        service        = "https://traefik.traefik.svc.cluster.local:443"
        origin_request = local.origin_request
      }
    ] if var.zones[zone].tunnel == var.cluster_tunnel_id
  ])

  # The DNS token's resources: one entry per Cloud zone, nothing else.
  dns_token_resources = { for zone, z in var.zones : "com.cloudflare.api.account.zone.${z.zoneId}" => "*" }

  # Zone names that are the base domain or under it.
  base_domain_zones = [for zone in keys(var.zones) : zone if lower(trimsuffix(zone, ".")) == lower(var.base_domain) || endswith(lower(trimsuffix(zone, ".")), ".${lower(var.base_domain)}")]

  dns_only_hosts = toset([for h in var.dns_only_hosts : lower(h)])
}

output "tunnel_ingress" {
  description = "Cluster tunnel rules for the zones whose tunnel is the cluster tunnel, <zone> then *.<zone>, before the tunnel's final 404 rule."
  value       = local.tunnel_ingress
}

output "dns_token_resources" {
  description = "What the DNS token reaches: zone resource => \"*\". Empty while there is no Cloud zone."
  value       = local.dns_token_resources
}

# ---- the reconciler's DNS token (I12, BD22) ---------------------------------
#
# DNS Write on each Cloud zone, nothing account-wide and no other permission.
# Cloudflare returns the value once, at creation, so the state keeps it (a
# Residual secret, ADR-0046). The stack writes it to Vault
# secret/cloud/cloudflare-dns key token, outside the hand-held
# secret/cloud/system, and stacks/cloud's ExternalSecret gives it to the
# reconciler as CLOUDFLARE_DNS_TOKEN_FILE. A new zone changes the token's
# policies in place, so the value stays. Rotate by tainting
# cloudflare_api_token.cloud_dns and bumping data_json_wo_version.
#
# CI applies this stack with Vault's ci role, so the ci policy
# (stacks/vault/main.tf) grants create, update and delete on
# secret/data/cloud/cloudflare-dns and secret/metadata/cloud/cloudflare-dns;
# tests/ci-vault-write.tftest.hcl fails without them. The stack's Cloudflare
# credential is the global API key (cloudflare_provider.tf), which creates
# user API tokens, as cloudflare_api_token.ha_fleet in this stack does.

locals {
  # Permission group id, zone scope; read from GET /user/tokens/permission_groups
  # on 2026-12-09 (stacks/cloudflared/ha-fleet-token.tf).
  dns_write_permission = "4755a26eedb94da69e1066d98aa820be"
}

resource "cloudflare_api_token" "cloud_dns" {
  count = length(var.zones) > 0 ? 1 : 0
  name  = "cloud reconciler DNS on Cloud zones only (managed by infra/stacks/cloudflared)"

  policies = [{
    effect            = "allow"
    permission_groups = [{ id = local.dns_write_permission }]
    resources         = jsonencode(local.dns_token_resources)
  }]

  lifecycle {
    # domain.token-scope: the token reaches the Cloud zones and nothing else,
    # and never the base domain zone (D35).
    precondition {
      condition     = !contains([for z in values(var.zones) : z.zoneId], var.base_zone_id)
      error_message = "domain.token-scope: a Cloud zone has the base domain's zone id; Cloud's DNS token must never reach it."
    }
    precondition {
      condition     = length(local.base_domain_zones) == 0
      error_message = "domain.token-scope: ${join(", ", local.base_domain_zones)} is the base domain or under it, never a Cloud zone. A base domain host is a dnsOnlyHosts entry."
    }
    precondition {
      condition     = alltrue([for k in keys(local.dns_token_resources) : can(regex("^com\\.cloudflare\\.api\\.account\\.zone\\.[0-9a-f]{32}$", k))]) && length(distinct([for z in values(var.zones) : z.zoneId])) == length(var.zones)
      error_message = "domain.token-scope: every Cloud zone has its own 32-hex zone id, so the token names single zones only."
    }
  }
}

resource "vault_kv_secret_v2" "cloud_dns" {
  count                = length(var.zones) > 0 ? 1 : 0
  mount                = "secret"
  name                 = "cloud/cloudflare-dns"
  data_json_wo         = jsonencode({ token = cloudflare_api_token.cloud_dns[0].value })
  data_json_wo_version = 1
  disable_read         = true
}

# ---- DNS-only hosts (I16) ---------------------------------------------------
#
# Records in the base domain zone, made with the stack's own provider, never
# with Cloud's token. TTL 1 is Cloudflare's automatic TTL, as for the other
# non-proxied records (modules/cloudflared).

resource "cloudflare_dns_record" "dns_only_a" {
  for_each = local.dns_only_hosts
  zone_id  = var.base_zone_id
  name     = each.key
  type     = "A"
  content  = var.home.ipv4
  proxied  = false
  ttl      = 1

  lifecycle {
    precondition {
      condition     = endswith(each.key, ".${lower(var.base_domain)}") && can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?$", trimsuffix(each.key, ".${lower(var.base_domain)}")))
      error_message = "DNS-only host ${each.key} must be one label under ${var.base_domain}."
    }
  }
}

# The home IPv6 ingress (pfSense HAProxy) carries 443 and 80, which is what a
# DNS-only App serves (docs/architecture/networking.md, "IPv6 Ingress").
resource "cloudflare_dns_record" "dns_only_aaaa" {
  for_each = var.home.ipv6 == null ? toset([]) : local.dns_only_hosts
  zone_id  = var.base_zone_id
  name     = each.key
  type     = "AAAA"
  content  = var.home.ipv6
  proxied  = false
  ttl      = 1
}
