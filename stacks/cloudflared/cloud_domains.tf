# Cloud's custom zones and DNS-only hosts (Cloud spec 001-grants, I11, I12,
# I16): tunnel rules per zone on the cluster tunnel, the reconciler's DNS
# token on those zones only (Vault secret/cloud/cloudflare-dns), and a
# non-proxied record per DNS-only host. The lists are in homelab_lists.tf and
# start empty (BD20), so this makes nothing until an app needs it.
# modules/cloud_domains/tests/domain.token-scope.tftest.hcl checks that the
# token never reaches the base domain zone.

module "cloud_domains" {
  source = "./modules/cloud_domains"

  zones             = local.cloud_zones
  dns_only_hosts    = local.cloud_dns_only_hosts
  home              = local.cloud_home
  base_domain       = "viktorbarzin.me"
  base_zone_id      = var.cloudflare_zone_id
  cluster_tunnel_id = var.cloudflare_tunnel_id
}
