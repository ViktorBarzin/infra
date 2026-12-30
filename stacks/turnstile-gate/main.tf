# CLOUDFLARE TURNSTILE GATE for the public *.viktorbarzin.me sites.
# Design: docs/plans/2026-10-16-turnstile-sitewide-design.md. Started as the
# Forgejo canary of 2026-10-15 (Turnstile let ~0.8% of crawler IPs through,
# Anubis ~42%).
#
# Request path on a gated site (ingress_factory `turnstile = true`, after real-ip):
#   strip          deletes any client-sent X-Turnstile-Pass, so only the gate sets it
#   auth / auth-standard
#                  forwardAuth -> nginx shim -> gate /auth. 200 + X-Turnstile-Pass
#                  = let through; 200 without it = Anubis decides; 403 = the
#                  Turnstile page, on the URL the visitor asked for.
#   anubis         (standard sites only) forwardAuth -> shim -> the shared
#                  Anubis below; the shim answers 200 itself when the header is set.
# `auth` is the STRICT variant, for sites behind their own Anubis (only a solved
# Turnstile skips it); `auth-standard` is for every other site.
#
# The challenge page posts the token cross-origin to challenge.viktorbarzin.me,
# which sets one pass cookie for the whole domain (30 days).
#
# GLOBAL SWITCH: local.mode. "on" challenges; "anubis" never challenges and
# sends browsers asking for HTML to Anubis; "open" never challenges and leaves
# every site as it was before Turnstile. One apply of this stack flips them all.
#
# Fails open: the shim turns a gate or Anubis timeout or 5xx into a plain 200.
# The shim itself is the one hard dependency (forwardAuth to a dead address is
# a 500), hence two replicas and a PDB.
#
# REMOVAL ORDER MATTERS. Traefik drops a router whose middleware does not
# exist, so every ingress that references turnstile-gate-* (ingress_factory
# attaches strip to every Anubis-fronted ingress) must stop doing so, and be
# applied, before this stack is destroyed.

variable "tls_secret_name" {
  type      = string
  sensitive = true
}

locals {
  rg               = local.restart_groups.critical
  name             = "turnstile-gate"
  domain           = "viktorbarzin.me"
  challenge_host   = "challenge.${local.domain}"
  anubis_host      = "anubis.${local.domain}"
  action           = "site-gate"
  mode             = "on" # the global switch: on | anubis | open
  anubis_check_uri = "/.within.website/x/cmd/anubis/api/check"
  # Mirrors var.trusted_local_cidrs in modules/kubernetes/anubis_instance.
  trusted_cidrs = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "fc00::/7", "fe80::/10"]
  gate_labels   = { app = local.name }
  shim_labels   = { app = "${local.name}-shim" }
}

# The Cloudflare account, pinned from config.tfvars. Never
# data.cloudflare_accounts...result[0]: the API key sees more than one account,
# the list order is not stable, and on 2026-12-12 result[0] became the other
# account, so this stack planned to replace its widget (and authentik's lookup
# of the widget found none).
variable "cloudflare_account_id" { type = string }

# Managed mode: Cloudflare decides per visitor whether a checkbox is needed.
# The registrable domain covers every subdomain. Resource name kept from the
# canary so the sitekey does not change.
resource "cloudflare_turnstile_widget" "forgejo_gate" {
  account_id = var.cloudflare_account_id
  name       = "site-gate"
  domains    = [local.domain]
  mode       = "managed"
}

# The pass-cookie signing key (ADR-0046): generated into Vault, never into
# state. ESO copies it into the Secret turnstile-gate-cookie. Bump wo_version
# to rotate it; every pass cookie then becomes invalid and visitors solve the
# challenge again.
module "cookie_key" {
  source     = "../../modules/vault/generated_secret"
  path       = "generated/turnstile-gate/cookie"
  keys       = { "cookie-key" = { length = 48 } }
  wo_version = 1
  external_secret = {
    namespace = kubernetes_namespace.gate.metadata[0].name
    name      = "${local.name}-cookie"
  }
}

