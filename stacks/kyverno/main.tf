# =============================================================================
# Kyverno Stack — Policy engine
# =============================================================================

module "kyverno" {
  source        = "./modules/kyverno"
  restart_group = local.restart_groups.critical
}

# ESO adopted the two clone-source Secrets that the module used to write
# (ADR-0046). Forget them without deleting them.
removed {
  from = module.kyverno.kubernetes_secret.ghcr_credentials
  lifecycle {
    destroy = false
  }
}

removed {
  from = module.kyverno.kubernetes_secret.registry_credentials
  lifecycle {
    destroy = false
  }
}
