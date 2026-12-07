variable "nfs_server" { type = string }

module "infra-maintenance" {
  source     = "./modules/infra-maintenance"
  nfs_server = var.nfs_server
}
