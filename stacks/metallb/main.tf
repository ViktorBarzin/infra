module "metallb" {
  source        = "./modules/metallb"
  tier          = local.tiers.core
  restart_group = local.restart_groups.critical

  cloud_lan_addresses = local.cloud_lan.addresses
  kube_config_path    = var.kube_config_path
}
