variable "nfs_server" { type = string }

# The CSI pods keep the chart's system-cluster-critical (controller) and
# system-node-critical (node plugin) classes; restart_group labels the namespace.
module "proxmox-csi" {
  source               = "./modules/proxmox-csi"
  tier                 = local.tiers.cluster
  restart_group        = local.rg
  proxmox_url          = "https://192.168.1.127:8006/api2/json"
  proxmox_cluster_name = "pve"
  kube_config_path     = var.kube_config_path
}
