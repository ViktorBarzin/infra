variable "tls_secret_name" { type = string }
variable "nfs_server" { type = string }
variable "mail_host" { type = string }

module "vaultwarden" {
  source          = "./modules/vaultwarden"
  tls_secret_name = var.tls_secret_name
  mail_host       = var.mail_host
  tier            = local.tiers.edge
  nfs_server      = var.nfs_server
  restart_group   = local.restart_groups.user_facing
}