# Moved to module.cookie_key on 2026-12-07 without a new value: the old
# random_password seeded Vault first, so pass cookies stay valid.
removed {
  from = random_password.cookie_key
  lifecycle {
    destroy = false
  }
}

resource "kubernetes_namespace" "gate" {
  metadata {
    name = local.name
    labels = merge({
      "istio-injection" : "disabled"
      # edge, not aux: every gated site's requests pass through the shim.
      tier = local.tiers.edge
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_secret" "gate" {
  metadata {
    name      = local.name
    namespace = kubernetes_namespace.gate.metadata[0].name
  }
  data = {
    # Residual secret (ADR-0046): Cloudflare returns the widget secret, so
    # it stays in this stack's encrypted state.
    "turnstile-secret" = cloudflare_turnstile_widget.forgejo_gate.secret
  }
}

resource "kubernetes_config_map" "gate" {
  metadata {
    name      = local.name
    namespace = kubernetes_namespace.gate.metadata[0].name
  }
  data = {
    "gate.py"          = file("${path.module}/files/gate.py")
    "forgejo_rules.py" = file("${path.module}/files/forgejo_rules.py")
  }
}

resource "kubernetes_deployment" "gate" {
  metadata {
    name      = local.name
    namespace = kubernetes_namespace.gate.metadata[0].name
    labels    = local.gate_labels
  }
  spec {
    replicas = 2
    selector {
      match_labels = local.gate_labels
    }
    template {
      metadata {
        labels = local.gate_labels
        annotations = {
          # Roll the pods when the script or a site-rules module changes.
          "turnstile-gate/gate-sha" = sha256(join("", [for f in ["gate.py", "forgejo_rules.py"] : file("${path.module}/files/${f}")]))
        }
      }
      spec {
        priority_class_name = local.rg.class
        topology_spread_constraint {
          max_skew           = 1
          topology_key       = "kubernetes.io/hostname"
          when_unsatisfiable = "ScheduleAnyway"
          label_selector {
            match_labels = local.gate_labels
          }
        }
        container {
          name    = "gate"
          image   = "python:3.15-slim"
          command = ["python3", "-u", "/app/gate.py"]
          env {
            name  = "TURNSTILE_SITEKEY"
            value = cloudflare_turnstile_widget.forgejo_gate.id
          }
          env {
            name = "TURNSTILE_SECRET"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.gate.metadata[0].name
                key  = "turnstile-secret"
              }
            }
          }
          env {
            name = "COOKIE_KEY"
            value_from {
              secret_key_ref {
                name = module.cookie_key.secret_name
                key  = "cookie-key"
              }
            }
          }
          env {
            name  = "GATE_DOMAIN"
            value = local.domain
          }
          env {
            name  = "CHALLENGE_ORIGIN"
            value = "https://${local.challenge_host}"
          }
          env {
            name  = "GATE_MODE"
            value = local.mode
          }
          env {
            name  = "TURNSTILE_ACTION"
            value = local.action
          }
          env {
            name  = "TRUSTED_CIDRS"
            value = join(",", local.trusted_cidrs)
          }
          port {
            container_port = 8080
          }
          volume_mount {
            name       = "gate"
            mount_path = "/app"
            read_only  = true
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            period_seconds = 10
          }
          resources {
            requests = {
              cpu    = "25m"
              memory = "48Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }
        }
        volume {
          name = "gate"
          config_map {
            name = kubernetes_config_map.gate.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].labels["tier"],                                                       # stamped by Kyverno sync-tier-label-from-namespace
    ]
  }
}

resource "kubernetes_service" "gate" {
  metadata {
    name      = local.name
    namespace = kubernetes_namespace.gate.metadata[0].name
    labels    = local.gate_labels
  }
  spec {
    selector = local.gate_labels
    port {
      name        = "http"
      port        = 80
      target_port = 8080
    }
  }
}

resource "kubernetes_pod_disruption_budget_v1" "gate" {
  metadata {
    name      = local.name
    namespace = kubernetes_namespace.gate.metadata[0].name
  }
  spec {
    min_available = 1
    selector {
      match_labels = local.gate_labels
    }
  }
}

# The fail-open shim, same idea as bot_block_proxy_config in
# stacks/traefik/modules/traefik/main.tf: the gate's 403 and Anubis's redirect
# pass through, anything either cannot answer becomes a plain 200. Writes
# never reach the gate at all.
resource "kubernetes_config_map" "shim" {
  metadata {
    name      = "${local.name}-shim"
    namespace = kubernetes_namespace.gate.metadata[0].name
  }
  data = {
    "default.conf" = <<-EOT
      # Gate down: standard sites get the pass header (fail open, as before
      # Turnstile), strict sites get none and fall back to their own Anubis.
      # A map, not an `if` with add_header: nginx copies the outer add_header
      # into the if block, so the strict branch sent the header too (found in
      # the 2026-10-16 fail-open drill). An empty value sends no header.
      map $arg_variant $gate_down_pass {
          strict  "";
          default "1";
      }
      upstream gate {
          server ${kubernetes_service.gate.metadata[0].name}.${kubernetes_namespace.gate.metadata[0].name}.svc.cluster.local:80;
          keepalive 16;
      }
      upstream anubis {
          server ${module.anubis.service_name}.${kubernetes_namespace.gate.metadata[0].name}.svc.cluster.local:${module.anubis.service_port};
          keepalive 16;
      }
      server {
          listen 8080;
          # Same reason as bot-block-proxy: browsers carry large cookie piles
          # for *.viktorbarzin.me, and forwardAuth passes them all through.
          client_header_buffer_size 8k;
          large_client_header_buffers 8 256k;
          access_log off;
          proxy_http_version 1.1;
          proxy_pass_request_body off;
          proxy_intercept_errors on;
          proxy_connect_timeout 1s;
          proxy_send_timeout 3s;
          proxy_read_timeout 3s;

          # /auth?variant=strict is the strict variant; the query string
          # passes through to the gate unchanged.
          location = /auth {
              if ($http_x_forwarded_method !~ ^(GET|HEAD)$) {
                  return 200;
              }
              proxy_pass http://gate;
              proxy_set_header Connection "";
              proxy_set_header Content-Length "";
              error_page 500 502 503 504 = @gate_down;
          }
          # Gate down: standard sites let everything through with the header
          # (as they were before Turnstile; without it every API call would go
          # to Anubis), strict sites fall back to their own Anubis.
          location @gate_down {
              add_header X-Turnstile-Pass $gate_down_pass;
              return 200;
          }
          # The shared Anubis, for standard sites. The gate's header (set by
          # the previous forwardAuth, and stripped from clients at the edge)
          # means the visitor already passed, so Anubis is not asked at all.
          location = /anubis {
              if ($http_x_turnstile_pass = "1") {
                  return 200;
              }
              if ($http_x_forwarded_method !~ ^(GET|HEAD)$) {
                  return 200;
              }
              proxy_pass http://anubis${local.anubis_check_uri};
              proxy_set_header Host $http_x_forwarded_host;
              proxy_set_header Connection "";
              proxy_set_header Content-Length "";
              # 400: Anubis refusing a redirect target or a missing header.
              error_page 400 500 502 503 504 = @open;
          }
          location @open {
              return 200;
          }
          location = /healthz {
              return 200 "ok";
          }
      }
    EOT
  }
}

resource "kubernetes_deployment" "shim" {
  metadata {
    name      = "${local.name}-shim"
    namespace = kubernetes_namespace.gate.metadata[0].name
    labels    = local.shim_labels
  }
  spec {
    replicas = 2
    selector {
      match_labels = local.shim_labels
    }
    template {
      metadata {
        labels = local.shim_labels
        annotations = {
          # nginx does not reload a ConfigMap-mounted config on its own.
          "turnstile-gate/shim-sha" = sha256(kubernetes_config_map.shim.data["default.conf"])
        }
      }
      spec {
        priority_class_name = local.rg.class
        topology_spread_constraint {
          max_skew           = 1
          topology_key       = "kubernetes.io/hostname"
          when_unsatisfiable = "ScheduleAnyway"
          label_selector {
            match_labels = local.shim_labels
          }
        }
        container {
          name  = "nginx"
          image = "nginx:1.31.10"
          port {
            container_port = 8080
          }
          volume_mount {
            name       = "conf"
            mount_path = "/etc/nginx/conf.d"
            read_only  = true
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            period_seconds = 5
          }
          liveness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            period_seconds = 10
          }
          # After a cold start the disk is slow and liveness alone killed
          # nginx at 30 s, twice (2026-12-26). 10 min to start; then liveness.
          startup_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            period_seconds    = 5
            failure_threshold = 120
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "16Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }
        volume {
          name = "conf"
          config_map {
            name = kubernetes_config_map.shim.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].labels["tier"],                                                       # stamped by Kyverno sync-tier-label-from-namespace
    ]
  }
}

resource "kubernetes_service" "shim" {
  metadata {
    name      = "${local.name}-shim"
    namespace = kubernetes_namespace.gate.metadata[0].name
    labels    = local.shim_labels
  }
  spec {
    selector = local.shim_labels
    port {
      name        = "http"
      port        = 8080
      target_port = 8080
    }
  }
}

resource "kubernetes_pod_disruption_budget_v1" "shim" {
  metadata {
    name      = "${local.name}-shim"
    namespace = kubernetes_namespace.gate.metadata[0].name
  }
  spec {
    min_available = 1
    selector {
      match_labels = local.shim_labels
    }
  }
}

# turnstile-gate-strip@kubernetescrd, attached by ingress_factory to every
# gated or Anubis-fronted ingress. An empty value makes Traefik delete the header.
resource "kubernetes_manifest" "strip" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "strip"
      namespace = kubernetes_namespace.gate.metadata[0].name
    }
    spec = {
      headers = {
        customRequestHeaders = {
          "X-Turnstile-Pass" = ""
        }
      }
    }
  }
}

locals {
  shim_url = "http://${kubernetes_service.shim.metadata[0].name}.${kubernetes_namespace.gate.metadata[0].name}.svc.cluster.local:8080"
  # The challenge page is ~4 KB; 1 MiB matches authentik-forward-auth.
  gate_middlewares = {
    auth            = "${local.shim_url}/auth?variant=strict" # sites behind their own Anubis
    "auth-standard" = "${local.shim_url}/auth"
    # Strict variant plus Forgejo's site rules (ADR-0040, files/forgejo_rules.py).
    # An ingress opts in with ingress_factory's turnstile_site = "forgejo".
    "auth-forgejo" = "${local.shim_url}/auth?variant=strict&site=forgejo"
  }
}

resource "kubernetes_manifest" "gate_auth" {
  for_each = local.gate_middlewares
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = each.key
      namespace = kubernetes_namespace.gate.metadata[0].name
    }
    spec = {
      forwardAuth = {
        address             = each.value
        maxResponseBodySize = 1048576
        authResponseHeaders = ["X-Turnstile-Pass"]
      }
    }
  }
}

# The shared Anubis as the second forwardAuth on standard sites. A failed check
# comes back as Anubis's redirect to its challenge page on anubis.viktorbarzin.me.
resource "kubernetes_manifest" "anubis_auth" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "anubis"
      namespace = kubernetes_namespace.gate.metadata[0].name
    }
    spec = {
      forwardAuth = {
        address             = "${local.shim_url}/anubis"
        maxResponseBodySize = 1048576
      }
    }
  }
}

