# === The Precision linked environment (ADR-0071) =============================
# wizard's T3 on the devvm links to the T3 server of the account wizard-agent on
# the Dell Precision in London (Kubernetes node dell-worker, 192.168.8.20), so
# his agents can run threads there. Same route as the Windows environments
# (windows.tf): T3 links over plain http only to loopback or a Tailscale
# address, so the devvm reaches the laptop through this https host.
#
#   devvm t3 -> https://t3-precision.viktorbarzin.me (internal DNS, Traefik,
#   devvm-only allowlist) -> site tunnel -> 192.168.8.20:3773
#
# The laptop side (account, T3, Agent screens, credentials) is installed by
# playbooks/physical-node.yml. The laptop is off by default (`homelab precision
# on|off`), so this route answers 502 while it is off.
# Docs: docs/architecture/t3-precision.md.

resource "kubernetes_service" "t3_precision" {
  metadata {
    name      = "t3-precision"
    namespace = kubernetes_namespace.t3code.metadata[0].name
    labels    = { app = "t3-precision" }
  }

  spec {
    port {
      name        = "http"
      port        = 80
      target_port = 3773
    }
  }
}

resource "kubernetes_endpoints" "t3_precision" {
  metadata {
    name      = "t3-precision"
    namespace = kubernetes_namespace.t3code.metadata[0].name
  }

  subset {
    address {
      ip = "192.168.8.20"
    }
    port {
      name = "http"
      port = 3773
    }
  }
}

module "ingress_precision" {
  source          = "../../modules/kubernetes/ingress_factory"
  dns_type        = "internal"
  namespace       = kubernetes_namespace.t3code.metadata[0].name
  name            = "t3-precision" # host = t3-precision.viktorbarzin.me
  service_name    = kubernetes_service.t3_precision.metadata[0].name
  tls_secret_name = var.tls_secret_name
  # auth = "app": T3's own pairing code + OAuth bearer tokens; the devvm-only
  # allowlist (windows.tf) keeps every other client out.
  auth = "app"
  extra_middlewares = [
    "t3code-${kubernetes_manifest.t3_windows_devvm_only.manifest.metadata.name}@kubernetescrd",
  ]
  anti_ai_scraping        = false # machine-only client behind a /32 allowlist
  turnstile               = false # machine-only client
  skip_default_rate_limit = true  # one client, bursty link traffic
  skip_default_csp        = true  # no browser uses this host
  homepage_enabled        = false # not a page anyone opens
}
