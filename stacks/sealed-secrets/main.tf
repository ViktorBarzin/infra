module "sealed-secrets" {
  source        = "./modules/sealed-secrets"
  tier          = local.tiers.cluster
  restart_group = local.restart_groups.critical
}
