# Valia sites (ADR-0018): small static sites authored by Valia in Google Drive,
# served OFF-INFRA on Cloudflare Pages. Registering a new site = one entry in
# local.sites (plus Valia sharing the folder with vbarzin@gmail.com). Full
# runbook: docs/runbooks/valia-sites.md
#
# No sync since 2026-12-27: Viktor retired the valia-sites-sync CronJob, its
# namespace and its image (R730 disk-operations plan), so Drive edits no longer
# reach the sites and a deploy is a hand `wrangler pages deploy` (runbook).
#
# Per site this stack fans out:
#   - cloudflare_pages_project + custom domain <name>.viktorbarzin.me
#   - public proxied CNAME <name> -> <project>.pages.dev   (manage_dns gate)
#   (the LAN gets the same CNAME from internal-view-sync, which copies the
#   Public view: ADR-0047)

locals {
  cloudflare_account_id = "02e035473cfc4834fb10c5d35470d8b4" # vbarzin@gmail.com's account (not a secret)

  # THE site registry. Keys are the public subdomain (English, Viktor picks —
  # CONTEXT.md "Valia site"). folder_id = the Drive folder Valia shared (the
  # Content folder); src_path = subfolder holding servable files ("" = root);
  # entry_file = what / must serve (staged as index.html at deploy time).
  # manage_dns = false parks a site's public CNAME (and so its internal one) while the
  # name is still owned elsewhere (used for the stem95su ingress cutover).
  sites = {
    bridge = {
      folder_id  = "1YWwAtSTsJD9HOzckGRIFXigWqCgYSGEa" # "мост" — ОбУ „Отец Паисий“
      src_path   = ""
      entry_file = "index.html"
      manage_dns = true
    }
    stem95su = {
      folder_id  = "1cmOI2jRyBJdnrVPgbr4kx2cx_4DY6pm_" # "claude" — 95. СУ STEM board
      src_path   = "stem claude/files"
      entry_file = "stem_board.html"
      manage_dns = true
    }
  }

  dns_managed_sites = { for k, v in local.sites : k => v if v.manage_dns }
}

# ---------------------------------------------------------------------------
# Cloudflare Pages: project + custom domain per site
# ---------------------------------------------------------------------------

resource "cloudflare_pages_project" "site" {
  for_each          = local.sites
  account_id        = local.cloudflare_account_id
  name              = each.key
  production_branch = "main"

  # fail_open defaults to true in Cloudflare provider v5. stem95su was created
  # with false, and with deployment_configs omitted the provider planned a
  # perpetual update on it. Stating the default here converges both projects.
  deployment_configs = {
    preview    = { fail_open = true }
    production = { fail_open = true }
  }
}

# bridge was created by hand (wrangler) on 2026-07-03 and adopted with import
# stanzas (project, custom domain, CNAME); those were dropped once adopted.
resource "cloudflare_pages_domain" "site" {
  for_each     = local.sites
  account_id   = local.cloudflare_account_id
  project_name = cloudflare_pages_project.site[each.key].name
  name         = "${each.key}.viktorbarzin.me"
}

# Public proxied CNAME. Gated on manage_dns: a site whose name is still served
# by an in-cluster ingress keeps its ingress_factory record until cutover
# (two records can't share one name).
resource "cloudflare_dns_record" "site" {
  for_each = local.dns_managed_sites
  zone_id  = var.cloudflare_zone_id
  name     = each.key
  content  = cloudflare_pages_project.site[each.key].subdomain
  type     = "CNAME"
  proxied  = true
  ttl      = 1
}
