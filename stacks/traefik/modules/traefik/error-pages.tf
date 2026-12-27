# Error pages (spec 009). The error-page plugin on the websecure entrypoint
# (main.tf, Middleware `error-page` owned by stacks/cloudflared) swaps a 5xx,
# and the network-block 403, for the shared Error page. This file holds the
# catch-all route for unrouted hosts and the two old errors Middlewares, now
# no-ops until no ingress names them (plan stage 6).

# The one template and the words per cause (look.one-template).
module "error_page" {
  source = "../../../../modules/error_page"
}

# `error-pages` (500-504) and `error-pages-403` used to send those answers to
# the tarampampam/error-pages service. The plugin does that job for every host
# now, so both keep their names, which about 113 ingresses still list, and do
# nothing: a Middleware an ingress names must exist, or Traefik drops that
# router. Clearing a header nobody sends is the no-op. Plan stage 6 removes
# every reference (ingress_factory, stacks/immich, stacks/tv, stacks/t3code),
# then these two resources.
resource "kubernetes_manifest" "middleware_error_pages" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "error-pages"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      headers = {
        customRequestHeaders = { "X-Retired-Error-Pages" = "" }
      }
    }
  }

  depends_on = [helm_release.traefik]
}

resource "kubernetes_manifest" "middleware_error_pages_403" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "error-pages-403"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      headers = {
        customRequestHeaders = { "X-Retired-Error-Pages" = "" }
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# Default TLSStore — serves wildcard cert for unknown hosts instead of self-signed fallback
resource "kubernetes_manifest" "tlsstore_default" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "TLSStore"
    metadata = {
      name      = "default"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      defaultCertificate = {
        secretName = var.tls_secret_name
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# The error-page plugin in unknown-host mode (swap.unknown-host): it answers
# every request itself with 404, the "No site at <host>" page on a page load
# and Traefik's plain "404 page not found" otherwise, so no path on a dead
# host (a deleted Cloud App's /healthz included) ever reads 200. kubectl_manifest
# for the same reason as the plugin Middlewares in middleware.tf.
resource "kubectl_manifest" "middleware_error_page_unknown_host" {
  yaml_body = yamlencode({
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "error-page-unknown-host"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      plugin = {
        error-page = {
          mode     = "unknown-host"
          template = module.error_page.template
          causes   = module.error_page.causes_json
        }
      }
    }
  })

  depends_on = [helm_release.traefik]
}

# Catch-all IngressRoute — serves 404 for unmatched *.viktorbarzin.me hosts (lowest priority)
# Only matches *.viktorbarzin.me — non-viktorbarzin.me domains get TLS rejection (no matching router)
# This prevents leaking the wildcard cert to attackers who point arbitrary domains at our IP
resource "kubernetes_manifest" "ingressroute_catchall" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "catchall-error-pages"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [{
        match    = "HostRegexp(`^(.+\\.)?viktorbarzin\\.me$`)"
        kind     = "Rule"
        priority = 1
        middlewares = [
          { name = "rate-limit", namespace = kubernetes_namespace.traefik.metadata[0].name },
          { name = kubectl_manifest.middleware_error_page_unknown_host.name, namespace = kubernetes_namespace.traefik.metadata[0].name },
        ]
        # The plugin answers every request, so the service is never called.
        services = [{
          kind = "TraefikService"
          name = "noop@internal"
        }]
      }]
      tls = {}
    }
  }

  depends_on = [helm_release.traefik, kubectl_manifest.middleware_error_page_unknown_host]
}
