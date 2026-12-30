variable "tls_secret_name" { type = string }

module "reverse-proxy" {
  source          = "./modules/reverse_proxy"
  tls_secret_name = var.tls_secret_name
  restart_group   = local.restart_groups.critical
}
