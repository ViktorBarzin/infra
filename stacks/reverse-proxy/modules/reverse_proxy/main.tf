# Reverse proxy for things in my infra that are 
# outside of K8S but would be nice to use the Nginx-ingress

variable "tls_secret_name" {}
variable "restart_group" {
  type = object({ group = string, class = string, gpu_class = string, hub = bool, ns_labels = map(string), ns_annotations = map(string) })
}

resource "kubernetes_namespace" "reverse-proxy" {
  metadata {
    labels = merge({
      # Edge proxy for services outside the cluster. Literal because this is a
      # module and the generated local.tiers lives in the stack root. Without
      # a tier label Kyverno injects no priority class (found 2026-10-02).
      tier = "3-edge"
    }, var.restart_group.ns_labels)
    name = "reverse-proxy"
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# https://opnsense.viktorbarzin.me/ — the OPNsense edge firewall (ADR-0038),
# on the address it took over from pfSense at the 2026-11-10 cutover (which
# also retired pfsense.viktorbarzin.me). Public behind
# Authentik (protected), Viktor's choice in the migration plan; OPNsense's own
# login sits behind it. The GUI listens on 8443, as pfSense's does, because
# the internal SNI frontend takes 443. The box allows this host name
# (webgui althostnames) and accepts 8443 on opt1 from the k8s nodes.
module "opnsense" {
  source           = "./factory"
  dns_type         = "proxied"
  name             = "opnsense"
  backend_ip       = "10.0.20.1"
  port             = 8443
  backend_protocol = "HTTPS"
  tls_secret_name  = var.tls_secret_name
  protected        = true
  extra_annotations = {
    "gethomepage.dev/enabled" : "true"
    "gethomepage.dev/description" : "Cluster Firewall"
    "gethomepage.dev/group" : "Identity & Security"
    "gethomepage.dev/icon" : "opnsense.png"
    "gethomepage.dev/name" : "OPNsense"
    # Read-only API user "homepage" (System Activity, Traffic only), created
    # by playbooks/opnsense.yml --tags users. Homepage fills the key and
    # secret from its env (stacks/homepage, homepage-widget-secrets), so this
    # state holds no credential (ADR-0046).
    "gethomepage.dev/widget.type" : "opnsense"
    "gethomepage.dev/widget.url" : "https://10.0.20.1:8443"
    "gethomepage.dev/widget.username" : "{{HOMEPAGE_VAR_OPNSENSE_KEY}}"
    "gethomepage.dev/widget.password" : "{{HOMEPAGE_VAR_OPNSENSE_SECRET}}"
    "gethomepage.dev/widget.fields" = "[\"cpu\", \"memory\", \"wanUpload\", \"wanDownload\"]"
  }
  depends_on = [kubernetes_namespace.reverse-proxy]
}

# Rate limit for the Synology DSM UI. One cold DSM load fires ~280 JS/CSS/PNG
# requests; the global 10/50 default answered 33 of them 429, which tripped
# crowdsecurity/http-429-abuse and banned Viktor's London /64 for 4h
# (2026-11-24). Same generous limit as ha-london.
resource "kubernetes_manifest" "nas_rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "nas-rate-limit"
      namespace = "reverse-proxy"
    }
    spec = {
      rateLimit = {
        average = 200
        burst   = 500
        # Bucket per IPv6 /64 (IPv4 unchanged); the key stays the TCP peer.
        sourceCriterion = {
          ipStrategy = { ipv6Subnet = 64 }
        }
      }
    }
  }
}

# https://nas.viktorbarzin.me/
module "nas" {
  source           = "./factory"
  dns_type         = "proxied"
  name             = "nas"
  external_name    = "nas.viktorbarzin.lan"
  port             = 5001
  tls_secret_name  = var.tls_secret_name
  backend_protocol = "HTTPS"
  max_body_size    = "0m"
  # depends_on on the rate-limit manifest avoids a dangling-reference window
  # that would 404 nas traffic (see ha-sofia / memory 768).
  depends_on = [
    kubernetes_namespace.reverse-proxy,
    kubernetes_manifest.nas_rate_limit,
  ]
  skip_global_rate_limit = true
  extra_middlewares = [
    "reverse-proxy-nas-rate-limit@kubernetescrd",
  ]
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Synology NAS"
    "gethomepage.dev/description"  = "Network storage"
    "gethomepage.dev/icon"         = "synology.png"
    "gethomepage.dev/group"        = "Infrastructure"
    "gethomepage.dev/pod-selector" = ""
  }
}

