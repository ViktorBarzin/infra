variable "tls_secret_name" { type = string }
variable "nfs_server" { type = string }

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

  # ACL source of truth is acl.hujson in this directory, NOT Vault (moved
  # 2026-08-03). It is git-crypt encrypted because its group blocks carry family
  # email addresses and the GitHub mirror is public. Terraform reads it as
  # plaintext only from the main checkout — a worktree apply would render
  # ciphertext into the ConfigMap and break every client's policy. The stale
  # Vault field secret/platform.headscale_acl is retained read-only as a
  # break-glass copy; do not edit it.
  headscale_acl = file("${path.module}/acl.hujson")
  tier          = local.tiers.core
}
