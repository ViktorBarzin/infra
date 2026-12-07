variable "tls_secret_name" { type = string }

# wg0.conf, setup-firewall.sh and the interface key stay in Vault
# (secret/platform wireguard_*). ExternalSecrets copy them into the namespace,
# so this stack's state holds no value (ADR-0046).
module "wireguard" {
  source          = "./modules/wireguard"
  tls_secret_name = var.tls_secret_name
  tier            = local.tiers.core
}

# ESO adopted the Secret wg0-key on 2026-12-07 with the same data; the old
# resource only leaves the state.
removed {
  from = module.wireguard.kubernetes_secret.wg_0_key
  lifecycle {
    destroy = false
  }
}