# https://files.viktorbarzin.me/
module "nas-files" {
  source            = "./factory"
  dns_type          = "non-proxied"
  name              = "files"
  external_name     = "nas.viktorbarzin.lan"
  port              = 5001
  tls_secret_name   = var.tls_secret_name
  backend_protocol  = "HTTPS"
  protected         = false # allow anyone to download files
  ingress_path      = ["/sharing", "/scripts", "/webman", "/wfmlogindialog.js", "/fsdownload"]
  max_body_size     = "0m"
  depends_on        = [kubernetes_namespace.reverse-proxy]
  extra_annotations = { "gethomepage.dev/enabled" = "false" }
}

# https://idrac.viktorbarzin.me/
# Stays on the direct route. The iDRAC8 takes up to 64 header fields and
# 32,768 bytes (measured 2026-09-22). The Cloudflare path sends it 32 fields,
# and a 33-field request with a 4,449-byte cookie jar (5,716 bytes in all) got
# a 200. On overflow it closes the connection rather than answering 413. To
# move it behind lean-proxy (lean_proxy.tf), add
#   header_allowlist    = { cookies = ["-http-session-", "tokenvalue", "_appwebSessionId_"], extra_headers = ["ST1", "ST2", "X-SYSMGMT-OPTIMIZE"] }
#   lean_proxy_selector = one(kubernetes_deployment.lean_proxy[*].spec[0].selector[0].match_labels)
# Those names come from bmclib's iDRAC8 client, not from this unit.
module "idrac" {
  source             = "./factory"
  dns_type           = "proxied"
  name               = "idrac"
  external_name      = "idrac.viktorbarzin.lan"
  port               = 443
  tls_secret_name    = var.tls_secret_name
  backend_protocol   = "HTTPS"
  strip_auth_headers = true
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "iDRAC"
    "gethomepage.dev/description"  = "Server management"
    "gethomepage.dev/icon"         = "dell.png"
    "gethomepage.dev/group"        = "Infrastructure"
    "gethomepage.dev/pod-selector" = ""
  }
  depends_on = [kubernetes_namespace.reverse-proxy]
}

module "tp-link-gateway" {
  source             = "./factory"
  dns_type           = "proxied"
  name               = "gw"
  backend_ip         = "192.168.1.1"
  port               = 443
  tls_secret_name    = var.tls_secret_name
  backend_protocol   = "HTTPS"
  depends_on         = [kubernetes_namespace.reverse-proxy]
  protected          = true
  strip_auth_headers = true
  # The Sofia home router: the GL.iNet Flint 4 since 2026-12-15 (the TP-Link
  # AX6000 before it). Through lean-proxy, which the AX6000 needed: it refused
  # more than 32 header fields or a 4,096-byte header block (lean_proxy.tf).
  # The Flint needs it too. GL's nginx sets large_client_header_buffers 2 2k,
  # so it answers 400 to one header line over 2,048 bytes or a header block
  # near 4 KB (measured on the LAN 2026-12-15: a 1,990-byte Cookie passes,
  # 2,100 fails; 45 short fields pass). Cookies scoped to .viktorbarzin.me
  # reach that size, and the hop sends only Admin-Token. Raising the buffer in
  # /etc/nginx/nginx.conf is not durable across GL firmware upgrades.
  # Login works through this path (Viktor, 2026-12-15). Admin-Token is the GL web UI's session cookie
  # (lean-proxy logged it as dropped on that login). The UI sends the session in
  # the RPC body too, but GL's LuCI pages and file downloads read the cookie.
  # The module keeps its old name so the apply does not recreate the resources.
  header_allowlist    = { cookies = ["Admin-Token"] }
  lean_proxy_selector = one(kubernetes_deployment.lean_proxy[*].spec[0].selector[0].match_labels)
  extra_annotations   = { "gethomepage.dev/enabled" = "false" }
}

# https://proxmox.viktorbarzin.me/
module "proxmox" {
  source           = "./factory"
  dns_type         = "proxied"
  name             = "proxmox"
  external_name    = "proxmox.viktorbarzin.lan"
  port             = 8006
  tls_secret_name  = var.tls_secret_name
  backend_protocol = "HTTPS"
  max_body_size    = "0" # unlimited
  depends_on       = [kubernetes_namespace.reverse-proxy]
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Proxmox"
    "gethomepage.dev/description"  = "Hypervisor"
    "gethomepage.dev/icon"         = "proxmox.png"
    "gethomepage.dev/group"        = "Infrastructure"
    "gethomepage.dev/pod-selector" = ""
  }
}

