# tofu test, offline (every provider mocked). From the module directory:
#   tofu init -backend=false && tofu test
# CI applies stacks/cloudflared (.woodpecker/default.yml, PLATFORM_STACKS)
# with Vault's ci role. When the first zone lands in cloud_zones, the apply
# writes the reconciler's DNS token to vault_kv_secret_v2.cloud_dns. Unless
# the ci policy (stacks/vault/main.tf) grants create, update and delete on
# that secret's data and metadata paths, that write fails 403. The token then
# never reaches the reconciler, and every domain Grant fails as
# dns_token_missing (Cloud spec 001-grants, domain.token-scope).
#
# This test reads the ci policy from stacks/vault/main.tf as text and checks
# it against the path the module writes. It reads exact path blocks only: a
# glob such as secret/data/cloud/* would grant the write too, but would also
# give CI the rest of secret/cloud/, which belongs to the reconciler.
mock_provider "cloudflare" {}
mock_provider "vault" {}

variables {
  zones = {
    "shop.example" = { zoneId = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", tunnel = "11111111-2222-3333-4444-555555555555", dnsOnlyCertificate = false }
  }
  dns_only_hosts    = []
  home              = { ipv4 = "176.12.22.76" }
  base_domain       = "viktorbarzin.me"
  base_zone_id      = "0123456789abcdef0123456789abcdef"
  cluster_tunnel_id = "11111111-2222-3333-4444-555555555555"
}

run "domain_token_scope_ci_may_write_the_dns_token" {
  command = plan

  assert {
    condition = alltrue([
      for kind in ["data", "metadata"] : alltrue([
        for cap in ["create", "update", "delete"] : strcontains(
          try(regex(
            "path \"secret/${kind}/${vault_kv_secret_v2.cloud_dns[0].name}\" \\{\\s*capabilities\\s*=\\s*\\[([^\\]]*)\\]",
            regex("(?s)resource \"vault_policy\" \"ci\" \\{.*?<<-EOT\\n(.*?)\\n\\s*EOT", file("${path.module}/../../../vault/main.tf"))[0]
          )[0], ""),
          "\"${cap}\""
        )
      ])
    ])
    error_message = "domain.token-scope: Vault's ci policy (stacks/vault/main.tf) must grant create, update and delete on secret/data/cloud/cloudflare-dns and secret/metadata/cloud/cloudflare-dns, or CI's apply of the first Cloud zone fails 403 and the reconciler never gets its DNS token."
  }
}
