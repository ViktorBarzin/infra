# =============================================================================
# Authentik walling-off guard
# =============================================================================
# Detects regressions where a service that MUST work WITHOUT Authentik SSO gets
# accidentally walled off — i.e. an ingress that should be `auth = "none"` (or a
# path-scoped carve-out) starts returning an Authentik forward-auth 302.
#
# The "walled off" signature (captured live 2026-06-02): a request to a
# must-stay-public URL returns 301/302 whose `Location` header points at
# Authentik:
#   https://authentik.viktorbarzin.me/application/o/authorize/?client_id=...
# A correctly-carved path returns a non-redirect (200/400/401/403/404/405/426/…)
# OR a redirect whose Location is NOT Authentik (e.g. a short-link 302).
#
# Mechanism: a tiny blackbox-exporter (below) probes each guarded URL with
# `no_follow_redirects: true` and FAILS the probe iff the `Location` header
# matches Authentik (`fail_if_header_matches`). Prometheus scrapes the probe
# (job `blackbox-authentik-walloff` in extraScrapeConfigs) and the
# `AuthentikWallingOffPublicPath` PrometheusRule (alert_rules/authentik-walling-off.yaml, lane=security)
# routes a firing alert to the #security Slack receiver.
#
# Chosen over a CronJob+pushgateway probe (the apex-probe pattern) because that
# pattern's `pip install`/`apk add` per-run footprint is a known disk-write
# anti-pattern that got status-page-pusher disabled (memory id=559). blackbox is
# a single long-lived deployment — zero per-run disk writes, fully declarative.
#
# ---------------------------------------------------------------------------
# TARGET LIST — HOW TO ADD A NEW CARVE-OUT (one-line edit)
# ---------------------------------------------------------------------------
# When you add a new `auth = "none"` carve-out (or path-scoped carve-out) to any
# stack, add ONE representative GET-able URL here that returns a NON-Authentik
# response today. The map key becomes the `service` label on the probe metric
# and the alert. Verify with:
#   curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' '<url>'
# It must NOT 302 to authentik.viktorbarzin.me before you add it.
# ---------------------------------------------------------------------------
locals {
  # Representative URL per `auth = "none"` carve-out service. Each MUST return a
  # non-Authentik response (200/3xx-non-authentik/400/404/426/…) when the
  # carve-out is intact. Probed every 60s; alert fires only on an Authentik 302.
  authentik_walloff_targets = {
    # vpn-portal /sub token subscription (auth="none" carve-out, stacks/vpn-portal
    # module.ingress_sub): VPN clients poll it with a per-user token and cannot do
    # OIDC. A 404 for a bogus token = backend up + not walled off; an Authentik
    # 302 here would silently break every client's config auto-update.
    "vpn-portal-sub" = "https://vpn.viktorbarzin.me/sub/uptime-probe"
    # meshcentral agent/relay paths (auth="none"): native mesh-cert clients.
    # /agent.ashx 404s without WebSocket upgrade headers — non-redirect = OK.
    "meshcentral-agent" = "https://meshcentral.viktorbarzin.me/agent.ashx"
    # uptime-kuma public status page (auth="none" on /status, /api/push, …).
    "uptime-status" = "https://uptime.viktorbarzin.me/status/infra"
    # shlink REST API health (auth="none"): X-Api-Key self-gated, CORS XHR.
    "shlink-rest-health" = "https://url.viktorbarzin.me/rest/health"
    # rybbit analytics tracker beacon (auth="none"): public sites embed this JS.
    "rybbit-script" = "https://rybbit.viktorbarzin.me/api/script.js"
    # insta2spotify API (auth="none"): browser fetch() XHRs, CORS preflight.
    "insta2spotify-api-health" = "https://insta2spotify.viktorbarzin.me/api/health"
    # k8s-portal setup script (auth="none"): curl-ed by automation, no cookies.
    "k8s-portal-setup-script" = "https://k8s-portal.viktorbarzin.me/setup/script"
    # trading-bot app root (auth="app"): WebAuthn/JWT in-app; was walled, now 200.
    "trading-bot-app" = "https://trading.viktorbarzin.me/"
    # t3-dispatch probe surface (auth="none" path carve-out on /probe, its own
    # Service t3-dispatch-probe): WS echo + healthz for the t3-probe
    # drop-attribution client (stacks/t3code).
    "t3-probe-ws" = "https://t3.viktorbarzin.me/probe/healthz"
    # T3 native-client descriptor (Authentik-less IngressRoute carve-out,
    # stacks/t3code kubernetes_manifest.t3_native_ingressroute), served by the
    # host owner's t3 serve: T3's desktop and phone apps fetch this BEFORE they
    # hold any credential, so an Authentik 302 here makes them unpairable; they
    # parse the login HTML as the JSON descriptor and report an invalid
    # response. The probe sends no cookie, which is what the carve-out rule
    # keys on. One per user's T3 host (wizard on t3, emo on t3-emo).
    # While a user's t3 serve is switched off (roster t3_serve: false) their
    # native routes go to t3-dispatch and these answer 403, still a pass.
    "t3-native-descriptor"     = "https://t3.viktorbarzin.me/.well-known/t3/environment"
    "t3-emo-native-descriptor" = "https://t3-emo.viktorbarzin.me/.well-known/t3/environment"
    # tasks app root (auth="app", stacks/tasks module.app.module.ingress): the TypeScript
    # build runs its own OIDC sign-in. An Authentik 302 here breaks the
    # bearer-token API, the OAuth callback and cookie-less OS icon fetchers.
    # Replaced the tasks-icons carve-out target at the ADR-0001 cutover.
    "tasks-app" = "https://tasks.viktorbarzin.me/"
    # health PWA icons + manifest (auth="none" path carve-out, stacks/health
    # module.ingress_icons): the iOS Add to Home Screen fetcher carries no
    # session cookie, so an Authentik 302 here breaks the home-screen icon.
    "health-icons" = "https://health.viktorbarzin.me/apple-touch-icon.png"
    # terminal PWA manifest + icons + webfonts (auth="none" path carve-out,
    # stacks/terminal module.ingress_assets): the manifest fetch is
    # credential-less by spec and OS icon fetchers carry no session cookies.
    "terminal-pwa-assets" = "https://terminal.viktorbarzin.me/manifest.webmanifest"
    # offline-reader static PWA shell (auth="none", stacks/offline-reader
    # module.ingress, ADR-0008): the installed app's service worker updates by
    # fetching this file. An Authentik 302 here strands an expired session.
    "offline-reader-shell" = "https://offline-reader.viktorbarzin.me/service-worker.js"
    # pages.viktorbarzin.me login-free paths (stacks/learn, ADR-0042, added
    # 2026-11-12): the stylesheet and vendored libraries, Bundle URLs and
    # public links. A sandboxed page loads all three without the sign-in
    # cookie, so an Authentik 302 on any of them blanks every page. The Bundle
    # and public-link targets are the canary below (answers 200). They were
    # an all-zero cap and token that answered 404, once a minute each: on a
    # service that idles at ~0.11 req/s those two probes alone made ~30.6% of
    # its traffic 4xx (30-day daily mean), so HighService4xxRate (> 30%) sat on
    # its threshold for learn-learn-80 and fired on 1589 of the 5-minute samples
    # in the 14 days to 2026-12-21.
    "pages-assets"  = "https://pages.viktorbarzin.me/assets/page.css"
    "pages-bundles" = "https://pages.viktorbarzin.me/c/${local.pages_canary_cap}/canary.json"
    "pages-public"  = "https://pages.viktorbarzin.me/p/${local.pages_canary_link_id}/"
  }

  # Carve-outs keyed on the request METHOD rather than the path, probed with an
  # OPTIONS request through the `http_no_authentik_redirect_options` module.
  # They join the same scrape job as the GET targets (the template sets
  # `__param_module` per target), so AuthentikWallingOffPublicPath and the
  # ingress-reachability alerts cover them without changes.
  # pages.viktorbarzin.me login-free paths, probed for the RIGHT answer, not
  # just "not walled off" (docs/plans/2026-11-12-pages-public-paths-monitoring-design.md,
  # ADR-0042). The canary is the Bundle wizard/2026-11-12-pages-canary in
  # viktor/pages, published with --public --expires never. Its token and cap
  # are plaintext on purpose: they open a page that says "pages-canary-ok".
  # A republish of the canary changes its cap; put the new one here.
  pages_canary_link_id = "175356e76a6571105259d80685dcafd4"
  pages_canary_cap     = "e7f2404c377ab41a56c2a0a39d255558"
  pages_public_targets = {
    "pages-assets-css"   = { module = "http_pages_asset", url = "https://pages.viktorbarzin.me/assets/page.css" }
    "pages-assets-lib"   = { module = "http_pages_asset", url = "https://pages.viktorbarzin.me/assets/chart-4.6.1/chart.umd.min.js" }
    "pages-public-link"  = { module = "http_pages_public", url = "https://pages.viktorbarzin.me/p/${local.pages_canary_link_id}/" }
    "pages-public-shell" = { module = "http_pages_shell", url = "https://pages.viktorbarzin.me/p/${local.pages_canary_link_id}/" }
    "pages-bundle"       = { module = "http_pages_public", url = "https://pages.viktorbarzin.me/c/${local.pages_canary_cap}/canary.json" }
  }

  # Outside-cluster ingress backends that Traefik served in the 7 days to
  # 2026-12-31 (traefik_service_requests_total and Loki, user agents other
  # than uptime probes). Each is probed straight at the address the
  # reverse-proxy ExternalName Service names, so a failure means the backend,
  # not Traefik. Job external-backends, alert ExternalBackendDown.
  # Left out on purpose:
  # - reverse-proxy backends with no traffic in 7 days (nas, files, idrac,
  #   docker, london, mbp14, mladost3, valchedrym, pi, opnsense, gw);
  # - t3-windows-wizard/-emo: probed already by job vm300-endpoints;
  # - the devvm backends at 10.0.10.10 (terminal, t3code, agentmd, ac): the
  #   devvm firewall and ClusterNetworkPolicy devvm-lobby-ports-monitoring
  #   admit only 7684 and 8710 from monitoring, both scraped already by jobs
  #   terminal-lobby and agent-api, and node_exporter covers the host.
  # Add one by checking it answers from the blackbox pod first:
  #   kubectl -n monitoring exec deploy/blackbox-exporter -- wget -qO- \
  #     'http://localhost:9115/probe?module=http_external_backend&target=<url>'
  external_backend_targets = {
    "ha-london"       = { module = "http_external_backend", target = "http://ha-london.viktorbarzin.lan:8123/" }
    "ha-sofia"        = { module = "http_external_backend", target = "http://ha-sofia.viktorbarzin.lan:8123/" }
    "music-assistant" = { module = "http_external_backend", target = "http://ha-sofia.viktorbarzin.lan:8095/" }
    "proxmox"         = { module = "http_external_backend", target = "https://proxmox.viktorbarzin.lan:8006/" }
  }

  authentik_walloff_options_targets = {
    # T3 native-client CORS preflight (rule 4 of stacks/t3code
    # kubernetes_manifest.t3_native_ingressroute): T3 desktop's renderer
    # preflights its bearer calls, and a preflight carries no Authorization
    # header. Before that rule, this URL answered OPTIONS with a 302 to
    # Authentik and the desktop app could not make a single API call.
    "t3-native-preflight"     = "https://t3.viktorbarzin.me/api/auth/session"
    "t3-emo-native-preflight" = "https://t3-emo.viktorbarzin.me/api/auth/session"
  }
}

