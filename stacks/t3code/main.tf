variable "tls_secret_name" {
  type      = string
  sensitive = true
}

locals {
  rg = local.restart_groups.user_facing # the restart group of every namespace and pod here
}

resource "kubernetes_namespace" "t3code" {
  metadata {
    name = "t3code"
    labels = merge({
      "istio-injection" : "disabled"
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# TLS secret `tls-secret` (wildcard *.viktorbarzin.me) is auto-cloned into this
# namespace by Kyverno's `sync-tls-secret` ClusterPolicy — no local module or
# cert material needed; the renewal pipeline updates the source and Kyverno
# propagates within seconds.

# === Each user's T3 host ======================================================
# Every lobby user's Claude sessions are hosted by their own `t3 serve`
# (t3code.service in that user's systemd on the DevVM, 10.0.10.10; the
# Service name t3-serve-<user> below predates it), and each user has their own host
# in front of it: t3.viktorbarzin.me for wizard, t3-<user>.viktorbarzin.me for
# everyone else. The hosts, ports and owners come from roster.yaml (t3_host,
# t3_port, authentik_user); a row gets a host only when it has both fields.
#
#   browsers:    Traefik (Authentik forward-auth, tl-proxy-secret) -> Service
#                t3-dispatch -> 10.0.10.10:3780 -> that user's t3 serve
#   native apps: the Authentik-less IngressRoute <host>-native -> Service
#                t3-serve-<user> -> 10.0.10.10:<t3_port>
#   /probe:      Service t3-dispatch-probe -> 10.0.10.10:3780 (t3-dispatch's echo)
#
# Who may use a host: Authentik admits only its owner (a users-only entry in
# stacks/authentik/forward-auth-apps.json, with no Home Server Admins binding,
# since every devvm user is in that group), and t3-dispatch checks again that
# X-authentik-username owns the requested host. Native apps pair with the
# user's t3 serve itself and present its bearer tokens.
#
# Reach on the DevVM side: nftables in playbooks/devvm.yml admits 3773-3780
# from the Traefik nodes and loopback only, and the ClusterNetworkPolicy in
# stacks/terminal/devvm_lobby_anp.tf keeps every namespace but traefik (and
# t3code, for t3-probe's leg on 3773) off those ports.
#
# Until 2026-11-01 t3.viktorbarzin.me was served by the lobby sidecar
# tl-t3-view (10.0.10.10:7690) as one environment for every lobby user
# (terminal-lobby ADR-0045). The sidecar and its t3view.viktorbarzin.me host
# are retired: the lobby lists each user's T3 threads over that user's T3 MCP
# endpoint (terminal-lobby ADR-0046).
locals {
  roster_users = yamldecode(file("${path.module}/../../scripts/workstation/roster.yaml")).users

  # os_user -> { label, host, port } for rows with both t3_host and t3_port.
  t3_users = {
    for os_user, u in local.roster_users : os_user => {
      label = u.t3_host
      host  = "${u.t3_host}.viktorbarzin.me"
      port  = u.t3_port
    } if try(u.t3_host, null) != null && try(u.t3_port, null) != null
  }

  # The Service the native routes below send a user's host to. A user whose
  # t3 serve is switched off (roster `t3_serve: false` or `parked: true`)
  # keeps the host, the routes and t3-serve-<user>, so turning it back on is
  # one roster edit, but the routes go to t3-dispatch instead: it answers
  # 403 (no proxy secret on these routes) where the stopped server would
  # leave Traefik answering 502. Those 502s, from the walloff probes in
  # stacks/monitoring that hit every native host each minute, fired
  # IngressUpstreamDown on 2026-12-16 after emo's server was switched off.
  t3_native_backend = {
    for os_user, u in local.t3_users : os_user => (
      try(local.roster_users[os_user].t3_serve, true) == false || try(local.roster_users[os_user].parked, false) == true
      ? "t3-dispatch" : "t3-serve-${os_user}"
    )
  }

  # The hosts the native-client routes below serve: each user's host, and the
  # Precision's (precision.tf), whose T3 on the laptop the owner's apps reach
  # the same way. key -> { label, host, backend Service }.
  t3_native_hosts = merge(
    { for os_user, u in local.t3_users : os_user => merge(u, { backend = local.t3_native_backend[os_user] }) },
    { precision = { label = local.t3_precision_label, host = "${local.t3_precision_label}.viktorbarzin.me", backend = kubernetes_service.t3_precision.metadata[0].name } },
  )
}

resource "kubernetes_service" "t3_dispatch" {
  metadata {
    name      = "t3-dispatch"
    namespace = kubernetes_namespace.t3code.metadata[0].name
    labels    = { app = "t3-dispatch" }
  }

  spec {
    port {
      name        = "http"
      port        = 80
      target_port = 3780
    }
  }
}

resource "kubernetes_endpoints" "t3_dispatch" {
  metadata {
    name      = "t3-dispatch"
    namespace = kubernetes_namespace.t3code.metadata[0].name
  }

  subset {
    address {
      ip = "10.0.10.10"
    }
    port {
      name = "http"
      port = 3780
    }
  }
}

moved {
  from = module.ingress
  to   = module.ingress["wizard"]
}

module "ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  for_each        = local.t3_users
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.t3code.metadata[0].name
  name            = each.value.label # host = <label>.viktorbarzin.me
  service_name    = kubernetes_service.t3_dispatch.metadata[0].name
  tls_secret_name = var.tls_secret_name
  # Authentik forward-auth gates the browser route and injects
  # X-authentik-username; the host's application admits only its owner
  # (stacks/authentik/forward-auth-apps.json, users-only entry), so
  # allowed_groups stays at the default. t3-dispatch refuses any request
  # without the lobby proxy secret, which tl-proxy-secret (stacks/terminal)
  # stamps here. The WebSocket at /ws carries the session cookie and goes
  # through forward-auth on the upgrade.
  auth = "required"
  extra_middlewares = [
    "terminal-tl-proxy-secret@kubernetescrd",
    # Named through the resource so the Middleware exists before a router
    # points at it (Traefik disables a router whose middleware is missing).
    "t3code-${kubernetes_manifest.t3_frame_headers.manifest.metadata.name}@kubernetescrd",
  ]
  # A cold load of T3's client fetches 286 files, 155 of them in the first
  # second (measured 2026-10-12 against the pinned build), and the
  # default per-client limit (10/s, burst 50) would answer most of them 429.
  # The route is behind Authentik and admits one user.
  skip_default_rate_limit = true
  anti_ai_scraping        = false # behind Authentik
  # The CSP comes from t3-frame-headers in extra_middlewares (see that
  # resource), so both factory CSP middlewares stay off. The factory's default
  # (frame-ancestors *.viktorbarzin.me) would let any page on the site frame a
  # signed-in T3 client, including pages other users publish on
  # pages.viktorbarzin.me.
  skip_default_csp = true
  # One tile for the app: wizard's host carries it.
  homepage_enabled = each.key == "wizard"
  extra_annotations = each.key == "wizard" ? {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "T3 Code"
    "gethomepage.dev/description"  = "T3 Code, the host of your Claude sessions"
    "gethomepage.dev/icon"         = "mdi-robot"
    "gethomepage.dev/group"        = "Infrastructure"
    "gethomepage.dev/pod-selector" = ""
  } : {}
}

# === Native-client (desktop and phone app) access ============================
# T3's desktop and phone apps are bearer-token clients: they cannot complete
# Authentik's browser SSO redirect, so on the browser route every request they
# make 302s to the login page. The routes below skip Authentik for the
# requests only a native client makes, and send them straight to the host
# owner's t3 serve, which checks its own bearer tokens, pairing codes, WebSocket
# tickets and signed asset tokens. The native and WebSocket routes also serve
# the Precision's host (local.t3_native_hosts, precision.tf), whose T3 on the
# laptop makes the same checks.
#
# SECURITY: these routes skip Authentik, so t3 serve's own checks are the only
# gate on them.
#   * They do NOT carry tl-proxy-secret. t3 serve does not read identity
#     headers, and the secret must never reach a user's own process: with it,
#     that user could speak to the lobby services as anyone.
#   * Anyone can reach t3 serve's token check by attaching an
#     `Authorization: Bearer` header; an invalid token gets a 401. The default
#     rate-limit middleware stays attached to slow credential guessing.
#   * The guest-share carve-out (kubernetes_manifest.t3_guest_ingressroute
#     below) admits anyone to `/guest`, `/api/guest/*` and `/assets/*`. T3
#     checks the share id, its expiry and the guest name on every
#     `/api/guest/*` call (an unknown share gets 403). The `/guest` page and
#     `/assets/*` are T3's public open-source client build, with no user
#     data in them.
resource "kubernetes_service" "t3_serve" {
  for_each = local.t3_users
  metadata {
    name      = "t3-serve-${each.key}"
    namespace = kubernetes_namespace.t3code.metadata[0].name
    labels    = { app = "t3-serve", user = each.key }
  }

  spec {
    port {
      name        = "http"
      port        = 80
      target_port = each.value.port
    }
  }
}

resource "kubernetes_endpoints" "t3_serve" {
  for_each = local.t3_users
  metadata {
    name      = "t3-serve-${each.key}"
    namespace = kubernetes_namespace.t3code.metadata[0].name
  }

  subset {
    address {
      ip = "10.0.10.10"
    }
    port {
      name = "http"
      port = each.value.port
    }
  }
}

# Browser traffic is separated from native-client traffic two ways, and it
# needs both. The T3 web client authenticates same-origin with cookies and
# sends no Authorization header (apps/web/.../httpLayer.ts: bearer only when
# `window.desktopBridge` exists), so none of these rules can capture a
# browser session.
#
# The first discriminator is the Authentik session cookie (`authentik_proxy_
# <hash>`, scoped to viktorbarzin.me), which a browser always carries here.
# On its own it is NOT enough, because it is self-poisoning: Authentik answers
# an unauthenticated request with a 302 that CARRIES `Set-Cookie:
# authentik_proxy_…`, and the app's CFNetwork cookie jar keeps it. So the app's
# first failed attempt plants the very cookie that then disqualifies it from
# the carve-out forever — cookie-less tools (curl, the blackbox probe) pass
# while the real app is stuck on the Authentik path (observed 2026-08-13:
# `T3Code/26 CFNetwork/… Darwin/…` served 302 by the Ingress router).
#
# So the app is also identified POSITIVELY by its User-Agent, and either
# signal admits it. A browser never sends `T3Code/`, so browsers stay on the
# Authentik path — including old-WebKit ones, which is why this is a positive
# match on the app rather than a negative match on browser-only headers like
# `Sec-Fetch-*` (emo's iPadOS 15.8 Safari does not send those, and would be
# misrouted as a native client). Spoofing the UA grants no new reach: it lands
# on the same bearer check that rule 1 already exposes to anyone willing to
# set an Authorization header.
#
# Priority sits above the catch-all `Host(...)` Ingress that module.ingress
# renders, so these win; everything else goes through Authentik and
# tl-proxy-secret to t3-dispatch.
moved {
  from = kubernetes_manifest.t3_native_ingressroute
  to   = kubernetes_manifest.t3_native_ingressroute["wizard"]
}

resource "kubernetes_manifest" "t3_native_ingressroute" {
  for_each = local.t3_native_hosts
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "${each.value.label}-native" # t3-native for wizard
      namespace = kubernetes_namespace.t3code.metadata[0].name
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [
        for r in [
          # 1. Every authenticated API call the app makes after pairing.
          #    The iOS app pairs into a renewable DPoP session and sends
          #    `Authorization: DPoP <token>`; older pairings and CLI tokens
          #    send `Bearer`. t3 serve accepts both (parseDpopToken).
          {
            match       = "HeaderRegexp(`Authorization`, `(?i)^(Bearer|DPoP) `)"
            middlewares = local.t3_native_middlewares
          },
          # 2. The two pre-pairing endpoints, which carry no credential at
          #    all: the descriptor fetch and the pairing-code -> bearer
          #    exchange.
          {
            match       = "(Path(`/.well-known/t3/environment`) || Path(`/oauth/token`)) && (!HeaderRegexp(`Cookie`, `authentik_proxy_`) || HeaderRegexp(`User-Agent`, `(?i)^T3Code/`))"
            middlewares = local.t3_native_middlewares
          },
          # 3. The WebSocket (`/ws?wsTicket=`) lives in its own IngressRoute,
          #    kubernetes_manifest.t3_native_ws_ingressroute below, so that
          #    IngressUpstreamDown can exclude it by name. Do not fold it
          #    back in here: its service would take this route's hashed
          #    name and the alert would fire on dropped upgrades again.
          # 4. CORS preflights. T3 desktop's renderer preflights its bearer
          #    calls, and a preflight never carries the Authorization header,
          #    so rule 1 cannot catch it; on the browser route forward-auth
          #    answers it with a 302 to Authentik and the real call is never
          #    sent. A preflight carries no credential and reaches only t3
          #    serve's CORS answer. Same-origin browser requests do not
          #    preflight.
          {
            match       = "Method(`OPTIONS`)"
            middlewares = local.t3_native_middlewares
          },
          # 5-6. Assets and attachment uploads. The app fetches these with a
          #    signed token in the URL instead of a bearer header, so rule 1
          #    cannot catch them. A signed token cannot be guessed, so these
          #    skip the rate limit: a thread with many images would otherwise
          #    load into 429s.
          {
            match       = "PathPrefix(`/api/assets/`)"
            middlewares = local.t3_signed_url_middlewares
          },
          {
            match       = "PathPrefix(`/api/attachments/upload/`)"
            middlewares = local.t3_signed_url_middlewares
          },
          ] : {
          kind        = "Rule"
          match       = "Host(`${each.value.host}`) && ${r.match}"
          priority    = 1000
          middlewares = r.middlewares
          services = [{
            name = each.value.backend
            port = 80
          }]
        }
      ]
      tls = {
        secretName = var.tls_secret_name
      }
    }
  }
}

# The native app's WebSocket, rule 3 of the carve-out above, in its own
# IngressRoute so that Traefik names its service `t3code-<label>-native-ws-
# <hash>`. A WebSocket never ends in a 2xx or 3xx: Traefik counts a session
# that worked as code 0 and one the client drops during the upgrade as 499.
# IngressUpstreamDown (stacks/monitoring) excludes `-native-ws-` services as
# streams for that reason. While it was a rule of t3-native, wizard's route
# fired it on 2026-12-16 with 5 x 499 and 22 working sessions in 12h.
#
# The ticket rides the query string, not a header (authorization/remote.ts
# :184-190), so the carve-out's rule 1 cannot catch it. The ticket is ALSO the
# discriminator, and a better one than the carve-out's other signals: the
# browser's t3 WebSocket is a bare `GET /ws` authenticated by the session
# cookie, while a native client always carries `?wsTicket=<signed, ~5min
# ticket>`. The cookie and User-Agent signals of rules 1-2 do not work here:
# the app's WS upgrade sends NO User-Agent (logged as "-" 2026-08-13) while
# still carrying the poisoned Authentik cookie.
# The ticket is DPoP-bound, and t3 serve checks the proof's URL as https only
# when X-Forwarded-Proto is exactly `https`. Traefik sets `wss` on a WebSocket
# it terminates itself (a home LAN client), so every LAN upgrade got 401 while
# the Cloudflare path, which sends `https`, worked. t3-ws-https fixes the
# header.
resource "kubernetes_manifest" "t3_native_ws_ingressroute" {
  for_each = local.t3_native_hosts
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "${each.value.label}-native-ws" # t3-native-ws for wizard
      namespace = kubernetes_namespace.t3code.metadata[0].name
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [{
        kind        = "Rule"
        match       = "Host(`${each.value.host}`) && Path(`/ws`) && QueryRegexp(`wsTicket`, `.+`)"
        priority    = 1000
        middlewares = concat(local.t3_native_middlewares, [{ name = "t3-ws-https", namespace = kubernetes_namespace.t3code.metadata[0].name }])
        services = [{
          name = each.value.backend
          port = 80
        }]
      }]
      tls = {
        secretName = var.tls_secret_name
      }
    }
  }
}

