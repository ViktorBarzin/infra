# The demo address, tatkovagradina.viktorbarzin.me, redirects to the same path
# and query on tatkovagradina.com since the launch (infra#307). Before it, the
# module's main ingress served the demo address; now the module host is the
# shop's own domain, so this route is all that answers the old name.
#
# The name has no record of its own: the viktorbarzin.me zone's proxied `*`
# CNAME takes public requests through the cluster tunnel to Traefik, and the
# internal DNS wildcard sends LAN requests to Traefik directly. Both reach
# this route. 301 for a GET, 308 for anything else (Traefik `permanent`).

locals {
  demo_host = "tatkovagradina.viktorbarzin.me"
}

resource "kubernetes_manifest" "demo_redirect" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "demo-redirect"
      namespace = module.app.namespace
    }
    spec = {
      redirectRegex = {
        regex       = "^https?://[^/]+(.*)$"
        replacement = "https://tatkovagradina.com$${1}"
        permanent   = true
      }
    }
  }
}

resource "kubernetes_manifest" "demo_redirect_route" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "demo-redirect"
      namespace = module.app.namespace
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [{
        match = "Host(`${local.demo_host}`)"
        kind  = "Rule"
        middlewares = [{
          name      = "demo-redirect"
          namespace = module.app.namespace
        }]
        services = [{
          kind = "TraefikService"
          name = "noop@internal"
        }]
      }]
      tls = {
        secretName = var.tls_secret_name
      }
    }
  }
  depends_on = [kubernetes_manifest.demo_redirect]
}
