# The Homelab Service lists this stack builds on (Cloud spec 001-grants,
# BD14). They live in modules/cloud_homelab_services/lists.tf, shared with
# stacks/cloud, stacks/vault and stacks/metallb; this file reads them into
# locals of the same names, so a test can copy lists.tf in place of the
# module call.
#
#   cloud_zones           custom zones (I11 tunnel rules, I12 the DNS edit
#                         token on these zones only); never the base domain
#   cloud_dns_only_hosts  base domain hosts that get a non-proxied record to
#                         the home address (I16)
#   cloud_home            the home IPv4 and IPv6 addresses those records name

module "homelab_lists" {
  source = "../../modules/cloud_homelab_services"
}

locals {
  cloud_zones          = module.homelab_lists.cloud_zones
  cloud_dns_only_hosts = module.homelab_lists.cloud_dns_only_hosts
  cloud_home           = module.homelab_lists.cloud_home
}
