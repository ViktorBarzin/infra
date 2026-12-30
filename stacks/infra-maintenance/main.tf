variable "nfs_server" { type = string }

module "infra-maintenance" {
  source     = "./modules/infra-maintenance"
  nfs_server = var.nfs_server
  # The CronJobs run in "default", which has no restart-group label and so
  # counts as 1-critical (ADR-0066). The etcd jobs keep system-cluster-critical.
  restart_group = local.restart_groups.critical
}