# The fallback for sites without their own Anubis: one instance in forwardAuth
# mode, its challenge pages on anubis.viktorbarzin.me, its cookie on the whole
# domain (same signing key as every per-site instance, so a solve on either
# counts on both).
module "anubis" {
  source = "../../modules/kubernetes/anubis_instance"
  # renovate: datasource=docker depName=ghcr.io/techarohq/anubis
  image_tag        = "v1.28.2"
  name             = "shared"
  namespace        = kubernetes_namespace.gate.metadata[0].name
  restart_group    = local.rg
  public_url       = "https://${local.anubis_host}"
  redirect_domains = "${local.domain},*.${local.domain}"
  # DB index 13 — 5 to 12 are taken by the per-site instances.
  shared_store_url = "redis://redis-master.redis.svc.cluster.local:6379/13"
  # The shared Redis ACL user for this namespace (docs/runbooks/redis-acl.md).
  # Anubis exits when its store PING fails at start, and the rollout keeps
  # the old pods until a new one is Ready (max_unavailable 0).
  shared_store_redis_user = "turnstile-gate"

  # One policy for every site. Per-site rules from the instances folded in on
  # 2026-10-16 come first, each scoped to its host: in forwardAuth mode the
  # site's host arrives as X-Forwarded-Host (path follows X-Forwarded-Uri).
  # Forgejo's machine paths stay ahead of the deny imports, as on its own
  # instance, so no UA-based deny can ever break git or CI.
  policy_rules_yaml = <<-EOT
    - name: forgejo-machine-paths
      action: ALLOW
      expression:
        all:
          - '"X-Forwarded-Host" in headers'
          - 'headers["X-Forwarded-Host"] == "forgejo.${local.domain}"'
          - 'path.matches("^/(api|v2)/") || path.matches("(/info/refs$|/git-upload-pack$|/git-receive-pack$|/info/lfs/|/objects/[0-9a-f]{2}/)")'
    - import: (data)/bots/_deny-pathological.yaml
    - import: (data)/bots/aggressive-brazilian-scrapers.yaml
    - import: (data)/meta/ai-block-aggressive.yaml
    - import: (data)/crawlers/_allow-good.yaml
    - import: (data)/clients/x-firefox-ai.yaml
    - import: (data)/common/keep-internet-working.yaml
    - name: blog-rss-feeds
      action: ALLOW
      expression:
        all:
          - '"X-Forwarded-Host" in headers'
          - 'headers["X-Forwarded-Host"] == "${local.domain}"'
          - 'path.matches("^/([A-Za-z0-9_-]+/)*index\\.xml$")'
    # The tv app's paths and share-link previews, on tv, the app's only host
    # since 2026-10-29 (tv ADR-0053). `recordings` (2026-11-08) is signed
    # Recording playlists and segments, which the TV fetches with no cookie,
    # like `feed` (tv docs/design/2026-11-08-recordings.md). `app` (2026-11-18) is the
    # Install address, a redirect to the APK that a television types into Downloader,
    # which cannot pass a challenge. f1 redirects to tv at Cloudflare
    # and never reaches this gate.
    - name: tv-app-paths
      action: ALLOW
      expression:
        all:
          - '"X-Forwarded-Host" in headers'
          - 'headers["X-Forwarded-Host"] == "tv.${local.domain}"'
          - 'path.matches("^/(_app/|openapi\\.json|docs|api/)") || path.matches("^/(admin/whoami|admin/logout|app|embed|embed-asset|extract|extractors|feed|health|proxy|recordings|relay|replays/cache|replays/checks|replays/early|replays/events|replays/library|replays/refresh|schedule|streams|transcode)(/|\\?|$)") || path.matches("^/watch/(f1/[A-Za-z0-9_-]{1,64}/[A-Za-z0-9_-]{1,64}|channel/[A-Za-z0-9_-]{1,96})(/v[0-9]{1,2})?[.]m3u8$") || path.matches("^/(sw\\.js|manifest\\.webmanifest|icons/[A-Za-z0-9_-]+\\.png|apple-touch-icon(-precomposed)?\\.png)$") || path.matches("^/logos/[A-Za-z0-9_-]+\\.png$")'
    - name: tv-share-link-previews
      action: ALLOW
      expression:
        all:
          - '"X-Forwarded-Host" in headers'
          - 'headers["X-Forwarded-Host"] == "tv.${local.domain}"'
          - 'path.matches("^/(s|p)/[A-Za-z0-9_:-]{6,64}(/thumb[.]jpg)?/?$")'
          - 'userAgent.matches("(?i)(bot|crawler|spider|preview|whatsapp|facebookexternalhit|facebookcatalog|telegram|discord|slack|twitter|skypeuripreview|linkedin|embedly|iframely|mastodon|vkshare)")'
    # The public Vietnam and Thailand travel guides (stacks/learn
    # ingress_vietnam_guide, ingress_thailand_guide), so a link pasted into
    # WhatsApp, Viber or Messenger shows its title and OpenGraph image.
    - name: travel-guide-link-previews
      action: ALLOW
      expression:
        all:
          - '"X-Forwarded-Host" in headers'
          - 'headers["X-Forwarded-Host"] == "pages.${local.domain}"'
          - 'path.matches("^/(vietnam|thailand)(/(index[.]html|og[.]jpg)?)?$")'
          - 'userAgent.matches("(?i)(bot|crawler|spider|preview|whatsapp|viber|facebookexternalhit|facebookcatalog|telegram|discord|slack|twitter|skypeuripreview|linkedin|embedly|iframely|mastodon|vkshare)")'
    - name: allow-non-get-methods
      action: ALLOW
      expression: method != "GET"
    - name: catchall-challenge
      path_regex: .*
      action: CHALLENGE
  EOT
}

