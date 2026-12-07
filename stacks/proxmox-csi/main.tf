variable "nfs_server" { type = string }

module "proxmox-csi" {
  source               = "./modules/proxmox-csi"
  tier                 = local.tiers.cluster
  proxmox_url          = "https://192.168.1.127:8006/api2/json"
  proxmox_cluster_name = "pve"
  kube_config_path     = var.kube_config_path
}
