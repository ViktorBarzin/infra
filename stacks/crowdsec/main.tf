# =============================================================================
# CrowdSec Stack — Security/WAF
# =============================================================================

variable "tls_secret_name" { type = string }
variable "mysql_host" { type = string }
variable "postgresql_host" { type = string }
# The home WAN IPv4 (config.tfvars): CrowdSec never bans it
# (modules/crowdsec/main.tf, crowdsec_home_never_ban_*).
variable "public_ip" { type = string }

module "crowdsec" {
  source          = "./modules/crowdsec"
  tier            = local.tiers.cluster
  restart_group   = local.restart_groups.critical
  tls_secret_name = var.tls_secret_name
  mysql_host      = var.mysql_host
  postgresql_host = var.postgresql_host
  public_ip       = var.public_ip
}

# Moved to ExternalSecrets of the same name on 2026-12-07 (ADR-0046). ESO
# adopted both Secrets with the same data.
removed {
  from = module.crowdsec.kubernetes_secret.c2_mirror_config
  lifecycle {
    destroy = false
  }
}

removed {
  from = module.crowdsec.kubernetes_secret.firewall_bouncer_config
  lifecycle {
    destroy = false
  }
}