# https://docker.viktorbarzin.me/ (registry web UI)
module "docker-registry-ui" {
  source          = "./factory"
  dns_type        = "proxied"
  name            = "docker"
  external_name   = "docker-registry.viktorbarzin.lan"
  port            = 8080
  tls_secret_name = var.tls_secret_name
  depends_on      = [kubernetes_namespace.reverse-proxy]
  extra_annotations = {
    # Override middleware chain to remove rate-limit; the UI fires many API calls to list repos/tags
    "traefik.ingress.kubernetes.io/router.middlewares" = "traefik-csp-headers@kubernetescrd,traefik-authentik-forward-auth@kubernetescrd"
    "gethomepage.dev/enabled"                          = "true"
    "gethomepage.dev/name"                             = "Docker Registry"
    "gethomepage.dev/description"                      = "Container registry"
    "gethomepage.dev/icon"                             = "docker.png"
    "gethomepage.dev/group"                            = "Infrastructure"
    "gethomepage.dev/pod-selector"                     = ""
  }
}

# registry.viktorbarzin.me decommissioned 2026-05-07 (forgejo-registry-consolidation
# Phase 4). Forgejo at forgejo.viktorbarzin.me is the only writable private
# registry now. Pull-through caches stay on registry VM at 10.0.20.10:5000-5040.

# https://valchedrym.viktorbarzin.me/
module "valchedrym" {
  source            = "./factory"
  dns_type          = "proxied"
  name              = "valchedrym"
  external_name     = "valchedrym.viktorbarzin.lan"
  tls_secret_name   = var.tls_secret_name
  port              = 80
  backend_protocol  = "HTTP"
  depends_on        = [kubernetes_namespace.reverse-proxy]
  extra_annotations = { "gethomepage.dev/enabled" = "false" }
}

# https://ip150.viktorbarzin.me/
# Server has funky behaviour based on headers; works on some browrsers not others...
# module "valchedrym-ip150" {
#   source = "./factory"
#   name   = "ip150"
#   # external_name = "valchedrym.ddns.net"
#   external_name      = "192.168.0.10"
#   port               = 80
#   backend_protocol   = "HTTP"
#   use_proxy_protocol = false
#   tls_secret_name    = var.tls_secret_name
#   protected          = false
#   depends_on         = [kubernetes_namespace.reverse-proxy]
# }

# https://mladost3.viktorbarzin.me/
# LuCI on the Mladost 3 site router, reached over its WireGuard tunnel
# (mladost3.viktorbarzin.lan = 10.3.2.7). Public behind Authentik, same shape
# as valchedrym above.
module "mladost3" {
  source            = "./factory"
  dns_type          = "proxied"
  name              = "mladost3"
  external_name     = "mladost3.viktorbarzin.lan"
  tls_secret_name   = var.tls_secret_name
  port              = 80
  backend_protocol  = "HTTP"
  depends_on        = [kubernetes_namespace.reverse-proxy]
  extra_annotations = { "gethomepage.dev/enabled" = "false" }
}

# # https://server-switch.viktorbarzin.me/
# module "server-switch" {
#   source          = "./factory"
#   name            = "server-switch"
#   external_name   = "server-switch.viktorbarzin.lan"
#   port            = 80
#   tls_secret_name = var.tls_secret_name
#   depends_on      = [kubernetes_namespace.reverse-proxy]
# }

# https://ha-sofia.viktorbarzin.me/
resource "kubernetes_manifest" "ha_sofia_rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "ha-sofia-rate-limit"
      namespace = "reverse-proxy"
    }
    spec = {
      rateLimit = {
        # Bumped 100/200 -> 200/500 (2026-06-17): a cold HA-frontend load from a
        # new, empty-cache client bursts dozens of JS/icon chunks and 429'd.
        average = 200
        burst   = 500
        # Bucket per IPv6 /64 (IPv4 unchanged); the key stays the TCP peer.
        sourceCriterion = {
          ipStrategy = { ipv6Subnet = 64 }
        }
      }
    }
  }
}

