module "pvc_autoresizer" {
  source        = "./modules/pvc-autoresizer"
  tier          = local.tiers.cluster
  restart_group = local.restart_groups.critical
}
