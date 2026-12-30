variable "tls_secret_name" { type = string }

module "traefik" {
  source          = "./modules/traefik"
  tier            = local.tiers.core
  restart_group   = local.restart_groups.critical
  tls_secret_name = var.tls_secret_name
  # The live Ingress list for the CRS hosts (modules/traefik/crs-hosts.tf).
  kube_config_path = var.kube_config_path
}

# Moved to the ExternalSecret auth-proxy-htpasswd on 2026-12-07 (ADR-0046).
# ESO adopted the Secret with the same data.
removed {
  from = module.traefik.kubernetes_secret.auth_proxy_htpasswd
  lifecycle {
    destroy = false
  }
}

