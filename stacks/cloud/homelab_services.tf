# The Homelab Service list (Cloud spec 001-grants, I1): what a Cloud Project
# may be granted past its own namespace. The lists live in
# modules/cloud_homelab_services/lists.tf, shared with the other stacks they
# shape (stacks/vault, stacks/metallb, stacks/cloudflared); this file reads
# them into locals of the same names for access_rules.tf and deploy_rules.tf,
# and publishes them to Cloud as one JSON document.
#
# The console and the reconciler mount ConfigMap cloud-homelab-services at
# /etc/cloud/homelab-services/ and read homelab-services.json through
# HOMELAB_SERVICES_FILE (console.tf, reconciler.tf). Cloud refuses a version
# it does not know. tests/cloud-homelab-services.test.sh parses the document
# with Cloud's own schema.

module "homelab_lists" {
  source = "../../modules/cloud_homelab_services"
}

locals {
  cloud_homelab_services        = module.homelab_lists.cloud_homelab_services
  cloud_grantable_vault_paths   = module.homelab_lists.cloud_grantable_vault_paths
  cloud_grantable_vault_roles   = module.homelab_lists.cloud_grantable_vault_roles
  cloud_vault                   = module.homelab_lists.cloud_vault
  cloud_grantable_cluster_roles = module.homelab_lists.cloud_grantable_cluster_roles
  cloud_lan                     = module.homelab_lists.cloud_lan
  cloud_zones                   = module.homelab_lists.cloud_zones
  cloud_dns_only_hosts          = module.homelab_lists.cloud_dns_only_hosts
  cloud_home                    = module.homelab_lists.cloud_home
  cloud_gpu                     = module.homelab_lists.cloud_gpu
  cloud_nfs_server              = module.homelab_lists.cloud_nfs_server
  cloud_homelab_services_json   = module.homelab_lists.json
}

# Names, destinations, env names and Vault paths only: no credential value.
resource "kubernetes_config_map_v1" "cloud_homelab_services" {
  metadata {
    name      = local.cloud_homelab_services_config_map
    namespace = module.console.namespace
  }
  data = {
    "homelab-services.json" = local.cloud_homelab_services_json
  }
}
