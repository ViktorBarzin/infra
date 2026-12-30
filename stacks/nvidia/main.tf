# =============================================================================
# NVIDIA Stack — GPU device plugin
# =============================================================================

variable "tls_secret_name" { type = string }

module "nvidia" {
  source          = "./modules/nvidia"
  tls_secret_name = var.tls_secret_name
  tier            = local.tiers.gpu
  # The gpu-operator chart pods keep their system-node-critical class.
  restart_group = local.restart_groups.critical
}