# === Guest share links ========================================================
# T3 shares a thread read-only as https://<host>/guest?share=<id>
# (terminal-lobby spec 002-t3-mode, guest.t3-reachable). A guest has no
# Authentik account, so these paths skip Authentik and go straight to the
# host owner's t3 serve. See the SECURITY note above for why that is safe.
# The guest page calls only `/api/guest/*` (session, render, item, history,
# command-output, attachment, media, and an EventSource on stream), checked
# against T3 v0.1.17-nightly.20261218 in a signed-out browser on
# 2026-12-21: no `/ws`, no other API (guest.t3-only-guest-paths). Its HTML
# also links /favicon.ico, /apple-touch-icon.png and /manifest.webmanifest,
# which stay behind Authentik, so a guest sees no icon.
#
# Each rule sits at the native routes' priority, above the catch-all
# Ingress, and uses local.t3_native_backend, so a user whose t3 serve is off
# answers t3-dispatch's 403 here too.
#   * `/guest` and `/api/guest/` keep the rate limit against share-id
#     guessing. `/guest` also gets the lobby's framing headers, so an owner
#     who opens a guest link inside the lobby pane can see it.
#   * `/api/guest/media` and `/api/guest/attachment` skip the rate limit: the
#     page fetches one per image or file, and T3 still checks the share on
#     each. Share-id guessing there is slowed only by CrowdSec.
#   * `/assets/` skips the rate limit: a cold load fetches 286 files, 155 in
#     the first second (see module.ingress). This route now carries every
#     asset request, the owner's too, past t3-dispatch, whose cache.go marked
#     hashed Vite chunks immutable. t3-immutable-assets does the same here for
#     the same file names. (t3 serve sends that header itself since at least
#     v0.1.17; the middleware keeps the 2026-11-07 fix if a release drops it.)
resource "kubernetes_manifest" "t3_guest_ingressroute" {
  for_each = local.t3_users
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "${each.value.label}-guest" # t3-guest for wizard
      namespace = kubernetes_namespace.t3code.metadata[0].name
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [
        for r in [
          {
            match    = "Path(`/guest`)"
            priority = 1000
            middlewares = concat(local.t3_native_middlewares, [
              { name = kubernetes_manifest.t3_frame_headers.manifest.metadata.name, namespace = kubernetes_namespace.t3code.metadata[0].name },
            ])
          },
          {
            match       = "PathPrefix(`/api/guest/`)"
            priority    = 1000
            middlewares = local.t3_native_middlewares
          },
          # One request per image or file in the thread, so a thread with many
          # tool images would load into 429s, as /api/assets/ would on the
          # native route. One step above the `/api/guest/` prefix rule.
          {
            match       = "PathPrefix(`/api/guest/media`) || PathPrefix(`/api/guest/attachment`)"
            priority    = 1001
            middlewares = local.t3_signed_url_middlewares
          },
          # Same pattern as hashedAssetRe in scripts/t3-dispatch/cache.go.
          # One step above the `/assets/` prefix rule so it wins for chunks.
          {
            priority    = 1001
            match       = "PathRegexp(`^/assets/[^/]+-[A-Za-z0-9_-]{8}\\.[A-Za-z0-9]+$`)"
            middlewares = concat(local.t3_signed_url_middlewares, [{ name = kubernetes_manifest.t3_immutable_assets.manifest.metadata.name, namespace = kubernetes_namespace.t3code.metadata[0].name }])
          },
          {
            match       = "PathPrefix(`/assets/`)"
            priority    = 1000
            middlewares = local.t3_signed_url_middlewares
          },
          ] : {
          kind        = "Rule"
          match       = "Host(`${each.value.host}`) && ${r.match}"
          priority    = r.priority
          middlewares = r.middlewares
          services = [{
            name = local.t3_native_backend[each.key]
            port = 80
          }]
        }
      ]
      tls = {
        secretName = var.tls_secret_name
      }
    }
  }
}

