# The Homelab Service lists this stack builds on (Cloud spec 001-grants,
# BD14). They live in modules/cloud_homelab_services/lists.tf, shared with
# stacks/cloud, stacks/vault, stacks/metallb and stacks/cloudflared; this
# file reads them into locals of the same names, so a test can copy lists.tf
# in place of the module call.
#
#   cloud_zones  custom zones a domain Grant may name a host in; cloud-apps
#                (cloud-apps.tf) accepts /oauth2/callback on each zone's
#                apex and one label under it (domain.edge-sign-in-host)

module "homelab_lists" {
  source = "../../modules/cloud_homelab_services"
}

locals {
  cloud_zones = module.homelab_lists.cloud_zones
}
