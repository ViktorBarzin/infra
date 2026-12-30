module "cnpg" {
  source        = "./modules/cnpg"
  tier          = local.tiers.cluster
  restart_group = local.restart_groups.critical
}