# Per-service retry — bumps default (attempts=2) to 3 so transient DNS/connect
# stalls on the ha-sofia.viktorbarzin.lan ExternalName are absorbed before
# surfacing a 502. Drives bd code-rd1 Phase 2.2.
resource "kubernetes_manifest" "ha_sofia_retry" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "ha-sofia-retry"
      namespace = "reverse-proxy"
    }
    spec = {
      retry = {
        attempts        = 3
        initialInterval = "100ms"
      }
    }
  }
}

# Per-service ServersTransport — overrides the global 60s dialTimeout
# (set for Immich) with 500ms so a stall fails fast and the retry middleware
# kicks in instead of blocking the connection for seconds. Drives bd
# code-rd1 Phase 2.3.
resource "kubernetes_manifest" "ha_sofia_transport" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "ServersTransport"
    metadata = {
      name      = "ha-sofia-transport"
      namespace = "reverse-proxy"
    }
    spec = {
      forwardingTimeouts = {
        dialTimeout           = "500ms"
        responseHeaderTimeout = "30s"
        idleConnTimeout       = "90s"
      }
    }
  }
}

module "ha-sofia" {
  source          = "./factory"
  dns_type        = "non-proxied"
  name            = "ha-sofia"
  external_name   = "ha-sofia.viktorbarzin.lan"
  port            = 8123
  tls_secret_name = var.tls_secret_name
  # depends_on on the retry/transport manifests avoids a dangling-reference
  # window that would 404 ha-sofia traffic (memory 768: 2026-04-17 P0 outage).
  depends_on = [
    kubernetes_namespace.reverse-proxy,
    kubernetes_manifest.ha_sofia_retry,
    kubernetes_manifest.ha_sofia_transport,
  ]
  protected              = false
  skip_global_rate_limit = true
  extra_middlewares = [
    "reverse-proxy-ha-sofia-rate-limit@kubernetescrd",
    "reverse-proxy-ha-sofia-retry@kubernetescrd",
  ]
  extra_annotations = {
    "gethomepage.dev/enabled"                                = "true"
    "gethomepage.dev/name"                                   = "Home Assistant Sofia"
    "gethomepage.dev/description"                            = "Smart home hub"
    "gethomepage.dev/icon"                                   = "home-assistant.png"
    "gethomepage.dev/group"                                  = "Smart Home"
    "gethomepage.dev/pod-selector"                           = ""
    "traefik.ingress.kubernetes.io/service.serverstransport" = "reverse-proxy-ha-sofia-transport@kubernetescrd"
  }
}

# https://music-assistant.viktorbarzin.me/
module "music-assistant" {
  source          = "./factory"
  dns_type        = "non-proxied"
  name            = "music-assistant"
  external_name   = "ha-sofia.viktorbarzin.lan"
  port            = 8095
  tls_secret_name = var.tls_secret_name
  depends_on = [
    kubernetes_namespace.reverse-proxy,
    kubernetes_manifest.ha_sofia_retry,
    kubernetes_manifest.ha_sofia_transport,
  ]
  protected              = false
  skip_global_rate_limit = true
  extra_middlewares = [
    "reverse-proxy-ha-sofia-rate-limit@kubernetescrd",
    "reverse-proxy-ha-sofia-retry@kubernetescrd",
  ]
  extra_annotations = {
    "traefik.ingress.kubernetes.io/service.serverstransport" = "reverse-proxy-ha-sofia-transport@kubernetescrd"
  }
}

# Rate limit for ha-london — cold HA-frontend loads from a new, empty-cache
# client (e.g. the repurposed Portal) burst dozens of JS/icon chunks at once;
# the global 10/50 default 429'd them, blanking the dashboards. Generous own
# limit, mirroring ha-sofia. (2026-06-17)
resource "kubernetes_manifest" "ha_london_rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "ha-london-rate-limit"
      namespace = "reverse-proxy"
    }
    spec = {
      rateLimit = {
        average = 200
        burst   = 500
        # Bucket per IPv6 /64 (IPv4 unchanged); the key stays the TCP peer.
        sourceCriterion = {
          ipStrategy = { ipv6Subnet = 64 }
        }
      }
    }
  }
}

