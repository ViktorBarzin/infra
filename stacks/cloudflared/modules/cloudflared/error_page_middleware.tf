# Middleware `error-page` (spec 009, research R1 and R3): the error-page
# plugin in swap mode, on the websecure entrypoint of every router as
# traefik-error-page@kubernetescrd (stacks/traefik/modules/traefik/main.tf,
# which also ships the plugin code). On a browser page load it swaps a 500-504,
# and a 403 on a networkOnly host, for the shared Error page; every other
# answer passes unchanged (contracts/error-page-plugin.md).
#
# It lives in this stack, not in traefik, because the site list does
# (host_classes.tf): CI already applies this stack after any push that
# changes routing, so site names stay current with no new trigger.

# The one template and the words per cause (look.one-template). The Worker
# (worker.tf) reads the same module through module.error_page; declare it
# once per module directory.
module "error_page" {
  source = "../../../../modules/error_page"
}

locals {
  # Staged rollout (plan stages 3-4, research R8): while non-empty, the plugin
  # swaps only on these hosts. failover-canary and echo answer any status on
  # request. This widens to [] (every host, swap.every-host) once both pass
  # the quickstart checks from home and the 40-load regression set is
  # unchanged.
  error_page_include_hosts = ["failover-canary.viktorbarzin.me", "echo.viktorbarzin.me"]
}

# kubectl_manifest, not kubernetes_manifest: a plugin-shaped Middleware spec
# (spec.plugin.<name>) breaks kubernetes_manifest's type inference and taints
# on every apply (stacks/traefik/modules/traefik/middleware.tf, real-ip and
# crowdsec). causes and sites go in as JSON strings on purpose: Traefik
# decodes plugin config with mapstructure, which would mangle nested lists
# and maps of objects, and the plugin parses the strings itself.
resource "kubectl_manifest" "middleware_error_page" {
  yaml_body = yamlencode({
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "error-page"
      namespace = "traefik"
    }
    spec = {
      plugin = {
        error-page = {
          mode         = "swap"
          template     = module.error_page.template
          causes       = module.error_page.causes_json
          sites        = jsonencode(local.site_list)
          includeHosts = local.error_page_include_hosts
        }
      }
    }
  })

  lifecycle {
    # The websecure entrypoint names this Middleware for every router. An
    # entrypoint middleware that does not resolve invalidates every router on
    # websecure, so a destroy here (a moved resource, a deleted file) would
    # take every site down. Remove the entrypoint reference in the traefik
    # stack first, then this guard.
    prevent_destroy = true
  }
}
