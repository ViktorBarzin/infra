variable "tier" { type = string }
variable "restart_group" {
  type = object({ group = string, class = string, gpu_class = string, hub = bool, ns_labels = map(string), ns_annotations = map(string) })
}
variable "proxmox_url" { type = string }
variable "proxmox_cluster_name" {
  type    = string
  default = "pve"
}
variable "kube_config_path" {
  type    = string
  default = ""
}