# Lets the lobby frame the host (terminal-lobby spec 002-t3-mode,
# adapter.frame-allowed), on module.ingress and the guest route's `/guest`.
# t3 serve sends `Content-Security-Policy: frame-ancestors 'none'` and
# `X-Frame-Options: DENY` on every HTML path. contentSecurityPolicy replaces
# T3's CSP, so only the lobby can frame the host. The empty X-Frame-Options
# tells Traefik to delete T3's header, which a browser that does not apply
# CSP frame-ancestors would still obey. One middleware for both routes, named
# through this resource, so a rename cannot leave a router pointing at a
# missing middleware (Traefik disables such a router). t3-probe's
# t3probe_framing_contract_ok shows when a T3 release changes its own CSP.
resource "kubernetes_manifest" "t3_frame_headers" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "t3-frame-headers"
      namespace = kubernetes_namespace.t3code.metadata[0].name
    }
    spec = {
      headers = {
        contentSecurityPolicy = "frame-ancestors https://terminal.viktorbarzin.me"
        customResponseHeaders = { "X-Frame-Options" = "" }
      }
    }
  }
}

# Marks hashed Vite chunks immutable on the guest route's assets rule, as
# scripts/t3-dispatch/cache.go does for requests that pass t3-dispatch.
resource "kubernetes_manifest" "t3_immutable_assets" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "t3-immutable-assets"
      namespace = kubernetes_namespace.t3code.metadata[0].name
    }
    spec = {
      headers = {
        customResponseHeaders = { "Cache-Control" = "public, max-age=31536000, immutable" }
      }
    }
  }
}

