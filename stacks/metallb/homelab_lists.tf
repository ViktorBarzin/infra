# The Homelab Service lists this stack builds on (Cloud spec 001-grants,
# BD14). They live in modules/cloud_homelab_services/lists.tf, shared with
# stacks/cloud, stacks/vault and stacks/cloudflared; this file reads them
# into locals of the same names, so a test can copy lists.tf in place of the
# module call.
#
#   cloud_lan  the cloud-lan pool's addresses (I10): auto-assign off, served
#              only to managed namespaces, split out of pool default

module "homelab_lists" {
  source = "../../modules/cloud_homelab_services"
}

locals {
  cloud_lan = module.homelab_lists.cloud_lan
}