# The shared Anubis's own pages (challenge, pass-challenge, static assets).
module "anubis_ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": this IS the bot check; it has to be reachable before any login
  auth             = "none"
  dns_type         = "proxied"
  namespace        = kubernetes_namespace.gate.metadata[0].name
  name             = "anubis"
  full_host        = local.anubis_host
  service_name     = module.anubis.service_name
  port             = module.anubis.service_port
  tls_secret_name  = var.tls_secret_name
  turnstile        = false # it is the fallback; gating it would loop
  anti_ai_scraping = false
  homepage_enabled = false
  external_monitor = false
}

# challenge.viktorbarzin.me: POST /verify and /fallback from the challenge page
# on any site (CORS, credentials).
module "challenge_ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": the Turnstile verify endpoint has to be reachable before any login, that is its job
  auth              = "none"
  dns_type          = "proxied"
  namespace         = kubernetes_namespace.gate.metadata[0].name
  name              = "challenge"
  full_host         = local.challenge_host
  service_name      = kubernetes_service.gate.metadata[0].name
  port              = 80
  tls_secret_name   = var.tls_secret_name
  extra_middlewares = ["traefik-real-ip@kubernetescrd"]
  turnstile         = false
  anti_ai_scraping  = false
  homepage_enabled  = false
  external_monitor  = false
}

# /_gate/verify and /_gate/fallback on forgejo, for challenge pages the canary
# served before 2026-10-16 that are still open in a browser. Forgejo user and
# org names must start with a letter or digit, so no Forgejo route can begin
# with /_gate/. dns_type = "none": the forgejo ingress owns the record.
module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": the Turnstile verify endpoint has to be reachable before any login, that is its job
  auth              = "none"
  dns_type          = "none"
  namespace         = kubernetes_namespace.gate.metadata[0].name
  name              = "forgejo-gate"
  full_host         = "forgejo.${local.domain}"
  ingress_path      = ["/_gate/"]
  service_name      = kubernetes_service.gate.metadata[0].name
  port              = 80
  tls_secret_name   = var.tls_secret_name
  extra_middlewares = ["traefik-real-ip@kubernetescrd"]
  homepage_enabled  = false
  external_monitor  = false
}

# The canary's single "auth" middleware became the strict entry of gate_auth.
# Without this, Terraform would delete and recreate it, and forgejo's router
# would drop for the seconds in between.
moved {
  from = kubernetes_manifest.auth
  to   = kubernetes_manifest.gate_auth["auth"]
}
