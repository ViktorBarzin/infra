# tofu test, offline (every provider mocked). From the module directory:
#   tofu init -backend=false && tofu test
# Cloud spec 001-grants, domain.record-and-route: lists.tf's cloud_zones map
# (zone => {zoneId, tunnel, dnsOnlyCertificate}) is what this module takes and
# what modules/cloud_homelab_services publishes as the list's zones[]. Its
# tunnel is the bare tunnel id: equal to cluster_tunnel_id for the tunnel
# rules here, and the 8-4-4-4-12 hex shape Cloud's homelabServiceListSchema
# accepts. Cloud appends .cfargotunnel.com when it writes a CNAME.
mock_provider "cloudflare" {}
mock_provider "vault" {}

variables {
  zones          = {}
  dns_only_hosts = []
  home           = { ipv4 = "176.12.22.76", ipv6 = null }
  base_domain    = "viktorbarzin.me"
  base_zone_id   = "0123456789abcdef0123456789abcdef"
  # A made-up tunnel id: the real one is a secret tfvar.
  cluster_tunnel_id = "11111111-2222-3333-4444-555555555555"
}

run "a_bare_tunnel_id_equal_to_the_cluster_tunnel_gets_the_rules" {
  command = plan
  variables {
    zones = {
      "shop.example" = { zoneId = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", tunnel = "11111111-2222-3333-4444-555555555555", dnsOnlyCertificate = false }
    }
  }
  assert {
    condition     = [for r in output.tunnel_ingress : r.hostname] == ["shop.example", "*.shop.example"]
    error_message = "a zone whose bare tunnel id is the cluster tunnel's gets <zone> and *.<zone> rules"
  }
  assert {
    # The list's zones[] entry, built as lists.tf builds it.
    condition     = alltrue([for zone, z in var.zones : can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", merge({ zone = zone }, z).tunnel)) && merge({ zone = zone }, z).tunnel == var.cluster_tunnel_id])
    error_message = "the published zones[].tunnel is a plain 8-4-4-4-12 hex id, the shape Cloud accepts"
  }
}

run "a_tunnel_hostname_is_refused" {
  command = plan
  variables {
    zones = {
      "shop.example" = { zoneId = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", tunnel = "11111111-2222-3333-4444-555555555555.cfargotunnel.com", dnsOnlyCertificate = false }
    }
  }
  expect_failures = [var.zones]
}
