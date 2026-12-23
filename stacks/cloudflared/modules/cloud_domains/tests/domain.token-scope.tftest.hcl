# tofu test, offline (every provider mocked). From the module directory:
#   tofu init -backend=false && tofu test
# Cloud spec 001-grants, requirement domain.token-scope: Cloud's Cloudflare
# token covers only the custom zones an Operator added in infra, never the
# base domain zone. Also: tunnel rules per zone (I11) and DNS-only records
# (I16), and nothing at all while both lists are empty (BD20).
mock_provider "cloudflare" {}
mock_provider "vault" {}

variables {
  zones          = {}
  dns_only_hosts = []
  home           = { ipv4 = "176.12.22.76", ipv6 = "2001:470:5a7f:20::203" }
  base_domain    = "viktorbarzin.me"
  base_zone_id   = "0123456789abcdef0123456789abcdef"
  # A made-up tunnel id: the real one is a secret tfvar.
  cluster_tunnel_id = "11111111-2222-3333-4444-555555555555"
}

run "empty_lists_make_nothing" {
  command = plan
  assert {
    condition     = length(cloudflare_api_token.cloud_dns) == 0 && length(vault_kv_secret_v2.cloud_dns) == 0
    error_message = "no token and no Vault write while there is no Cloud zone"
  }
  assert {
    condition     = output.tunnel_ingress == [] && length(cloudflare_dns_record.dns_only_a) == 0 && length(cloudflare_dns_record.dns_only_aaaa) == 0
    error_message = "no tunnel rule and no record while the lists are empty"
  }
}

run "domain_token_scope_names_only_the_cloud_zones" {
  command = plan
  variables {
    zones = {
      "shop.example"  = { zoneId = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", tunnel = "11111111-2222-3333-4444-555555555555", dnsOnlyCertificate = false }
      "other.example" = { zoneId = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", tunnel = "99999999-2222-3333-4444-555555555555", dnsOnlyCertificate = false }
    }
  }
  assert {
    condition = jsondecode(cloudflare_api_token.cloud_dns[0].policies[0].resources) == {
      "com.cloudflare.api.account.zone.aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" = "*"
      "com.cloudflare.api.account.zone.bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" = "*"
    }
    error_message = "domain.token-scope: the token's resources are exactly the Cloud zones"
  }
  assert {
    condition     = !strcontains(cloudflare_api_token.cloud_dns[0].policies[0].resources, var.base_zone_id) && !strcontains(cloudflare_api_token.cloud_dns[0].policies[0].resources, "account.zone.*") && !strcontains(cloudflare_api_token.cloud_dns[0].policies[0].resources, "com.cloudflare.api.account.*")
    error_message = "domain.token-scope: the token never names the base domain zone, every zone or an account"
  }
  assert {
    condition     = length(cloudflare_api_token.cloud_dns[0].policies) == 1 && [for g in cloudflare_api_token.cloud_dns[0].policies[0].permission_groups : g.id] == ["4755a26eedb94da69e1066d98aa820be"] && cloudflare_api_token.cloud_dns[0].policies[0].effect == "allow"
    error_message = "domain.token-scope: DNS Write is the token's only permission"
  }
  assert {
    condition     = vault_kv_secret_v2.cloud_dns[0].mount == "secret" && vault_kv_secret_v2.cloud_dns[0].name == "cloud/cloudflare-dns" && vault_kv_secret_v2.cloud_dns[0].disable_read
    error_message = "the token goes to secret/cloud/cloudflare-dns, never secret/cloud/system, and is not read back"
  }
  assert {
    condition     = [for r in output.tunnel_ingress : r.hostname] == ["shop.example", "*.shop.example"]
    error_message = "the cluster tunnel gets rules only for zones it serves, the zone then its wildcard"
  }
  assert {
    condition     = alltrue([for r in output.tunnel_ingress : r.service == "https://traefik.traefik.svc.cluster.local:443" && r.origin_request.no_tls_verify])
    error_message = "the rules go to Traefik with no_tls_verify"
  }
}

run "domain_token_scope_refuses_the_base_domain_zone_id" {
  command = plan
  variables {
    zones = {
      "shop.example" = { zoneId = "0123456789abcdef0123456789abcdef", tunnel = "11111111-2222-3333-4444-555555555555", dnsOnlyCertificate = false }
    }
  }
  expect_failures = [cloudflare_api_token.cloud_dns]
}

run "domain_token_scope_refuses_the_base_domain_by_name" {
  command = plan
  variables {
    zones = {
      "apps.viktorbarzin.me" = { zoneId = "cccccccccccccccccccccccccccccccc", tunnel = "11111111-2222-3333-4444-555555555555", dnsOnlyCertificate = false }
    }
  }
  expect_failures = [cloudflare_api_token.cloud_dns]
}

run "domain_token_scope_refuses_a_wildcard_zone_id" {
  command = plan
  variables {
    zones = {
      "shop.example" = { zoneId = "*", tunnel = "11111111-2222-3333-4444-555555555555", dnsOnlyCertificate = false }
    }
  }
  expect_failures = [cloudflare_api_token.cloud_dns]
}

run "dns_only_hosts_get_non_proxied_records_in_the_base_zone" {
  command = plan
  variables {
    dns_only_hosts = ["Ftp.viktorbarzin.me"]
  }
  assert {
    condition     = cloudflare_dns_record.dns_only_a["ftp.viktorbarzin.me"].content == "176.12.22.76" && !cloudflare_dns_record.dns_only_a["ftp.viktorbarzin.me"].proxied && cloudflare_dns_record.dns_only_a["ftp.viktorbarzin.me"].zone_id == "0123456789abcdef0123456789abcdef"
    error_message = "an A record to the home IPv4, not proxied, in the base zone"
  }
  assert {
    condition     = cloudflare_dns_record.dns_only_aaaa["ftp.viktorbarzin.me"].content == "2001:470:5a7f:20::203" && !cloudflare_dns_record.dns_only_aaaa["ftp.viktorbarzin.me"].proxied
    error_message = "an AAAA record to the home IPv6"
  }
  assert {
    condition     = length(cloudflare_api_token.cloud_dns) == 0
    error_message = "a DNS-only host needs no token: infra makes the record"
  }
}

run "dns_only_hosts_without_home_ipv6_get_no_aaaa" {
  command = plan
  variables {
    dns_only_hosts = ["ftp.viktorbarzin.me"]
    home           = { ipv4 = "176.12.22.76", ipv6 = null }
  }
  assert {
    condition     = length(cloudflare_dns_record.dns_only_aaaa) == 0
    error_message = "no AAAA without a home IPv6 address"
  }
}

run "dns_only_host_outside_the_base_domain_is_refused" {
  command = plan
  variables {
    dns_only_hosts = ["shop.example"]
  }
  expect_failures = [cloudflare_dns_record.dns_only_a]
}
