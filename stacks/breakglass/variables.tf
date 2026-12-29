variable "public_ip" {
  description = "Homelab WAN IP (from config.tfvars). The only source allowed to SSH to the VM's public address."
  type        = string
}
