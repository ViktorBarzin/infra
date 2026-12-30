variable "nfs_server" { type = string }

module "nfs-csi" {
  source = "./modules/nfs-csi"
  tier   = local.tiers.cluster
  # The CSI pods keep the chart's system-cluster-critical class.
  restart_group = local.restart_groups.critical
  nfs_server    = var.nfs_server
}
