# =============================================================================
# Monitoring Stack — Prometheus / Grafana / Loki
# =============================================================================

variable "tls_secret_name" { type = string }
variable "nfs_server" { type = string }
variable "mysql_host" { type = string }
# Supplied globally by config.tfvars. Read by the Goldmane edge-trail Grafana
# datasource (goldmane_edges_datasource.tf).
variable "postgresql_host" { type = string }
variable "monitoring_idrac_username" { type = string }

# Credentials reach the cluster through ExternalSecrets
# (modules/monitoring/secrets.tf), so this stack reads no Vault path and its
# state holds no secret value (ADR-0046).
module "monitoring" {
  source           = "./modules/monitoring"
  tls_secret_name  = var.tls_secret_name
  nfs_server       = var.nfs_server
  mysql_host       = var.mysql_host
  postgresql_host  = var.postgresql_host
  idrac_username   = var.monitoring_idrac_username
  kube_config_path = var.kube_config_path
  tier             = local.tiers.cluster
  restart_group    = local.restart_groups.user_facing
}
