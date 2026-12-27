module "metallb" {
  source = "./modules/metallb"
  tier   = local.tiers.core

  cloud_lan_addresses = local.cloud_lan.addresses
  kube_config_path    = var.kube_config_path
}