# Sets X-Forwarded-Proto to https on the app's WebSocket route
# (kubernetes_manifest.t3_native_ws_ingressroute above).
# Only https reaches t3 serve on this host, so the value is always true.
resource "kubernetes_manifest" "t3_ws_https_middleware" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "t3-ws-https"
      namespace = kubernetes_namespace.t3code.metadata[0].name
    }
    spec = {
      headers = {
        customRequestHeaders = { "X-Forwarded-Proto" = "https" }
      }
    }
  }
}

locals {
  # Mirrors the ingress_factory default chain minus the pieces that would break
  # a native JSON/WebSocket client: no Authentik (the whole point), no
  # tl-proxy-secret (see the SECURITY note above), and no anti-AI PoW/UA
  # filtering (it would block a non-browser client, same reason
  # module.ingress_probe sets anti_ai_scraping = false). Error pages come from
  # the error-page plugin on the websecure entrypoint, which swaps only browser
  # page loads, so t3 serve's JSON answers reach the app intact.
  t3_native_middlewares = [
    { name = "retry", namespace = "traefik" },
    { name = "rate-limit", namespace = "traefik" },
  ]
  t3_signed_url_middlewares = [
    { name = "retry", namespace = "traefik" },
  ]
}

# === Drop-attribution probe surface ==========================================
# /probe/* on the t3 host is t3-dispatch's unauthenticated echo surface (see
# scripts/t3-dispatch/probe.go) for the t3-probe below. EgressOnlyDivergence
# (stacks/monitoring) compares the t3-probe legs that reach it through
# Cloudflare and through Traefik only. t3-dispatch answers /probe without the
# proxy secret and without checking the host. Guarded against Authentik
# re-walling by `authentik_walloff_targets` in stacks/monitoring.
resource "kubernetes_service" "t3_dispatch_probe" {
  metadata {
    name      = "t3-dispatch-probe"
    namespace = kubernetes_namespace.t3code.metadata[0].name
    labels    = { app = "t3-dispatch-probe" }
  }

  spec {
    port {
      name        = "http"
      port        = 80
      target_port = 3780
    }
  }
}

