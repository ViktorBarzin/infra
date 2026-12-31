# internal-view-sync: writes the Internal view of viktorbarzin.me (ADR-0047).
#
# The Public view (the Cloudflare zone) is the source. Each run, octoDNS reads
# it, the InternalView processor (files/internal-view/internal_view.py) maps
# the addresses by the Address rule and the Overrides below, and octoDNS
# writes the difference to the Technitium primary over RFC 2136, deleting
# every record the Public view does not explain. The replicas follow by AXFR.
#
# This task is the only writer of the viktorbarzin.me zone in Technitium. A hand
# edit there is reverted on the next run; change the Public view (Terraform)
# or the Overrides instead.
#
# The Loop task internal-view-sync (loop.tf; a CronJob until 2026-12-30) runs
# it hourly. After an apply that changed a Cloudflare record or the task's
# resources, scripts/tg-after-apply asks the Loop for a run, which task
# internal-view-sync-requested starts 2 minutes after the last such apply. octoDNS
# refuses a plan that updates or deletes more than 30% of the zone; the run
# then changes nothing and InternalViewSyncRefused fires. To apply a
# reviewed large plan: docs/runbooks/internal-view-sync.md.

variable "cloudflare_zone_id" { type = string }
variable "public_ip" { type = string }
variable "public_ipv6" { type = string }
# Vault KV path of the read-only Cloudflare token (stack root,
# internal_view_token.tf).
variable "internal_view_cloudflare_path" { type = string }

locals {
  # Overrides: names whose internal address differs from the Address rule.
  # A value is an IPv4 address, or "public" to keep the public answer.
  internal_view_overrides = {
    # Forgejo SSH on the shared MetalLB address; Traefik does not carry port 22.
    git = "10.0.20.200"
    # OPNsense, which routes SMTP/IMAP and the mail web UI by SNI.
    mail = "10.0.20.1"
    # coturn's own MetalLB address (stacks/coturn local.lb_ip).
    turn = "10.0.20.205"
    # The RustDesk server's own MetalLB address (stacks/rustdesk local.lb_ip).
    rustdesk = "10.0.20.209"
    # The KMS server's own MetalLB address (stacks/kms).
    vlmcs = "10.0.20.202"
    # Non-web ports on the WAN address (WireGuard hub 51821/udp, xray 8080), which
    # OPNsense reflects for LAN clients; Traefik does not carry them.
    vpn            = "public"
    "xray-reality" = "public"
  }

  # The live Traefik LoadBalancer address, so a renumbered Traefik moves the
  # Internal view on the next apply.
  internal_view_traefik_ip = data.kubernetes_service.traefik.status[0].load_balancer[0].ingress[0].ip

  internal_view_config = yamlencode({
    providers = {
      cloudflare = {
        class = "octodns_cloudflare.CloudflareProvider"
        token = "env/CLOUDFLARE_TOKEN"
        # One attempt per run: no retry after a 429 or 5xx.
        retry_count      = 0
        pagerules        = false
        records_per_page = 1000
      }
      technitium = {
        class         = "octodns_bind.Rfc2136Provider"
        # The pod's own IP, set by run.sh (loop.tf): the task runs in the
        # primary's pod, and a connection to its own ClusterIP hairpins and
        # leaves SNATed to the node's address, which the zone's update ACL
        # (the pod network, dynamic_updates.tf) refuses.
        host          = "env/TECHNITIUM_PRIMARY_IP"
        key_name      = "internal-view"
        key_secret    = "env/INTERNAL_VIEW_TSIG"
        key_algorithm = "hmac-sha256"
      }
    }
    processors = {
      internal-view = {
        class      = "internal_view.InternalView"
        traefik_ip = local.internal_view_traefik_ip
        wan_ipv4   = var.public_ip
        wan_ipv6   = var.public_ipv6
        overrides  = local.internal_view_overrides
        zone_id    = var.cloudflare_zone_id
        token_env  = "CLOUDFLARE_TOKEN"
        # Worker routes of this script front cluster hosts (stacks/cloudflared
        # worker.tf), so their hosts keep the Address rule.
        cluster_worker_scripts = ["outage-failover"]
      }
    }
    zones = {
      "viktorbarzin.me." = {
        sources    = ["cloudflare"]
        processors = ["internal-view"]
        targets    = ["technitium"]
      }
    }
  })
}

# The TSIG key the task signs its AXFR and updates with. The technitium-config
# Job (config.tf, policies in dynamic_updates.tf) installs it and lets it write
# any record type in viktorbarzin.me. 44 alphanumeric characters are valid
# base64 (33 bytes).
module "internal_view_tsig" {
  source     = "../../../../modules/vault/generated_secret"
  path       = "generated/technitium/internal-view-tsig"
  keys       = { secret = { length = 44 } }
  wo_version = 1
  external_secret = {
    namespace = kubernetes_namespace.technitium.metadata[0].name
    name      = "internal-view-tsig"
  }
}

resource "kubernetes_manifest" "internal_view_cloudflare" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "internal-view-cloudflare"
      namespace = kubernetes_namespace.technitium.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name           = "internal-view-cloudflare"
        creationPolicy = "Owner"
      }
      data = [
        { secretKey = "token", remoteRef = { key = var.internal_view_cloudflare_path, property = "token" } },
      ]
    }
  }
}

resource "kubernetes_config_map" "internal_view" {
  metadata {
    name      = "internal-view-sync"
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
  data = {
    "config.yaml"      = local.internal_view_config
    "internal_view.py" = file("${path.module}/files/internal-view/internal_view.py")
    "run.py"           = file("${path.module}/files/internal-view/run.py")
  }
}
