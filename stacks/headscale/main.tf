variable "tls_secret_name" { type = string }
variable "nfs_server" { type = string }

locals {
  # The one place the headscale namespace's restart group is chosen.
  rg = local.restart_groups.critical
  # acl.hujson as canonical JSON for the registry: full-line // comments
  # removed, then parsed and re-encoded. jsondecode fails the plan if
  # someone adds an inline comment or a trailing comma, which this strip
  # does not handle and the registry could not parse.
  base_policy_json = jsonencode(jsondecode(replace(file("${path.module}/acl.hujson"), "/(?m)^\\s*//.*$/", "")))
}

module "headscale" {
  source          = "./modules/headscale"
  tls_secret_name = var.tls_secret_name
  nfs_server      = var.nfs_server
  # config.yaml and derp.yaml come from Vault (secret/platform headscale_config
  # and headscale_derp_map) through the ExternalSecret headscale-config, and
  # the UI's secrets through headscale-ui, so this state holds no value
  # (ADR-0046).
  #
  # SPLIT DNS: dns.nameservers.split inside the headscale_config value must
  # carry BOTH viktorbarzin.lan AND viktorbarzin.me, each pointing at
  # Technitium 10.0.20.201 (added 2026-08-31, Vault v58).
  #
  # Without the .me entry a tailnet client resolves it with the global public
  # nameservers, which answer every non-Cloudflare-proxied host with our own
  # WAN address 176.12.22.76. The client then has to hairpin off that public
  # IP, and NAT loopback on the CPE in front of pfSense does not reliably do
  # it. The failure is partial and therefore confusing: Cloudflare-proxied
  # hosts keep working because their traffic genuinely leaves and returns,
  # while directly-served ones hang. Technitium holds the split-horizon view
  # returning Traefik on 10.0.20.203, so tailnet clients resolve internally
  # and the hairpin disappears.
  #
  # The config lives in Vault, so none of this is visible in the repo.

  # POLICY: headscale keeps its policy in its database (policy.mode
  # database, set by the HEADSCALE_POLICY_MODE env var in the module). The
  # live policy is the base below plus the Device roles, and the device
  # registry (stacks/wifi, ADR-0059) is its only writer.
  #
  # The base is acl.hujson in this directory, NOT Vault (moved 2026-08-03).
  # It is git-crypt encrypted because its group blocks carry family email
  # addresses and the GitHub mirror is public. Terraform must read it as
  # plaintext, so apply only where `head -c 9 config.tfvars` does not print
  # GITCRYPT. This apply puts it in two places:
  #   - the ConfigMap headscale-acl, which the policy-seed init container
  #     loads into an empty database, and the break-glass copy for file mode;
  #   - Vault secret/headscale base_policy as canonical JSON, which the
  #     registry reads and re-pushes with the roles within about 6 minutes.
  # The stale Vault field secret/platform.headscale_acl is retained read-only
  # from before 2026-08-03; do not edit it.
  # Runbook: docs/runbooks/headscale-policy.md.
  headscale_acl    = file("${path.module}/acl.hujson")
  base_policy_json = local.base_policy_json
  tier             = local.tiers.core
  restart_group    = local.rg
}
