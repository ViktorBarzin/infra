# === Windows linked environments (ADR-0054) ==================================
# Each devvm user's T3 links to their own T3 server on VM 300 (Emo's shared
# Win10 VM, 192.168.1.230), so their agents can run threads on Windows.
# T3 links over plain http only to loopback or a Tailscale address, so the
# devvm reaches each Windows T3 through this https route instead.
#
#   devvm t3 serve -> https://t3-windows[-emo].viktorbarzin.me (internal DNS,
#   Traefik 10.0.20.203, devvm-only allowlist) -> 192.168.1.230:<port>
#
# The Windows side (T3, Claude, firewall, console lock) is installed by
# scripts/windows-t3-deploy.py. Docs: docs/architecture/t3-windows.md.

locals {
  t3_windows = {
    wizard = { label = "t3-windows", port = 3773 }
    emo    = { label = "t3-windows-emo", port = 3774 }
  }
}

resource "kubernetes_service" "t3_windows" {
  for_each = local.t3_windows
  metadata {
    name      = "t3-windows-${each.key}"
    namespace = kubernetes_namespace.t3code.metadata[0].name
    labels    = { app = "t3-windows", user = each.key }
  }

  spec {
    port {
      name        = "http"
      port        = 80
      target_port = each.value.port
    }
  }
}

resource "kubernetes_endpoints" "t3_windows" {
  for_each = local.t3_windows
  metadata {
    name      = "t3-windows-${each.key}"
    namespace = kubernetes_namespace.t3code.metadata[0].name
  }

  subset {
    address {
      ip = "192.168.1.230"
    }
    port {
      name = "http"
      port = each.value.port
    }
  }
}

# Only the devvm links to these hosts. Traefik's LoadBalancer keeps the client
# IP (externalTrafficPolicy Local), so the allowlist sees 10.0.10.10.
resource "kubernetes_manifest" "t3_windows_devvm_only" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "t3-windows-devvm-only"
      namespace = kubernetes_namespace.t3code.metadata[0].name
    }
    spec = {
      ipAllowList = { sourceRange = ["10.0.10.10/32"] }
    }
  }
}

module "ingress_windows" {
  source          = "../../modules/kubernetes/ingress_factory"
  for_each        = local.t3_windows
  dns_type        = "internal"
  namespace       = kubernetes_namespace.t3code.metadata[0].name
  name            = each.value.label # host = <label>.viktorbarzin.me
  service_name    = kubernetes_service.t3_windows[each.key].metadata[0].name
  tls_secret_name = var.tls_secret_name
  # Authentik would break the link, which is a bearer-token client; the
  # devvm-only allowlist below keeps every other client out.
  # auth = "app": T3's own pairing code + OAuth bearer tokens
  auth = "app"
  extra_middlewares = [
    "t3code-${kubernetes_manifest.t3_windows_devvm_only.manifest.metadata.name}@kubernetescrd",
  ]
  anti_ai_scraping        = false # machine-only client behind a /32 allowlist
  turnstile               = false # machine-only client
  skip_default_rate_limit = true  # one client, bursty link traffic
  skip_default_csp        = true  # no browser uses this host
  external_monitor        = false # no alerting (ADR-0054)
  homepage_enabled        = false # not a page anyone opens
}
