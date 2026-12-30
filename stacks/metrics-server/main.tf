variable "tls_secret_name" { type = string }

module "metrics-server" {
  source          = "./modules/metrics-server"
  tier            = local.tiers.cluster
  restart_group   = local.restart_groups.critical
  tls_secret_name = var.tls_secret_name
}
