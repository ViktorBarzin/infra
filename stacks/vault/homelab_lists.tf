# The Homelab Service lists this stack builds on (Cloud spec 001-grants,
# BD14). They live in modules/cloud_homelab_services/lists.tf, shared with
# stacks/cloud, stacks/metallb and stacks/cloudflared; this file reads them
# into locals of the same names, so a test can copy lists.tf in place of the
# module call.
#
#   cloud_homelab_services       each entry's credentials.path is a path
#                                the cloud-reconciler policy reads (I2,
#                                cloud_policies.tf)
#   cloud_grantable_vault_paths  the paths a vault Grant may copy keys from
#                                (I2)
#   cloud_grantable_vault_roles  the Kubernetes auth roles of vaultRole
#                                Grants (I17), each with namespace,
#                                serviceAccount and policies

module "homelab_lists" {
  source = "../../modules/cloud_homelab_services"
}

locals {
  cloud_homelab_services      = module.homelab_lists.cloud_homelab_services
  cloud_grantable_vault_paths = module.homelab_lists.cloud_grantable_vault_paths
  cloud_grantable_vault_roles = module.homelab_lists.cloud_grantable_vault_roles
}