resource "kubernetes_endpoints" "t3_dispatch_probe" {
  metadata {
    name      = "t3-dispatch-probe"
    namespace = kubernetes_namespace.t3code.metadata[0].name
  }

  subset {
    address {
      ip = "10.0.10.10"
    }
    port {
      name = "http"
      port = 3780
    }
  }
}

module "ingress_probe" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": WS echo + healthz for the in-cluster path-health probe; no
  # user data, no T3 server reachable; auth would break the synthetic client.
  auth             = "none"
  anti_ai_scraping = false  # the probe IS a bot; PoW/UA filtering would block it
  dns_type         = "none" # main `module.ingress` owns the DNS record for this host
  namespace        = kubernetes_namespace.t3code.metadata[0].name
  name             = "t3-probe"
  # secondary/non-UI ingress: no homepage tile (dedupe sweep 2026-07-14)
  homepage_enabled = false
  service_name     = kubernetes_service.t3_dispatch_probe.metadata[0].name
  full_host        = "t3.viktorbarzin.me"
  ingress_path     = ["/probe"]
  tls_secret_name  = var.tls_secret_name
}

# t3-probe: differential WS/HTTP prober (see probe.py docstring for the
# attribution model). Runs in-cluster so it measures the shared path WITHOUT
# any user's last mile; Prometheus scrapes it via the static `t3-probe` job
# in stacks/monitoring.
resource "kubernetes_config_map_v1" "t3_probe" {
  metadata {
    name      = "t3-probe"
    namespace = kubernetes_namespace.t3code.metadata[0].name
  }
  data = {
    "probe.py" = file("${path.module}/probe.py")
  }
}

