variable "tier" { type = string }
variable "proxmox_url" { type = string }
variable "proxmox_cluster_name" {
  type    = string
  default = "pve"
}
variable "kube_config_path" {
  type    = string
  default = ""
}