# https://ha-london.viktorbarzin.me/
module "ha-london" {
  source          = "./factory"
  dns_type        = "non-proxied"
  name            = "ha-london"
  external_name   = "ha-london.viktorbarzin.lan"
  port            = 8123
  tls_secret_name = var.tls_secret_name
  # HA-london is parked (VM 103 NIC held link_down); opt its ingress out of the
  # external-monitor-sync default so it stops the [External] ha-london "down"
  # alert. Re-enable (drop this) if HA-london comes back online. (2026-07-06)
  external_monitor = false
  # depends_on on the rate-limit manifest avoids a dangling-reference window
  # that would 404 ha-london traffic (see ha-sofia / memory 768).
  depends_on = [
    kubernetes_namespace.reverse-proxy,
    kubernetes_manifest.ha_london_rate_limit,
  ]
  protected              = false
  skip_global_rate_limit = true
  extra_middlewares = [
    "reverse-proxy-ha-london-rate-limit@kubernetescrd",
  ]
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Home Assistant London"
    "gethomepage.dev/description"  = "Smart home hub"
    "gethomepage.dev/icon"         = "home-assistant.png"
    "gethomepage.dev/group"        = "Smart Home"
    "gethomepage.dev/pod-selector" = ""
  }
}

# GL firmware 4.11 (on the London Flint since 2026-10-02) answers 403 to any
# request whose Host is not localhost or one of the router's own addresses.
# The allowlist is hardcoded in /usr/share/gl-ngx/oui-access.lua with no
# setting, so Traefik names the router by its tunnel address instead.
# customRequestHeaders treats Host specially and rewrites the request's Host.
resource "kubernetes_manifest" "london_host_header" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "london-host-header"
      namespace = "reverse-proxy"
    }
    spec = {
      headers = {
        customRequestHeaders = {
          Host = "10.3.2.6"
        }
      }
    }
  }
}

# https://london.viktorbarzin.me/
module "london" {
  source           = "./factory"
  dns_type         = "proxied"
  name             = "london"
  external_name    = "openwrt-london.viktorbarzin.lan"
  port             = 443
  tls_secret_name  = var.tls_secret_name
  backend_protocol = "HTTPS"
  protected        = true
  # The same firmware cut the router's header buffers to 1k / 2 x 2k, so a
  # single header over 2 KB gets a 400 (measured 2026-10-02). Dropping the
  # X-authentik-* lines keeps the request smaller; cookies still pass whole.
  strip_auth_headers = true
  extra_middlewares  = ["reverse-proxy-london-host-header@kubernetescrd"]
  depends_on         = [kubernetes_namespace.reverse-proxy, kubernetes_manifest.london_host_header]
  extra_annotations = {
    "gethomepage.dev/enabled" : "false"
    "gethomepage.dev/description" : "OpenWRT London"
    # gethomepage.dev/group: Media
    "gethomepage.dev/icon" : "openwrt.png"
    "gethomepage.dev/name" : "OpenWRT London"
    "gethomepage.dev/widget.type" : "openwrt"
    "gethomepage.dev/widget.url" : "https://100.64.0.14"
    # "gethomepage.dev/widget.token"    = var.homepage_token
    "gethomepage.dev/widget.username" : "homepage"
    "gethomepage.dev/widget.password" : "" # add later as Flint2's openwrt is a little odd
    "gethomepage.dev/pod-selector" : ""
  }
}
module "pi-lights" {
  source            = "./factory"
  dns_type          = "proxied"
  name              = "pi"
  external_name     = "ha-london.viktorbarzin.lan"
  port              = 5000
  tls_secret_name   = var.tls_secret_name
  protected         = true
  depends_on        = [kubernetes_namespace.reverse-proxy]
  extra_annotations = { "gethomepage.dev/enabled" = "false" }
}

# module "ups" { # .NET app doesn't work well behind host
#   source           = "./factory"
#   name             = "ups"
#   external_name    = "ups.viktorbarzin.lan"
#   backend_protocol = "HTTPS"
#   port             = 443
#   tls_secret_name  = var.tls_secret_name
#   # protected        = true
#   protected  = false
#   depends_on = [kubernetes_namespace.reverse-proxy]
#   extra_annotations = {
#     "nginx.ingress.kubernetes.io/upstream-vhost" : "",
#     # "nginx.ingress.kubernetes.io/proxy-set-header" : "Host: <>",
#   }
# }

module "mbp14" {
  source            = "./factory"
  dns_type          = "proxied"
  name              = "mbp14"
  external_name     = "mbp14.viktorbarzin.lan"
  port              = 4020
  tls_secret_name   = var.tls_secret_name
  protected         = true
  depends_on        = [kubernetes_namespace.reverse-proxy]
  extra_annotations = { "gethomepage.dev/enabled" = "false" }
}