# --- blackbox-exporter -------------------------------------------------------
# Single-purpose blackbox-exporter. The `http_no_authentik_redirect` module does
# NOT follow redirects and FAILS the probe ONLY when the Location header points
# at Authentik. The status code alone must NEVER fail the probe — carve-outs
# legitimately return 404 (meshcentral /agent.ashx without WS headers,
# instagram-poster /image without a query) or 400/401/403/426, all of which mean
# "carve-out intact". So `valid_status_codes` enumerates every plausible
# non-Authentik response INCLUDING 301/302 — a redirect is status-valid, and the
# Authentik case is then singled out by `fail_if_header_matches` on Location
# (NOT empty: blackbox treats an empty list as "2xx only", which would
# false-fire on every 404 carve-out). probe_failed_due_to_regex isolates the
# Authentik match even further (used as a tie-break in the alert expr).
resource "kubernetes_config_map" "blackbox_exporter_config" {
  metadata {
    name      = "blackbox-exporter-config"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    annotations = {
      "reloader.stakater.com/match" = "true"
    }
  }
  data = {
    "blackbox.yml" = yamlencode({
      modules = {
        http_no_authentik_redirect = {
          prober  = "http"
          timeout = "10s"
          http = {
            method                = "GET"
            no_follow_redirects   = true
            preferred_ip_protocol = "ip4"
            ip_protocol_fallback  = false
            fail_if_not_ssl       = false
            valid_http_versions   = ["HTTP/1.1", "HTTP/2.0"]
            # Every non-Authentik response a carve-out may legitimately return.
            # 301/302 are INCLUDED so a redirect passes the status check and is
            # judged solely by the Location header match below. 5xx is excluded:
            # a backend 500 isn't a walling-off but is still worth surfacing as a
            # probe failure. The full 2xx/3xx/4xx set keeps probe_success==1 for
            # all intact carve-outs (404s included).
            valid_status_codes = [200, 201, 202, 204, 301, 302, 304, 400, 401, 403, 404, 405, 409, 410, 426, 429]
            # FAIL the probe if the response redirects to Authentik. This is the
            # walling-off signature: forward-auth 301/302 -> /application/o/authorize
            # on authentik.viktorbarzin.me (also matches /outpost.goauthentik.io).
            fail_if_header_matches = [
              {
                header        = "Location"
                regexp        = "(authentik\\.viktorbarzin\\.me|/outpost\\.goauthentik\\.io|/application/o/authorize)"
                allow_missing = true
              },
            ]
          }
        }
        # Same check as http_no_authentik_redirect, sent as a CORS preflight
        # (OPTIONS) for the method-keyed carve-outs in
        # authentik_walloff_options_targets. Shares the status-code list and
        # the Authentik Location match.
        http_no_authentik_redirect_options = {
          prober  = "http"
          timeout = "10s"
          http = {
            method = "OPTIONS"
            headers = {
              "Access-Control-Request-Method"  = "GET"
              "Access-Control-Request-Headers" = "authorization"
            }
            no_follow_redirects   = true
            preferred_ip_protocol = "ip4"
            ip_protocol_fallback  = false
            fail_if_not_ssl       = false
            valid_http_versions   = ["HTTP/1.1", "HTTP/2.0"]
            valid_status_codes    = [200, 201, 202, 204, 301, 302, 304, 400, 401, 403, 404, 405, 409, 410, 426, 429]
            fail_if_header_matches = [
              {
                header        = "Location"
                regexp        = "(authentik\\.viktorbarzin\\.me|/outpost\\.goauthentik\\.io|/application/o/authorize)"
                allow_missing = true
              },
            ]
          }
        }
        # pages login-free paths (job blackbox-pages-public, alert
        # PagesPublicPathDown). Each module checks the answer a visitor needs:
        # a 200 with no redirect, CORS * (sandboxed pages fetch these from an
        # opaque origin), and on /p/ and /c/ the CSP sandbox plus the canary text.
        http_pages_asset = {
          prober  = "http"
          timeout = "10s"
          http = {
            method                = "GET"
            no_follow_redirects   = true
            preferred_ip_protocol = "ip4"
            ip_protocol_fallback  = false
            valid_http_versions   = ["HTTP/1.1", "HTTP/2.0"]
            valid_status_codes    = [200]
            fail_if_header_not_matches = [
              { header = "Access-Control-Allow-Origin", regexp = "^\\*$", allow_missing = false },
            ]
          }
        }
        http_pages_public = {
          prober  = "http"
          timeout = "10s"
          http = {
            method                = "GET"
            headers               = { "Sec-Fetch-Dest" = "iframe" }
            no_follow_redirects   = true
            preferred_ip_protocol = "ip4"
            ip_protocol_fallback  = false
            valid_http_versions   = ["HTTP/1.1", "HTTP/2.0"]
            valid_status_codes    = [200]
            fail_if_header_not_matches = [
              { header = "Access-Control-Allow-Origin", regexp = "^\\*$", allow_missing = false },
              { header = "Content-Security-Policy", regexp = "^sandbox ", allow_missing = false },
            ]
            fail_if_body_not_matches_regexp = ["pages-canary-ok"]
          }
        }
        # A browser navigation to a public link must get the shell (it carries
        # Rybbit and frames the page), not the page itself.
        http_pages_shell = {
          prober  = "http"
          timeout = "10s"
          http = {
            method                          = "GET"
            headers                         = { "Sec-Fetch-Dest" = "document" }
            no_follow_redirects             = true
            preferred_ip_protocol           = "ip4"
            ip_protocol_fallback            = false
            valid_http_versions             = ["HTTP/1.1", "HTTP/2.0"]
            valid_status_codes              = [200]
            fail_if_body_not_matches_regexp = ["SANDBOX ="]
          }
        }
        # Traefik path (job traefik-path, alert TraefikPathDown). Connects to
        # the Traefik LB IP itself (the target URL) and asks for the
        # failover-canary host by SNI and Host header, so DNS and Cloudflare
        # are out of the path and only the LB, Traefik and its routing are in
        # it. failover-canary (stacks/echo) is used rather than echo because
        # echo sits behind the public-auth outpost and answers a 302 to
        # Authentik, which would tie this check to Authentik. /healthz is an
        # nginx `return 200 "ok"` with no backend of its own.
        http_traefik_path = {
          prober  = "http"
          timeout = "10s"
          http = {
            method = "GET"
            headers = {
              Host = "failover-canary.viktorbarzin.me"
            }
            tls_config = {
              server_name = "failover-canary.viktorbarzin.me"
            }
            no_follow_redirects             = true
            preferred_ip_protocol           = "ip4"
            ip_protocol_fallback            = false
            fail_if_not_ssl                 = true
            valid_http_versions             = ["HTTP/1.1", "HTTP/2.0"]
            valid_status_codes              = [200]
            fail_if_body_not_matches_regexp = ["^ok$"]
          }
        }
        # ha-london on the London LAN (job ha-london-local, alerts
        # HaLondonLocalHttpsDown and HaLondonLocalCertExpiring). Connects to
        # the Pi itself, where London's split DNS sends
        # ha-london.viktorbarzin.me, and checks the certificate for that name
        # (docs/architecture/london-site.md, "Home Assistant on the London LAN").
        http_ha_london_local = {
          prober  = "http"
          timeout = "10s"
          http = {
            method = "GET"
            headers = {
              Host = "ha-london.viktorbarzin.me"
            }
            tls_config = {
              server_name = "ha-london.viktorbarzin.me"
            }
            no_follow_redirects   = true
            preferred_ip_protocol = "ip4"
            ip_protocol_fallback  = false
            fail_if_not_ssl       = true
            valid_http_versions   = ["HTTP/1.1", "HTTP/2.0"]
            valid_status_codes    = [200]
          }
        }
        # Outside-cluster ingress backends (job external-backends, alert
        # ExternalBackendDown). Any HTTP answer below 500 means the backend
        # is up: a LAN appliance may answer 401/403 or redirect to its login
        # page. Redirects are not followed, so a redirect to another host is
        # not probed. TLS is not verified: these backends use self-signed
        # certificates.
        http_external_backend = {
          prober  = "http"
          timeout = "10s"
          http = {
            method                = "GET"
            no_follow_redirects   = true
            preferred_ip_protocol = "ip4"
            ip_protocol_fallback  = false
            valid_http_versions   = ["HTTP/1.0", "HTTP/1.1", "HTTP/2.0"]
            valid_status_codes    = [200, 201, 204, 301, 302, 303, 307, 308, 400, 401, 403, 404, 405]
            tls_config = {
              insecure_skip_verify = true
            }
          }
        }
        # ICMP egress probes (added 2026-06-28 after the 2026-06-27 pfSense
        # WAN/egress black-hole incident). Drive the wan-gateway-icmp +
        # internet-egress-icmp scrape jobs (extraScrapeConfigs) — they probe
        # from INSIDE the cluster, so they traverse the exact node -> pfSense NAT
        # egress path that failed. ICMP needs CAP_NET_RAW (added to the
        # deployment container below).
        icmp_egress = {
          prober  = "icmp"
          timeout = "5s"
          icmp = {
            preferred_ip_protocol = "ip4"
            ip_protocol_fallback  = false
          }
        }
        # External DNS reachability: a UDP/53 query (cloudflare.com A) sent to a
        # public resolver target. Fails when egress is down OR the upstream
        # resolver is unreachable — a distinct failure surface from ICMP.
        dns_external = {
          prober  = "dns"
          timeout = "5s"
          dns = {
            transport_protocol    = "udp"
            preferred_ip_protocol = "ip4"
            ip_protocol_fallback  = false
            query_name            = "cloudflare.com"
            query_type            = "A"
            valid_rcodes          = ["NOERROR"]
          }
        }
        # Split-horizon apex canary (added 2026-08-16, replaced the
        # viktorbarzin-apex-probe CronJob). Technitium serves the apex A record
        # that ~80 *.viktorbarzin.me CNAMEs resolve through, and it must track
        # the LIVE Traefik LB IP. When Traefik moved from .200 to .203 on
        # 2026-05-30 and the record went stale, every fresh image pull silently
        # degraded to public DNS -> hairpin -> ImagePullBackOff.
        #
        # This replaces a CronJob that ran every 5 minutes and `pip install`ed
        # dnspython + requests on each run — 288 pods and ~4.8 GB of writes a
        # day to answer one DNS question. As a scrape target it costs neither.
        #
        # validate_answer_rrs is what makes it a canary rather than a liveness
        # check: NOERROR alone would pass on a WRONG address, so the answer must
        # actually contain the expected LB IP. Update the regexp if Traefik's LB
        # IP ever moves — and note that moving it without updating here is
        # exactly the failure this is watching for.
        dns_apex = {
          prober  = "dns"
          timeout = "5s"
          dns = {
            transport_protocol    = "udp"
            preferred_ip_protocol = "ip4"
            ip_protocol_fallback  = false
            query_name            = "viktorbarzin.me"
            query_type            = "A"
            valid_rcodes          = ["NOERROR"]
            validate_answer_rrs = {
              fail_if_not_matches_regexp = [".*\\s+A\\s+10\\.0\\.20\\.203$"]
            }
          }
        }
        # SOA of a Technitium zone (added 2026-11-14): drives the technitium-soa
        # scrape job, one target per instance (primary and the two replica DNS
        # Services). blackbox exports the answer's serial as probe_dns_serial,
        # and TechnitiumReplicaSerialBehind compares each replica's with the
        # primary's. One module per zone because query_name is fixed per module.
        dns_soa_viktorbarzin_me = {
          prober  = "dns"
          timeout = "5s"
          dns = {
            transport_protocol    = "udp"
            preferred_ip_protocol = "ip4"
            ip_protocol_fallback  = false
            query_name            = "viktorbarzin.me"
            query_type            = "SOA"
            valid_rcodes          = ["NOERROR"]
          }
        }
        dns_soa_viktorbarzin_lan = {
          prober  = "dns"
          timeout = "5s"
          dns = {
            transport_protocol    = "udp"
            preferred_ip_protocol = "ip4"
            ip_protocol_fallback  = false
            query_name            = "viktorbarzin.lan"
            query_type            = "SOA"
            valid_rcodes          = ["NOERROR"]
          }
        }
        # TCP connect (added 2026-07-08, ADR-0019): drives the backup-mx-smtp
        # scrape job — probes mx2.viktorbarzin.me:25 (the Oracle backup MX) from
        # inside the cluster, i.e. out over the internet to the reserved public
        # IP. Backend-agnostic TCP handshake; no SMTP dialogue (a plain connect
        # is enough to know the relay is up).
        tcp_connect = {
          prober  = "tcp"
          timeout = "10s"
          tcp = {
            preferred_ip_protocol = "ip4"
            ip_protocol_fallback  = false
          }
        }
        # Plain HTTPS GET expecting a 2xx (added 2026-07-08, ADR-0020): drives
        # the status-page-https scrape job — probes the public status/failover
        # page https://status.viktorbarzin.me (nginx + gatus on mx2, grey-cloud
        # A record) from inside the cluster, i.e. cluster egress -> internet ->
        # mx2. Named after blackbox's conventional http_2xx module. Follows
        # redirects (blackbox default); the empty valid_status_codes default
        # means "2xx only", and fail_if_not_ssl fails a redirect chain that
        # lands on plain http. TLS/DNS failures fail the probe as usual.
        http_2xx = {
          prober  = "http"
          timeout = "10s"
          http = {
            method                = "GET"
            preferred_ip_protocol = "ip4"
            ip_protocol_fallback  = false
            fail_if_not_ssl       = true
            valid_http_versions   = ["HTTP/1.1", "HTTP/2.0"]
          }
        }
      }
    })
  }
}