resource "kubernetes_deployment_v1" "t3_probe" {
  metadata {
    name      = "t3-probe"
    namespace = kubernetes_namespace.t3code.metadata[0].name
    labels    = { app = "t3-probe" }
  }
  spec {
    replicas = 1
    selector {
      match_labels = { app = "t3-probe" }
    }
    template {
      metadata {
        labels = { app = "t3-probe" }
        annotations = {
          "checksum/probe" = sha256(file("${path.module}/probe.py"))
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name  = "probe"
          image = "library/python:3.15.3-alpine"
          # Long-running pod, not a high-cadence CronJob: a one-time pinned
          # pip install at start (with retries against transient DNS) is the
          # lightweight alternative to owning a registry image for ~200 lines.
          command = ["sh", "-c", <<-EOT
            for i in 1 2 3 4 5; do
              pip install --no-cache-dir --quiet aiohttp==3.14.5 prometheus-client==0.26.0 && break
              echo "pip attempt $i failed; retrying" >&2; sleep 10
            done
            exec python /app/probe.py
          EOT
          ]
          port {
            container_port = 9108
            name           = "metrics"
          }
          volume_mount {
            name       = "app"
            mount_path = "/app"
            read_only  = true
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
            limits = {
              memory = "192Mi"
            }
          }
        }
        volume {
          name = "app"
          config_map {
            name = kubernetes_config_map_v1.t3_probe.metadata[0].name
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

resource "kubernetes_service" "t3_probe" {
  metadata {
    name      = "t3-probe"
    namespace = kubernetes_namespace.t3code.metadata[0].name
    labels    = { app = "t3-probe" }
  }
  spec {
    selector = { app = "t3-probe" }
    port {
      name        = "metrics"
      port        = 9108
      target_port = 9108
    }
  }
}
