# === The Precision's T3 host (ADR-0071) ======================================
# The T3 server of the account wizard-agent on the Dell Precision in London
# (Kubernetes node dell-worker, 192.168.8.20). Two kinds of client use it:
#
#   * wizard's T3 on the devvm links to it as the Linked environment
#     "Precision", so wizard's agents can run threads there. T3 links over
#     plain http only to loopback or a Tailscale address, so the devvm links
#     through this https host, as it does to the Windows environments
#     (windows.tf).
#   * wizard's own T3 apps (phone, desktop) add it as another machine, the
#     way they reach wizard's devvm T3 on t3.viktorbarzin.me.
#
#   devvm t3 ----> Traefik, route t3-precision-devvm (ClientIP 10.0.10.10) --+
#   native app --> Traefik, t3-precision-native / -native-ws (main.tf) -------+-> site tunnel
#   browser -----> Traefik, Authentik (wizard only) --------------------------+   -> 192.168.8.20:3773
#
# The host is published like each user's T3 host in main.tf: dns_type
# "proxied", browsers through Authentik forward-auth (a users-only entry for
# wizard in stacks/authentik/forward-auth-apps.json), and native apps through
# the Authentik-less carve-outs of local.t3_native_hosts, where T3's own
# pairing and bearer tokens are the gate. Differences: no t3-dispatch (there is
# no devvm user process to dispatch to), so the browser route goes straight to
# the laptop and T3's own sign-in applies after Authentik, and no guest route.
# tl-proxy-secret stays off every route: the laptop runs an agent account, and
# the secret must never reach a user's process (main.tf, SECURITY).
#
# The laptop side (account, T3, Agent screens, credentials, firewall) is
# installed by playbooks/physical-node.yml; its firewall admits port 3773 from
# Traefik's nodes, the pod network and the devvm. The laptop is off by default
# (`homelab precision on|off`), so every route answers 502 while it is off.
# Docs: docs/architecture/t3-precision.md.

locals {
  t3_precision_label = "t3-precision" # host = t3-precision.viktorbarzin.me
}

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

# Browser route: the catch-all Ingress for the host. The native carve-outs
# (main.tf) and the devvm route (below) sit above it by priority.
module "ingress_precision" {
  source          = "../../modules/kubernetes/ingress_factory"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.t3code.metadata[0].name
  name            = local.t3_precision_label
  service_name    = kubernetes_service.t3_precision.metadata[0].name
  tls_secret_name = var.tls_secret_name
  # Authentik forward-auth admits only wizard (users-only entry in
  # stacks/authentik/forward-auth-apps.json), so allowed_groups stays at the
  # default; T3's own sign-in follows on the laptop.
  auth = "required"
  extra_middlewares = [
    # Named through the resource so the Middleware exists before a router
    # points at it (Traefik disables a router whose middleware is missing).
    "t3code-${kubernetes_manifest.t3_frame_headers.manifest.metadata.name}@kubernetescrd",
  ]
  skip_default_rate_limit = true  # T3's cold client load, as on module.ingress in main.tf
  anti_ai_scraping        = false # behind Authentik
  skip_default_csp        = true  # the CSP comes from t3-frame-headers, as on module.ingress
  homepage_enabled        = false # wizard's tile is on t3.viktorbarzin.me
}

# The devvm's Linked environment route. The link makes calls the native
# carve-outs do not match (dynamic client registration and the consent
# decision under /oauth/mcp/, refresh at /oauth/mcp/token with no
# Authorization header), so the devvm keeps a route of its own that skips
# Authentik for every path, as the host did before it was published. ClientIP
# matches the TCP peer, never X-Forwarded-For. The devvm resolves the host to
# Traefik's internal address (split-horizon DNS), so its requests arrive from
# 10.0.10.10; requests through Cloudflare arrive from cloudflared pods and
# cannot match.
resource "kubernetes_manifest" "t3_precision_devvm_ingressroute" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "${local.t3_precision_label}-devvm"
      namespace = kubernetes_namespace.t3code.metadata[0].name
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [{
        kind        = "Rule"
        match       = "Host(`${local.t3_precision_label}.viktorbarzin.me`) && ClientIP(`10.0.10.10/32`)"
        priority    = 2000 # above the native carve-outs (1000)
        middlewares = [{ name = "retry", namespace = "traefik" }]
        services = [{
          name = kubernetes_service.t3_precision.metadata[0].name
          port = 80
        }]
      }]
      tls = {
        secretName = var.tls_secret_name
      }
    }
  }
}