resource "kubernetes_deployment" "blackbox_exporter" {
  metadata {
    name      = "blackbox-exporter"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    labels = {
      app  = "blackbox-exporter"
      tier = var.tier
      # ADR-0014 service identity: monitoring is a multi-Service namespace, so
      # the namespace alone can't attribute Goldmane flows. Value = the
      # fronting Service name (kubernetes_service.blackbox_exporter is named
      # "blackbox-exporter").
      "service-identity" = "blackbox-exporter"
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "blackbox-exporter"
      }
    }
    template {
      metadata {
        labels = {
          app = "blackbox-exporter"
          # ADR-0014: Goldmane/Felix stamps POD labels onto flows, so the
          # disambiguating identity must live on the pod template (not just
          # the Deployment metadata above). Not in selector → no replace.
          "service-identity" = "blackbox-exporter"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        container {
          name  = "blackbox-exporter"
          image = "prom/blackbox-exporter:v0.30.0"
          args  = ["--config.file=/etc/blackbox_exporter/blackbox.yml"]
          port {
            container_port = 9115
            name           = "http"
          }
          # Sized for the ~55 targets in 16 Prometheus jobs this one exporter
          # now probes (it began as the walloff probe alone). At 48Mi it sat at
          # its limit: working-set daily peaks of 34-50 MB over 28 days, memcg
          # failcnt 2.86M, and 3 OOM kills in 30 days (KernelOOMKiller
          # proc=blackbox_export, k8s-node3, 2026-12-27 06:20Z). 128Mi leaves
          # 2.5x the measured peak for concurrent probes and Go GC lag.
          resources {
            requests = {
              cpu    = "5m"
              memory = "48Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }
          # The icmp_egress module needs raw sockets to send ICMP echo. NET_RAW
          # only — NOT privileged and NOT NET_ADMIN/SYS_ADMIN — so it stays
          # within the Kyverno wave-1 deny-privileged / restrict-sys-admin
          # policies. (2026-06-28, pfSense egress monitoring.)
          security_context {
            capabilities {
              add = ["NET_RAW"]
            }
          }
          volume_mount {
            name       = "config-volume"
            mount_path = "/etc/blackbox_exporter/"
          }
        }
        volume {
          name = "config-volume"
          config_map {
            name = kubernetes_config_map.blackbox_exporter_config.metadata[0].name
          }
        }
        dns_config {
          option {
            name  = "ndots"
            value = "2"
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "blackbox_exporter" {
  metadata {
    name      = "blackbox-exporter"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    labels = {
      app = "blackbox-exporter"
    }
  }
  spec {
    selector = {
      app = "blackbox-exporter"
    }
    port {
      name        = "http"
      port        = 9115
      target_port = 9115
    }
  }
}
