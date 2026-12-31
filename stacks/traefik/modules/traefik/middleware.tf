# Shared Traefik Middleware CRDs
# These are referenced by ingress resources via annotations like:
#   "traefik.ingress.kubernetes.io/router.middlewares" = "traefik-rate-limit@kubernetescrd"

# Rate limiting middleware.
#
# THIS IS A CHAIN, NOT THE LIMITER. `rate-limit` is the name ~115 ingresses
# reference (ingress_factory auto-attaches it, plus a hand-rolled ingress in
# stacks/freedify and the reverse_proxy factory), so the
# name stays and the chain expands in place: real-ip first, then the limiter.
#
# WHY A CHAIN. Until 2026-09-09 this was a bare rateLimit with no
# `sourceCriterion`, which Traefik turns into an IPStrategy over "the request's
# remote address field" (rate_limiter.go New(): a nil SourceCriterion becomes
# &dynamic.IPStrategy{}). Behind the cloudflared tunnel that remote address is
# the cloudflared pod, so every external viewer of every PROXIED host shared ONE
# bucket of 10 req/s. The fix is to key on X-Real-Ip, which the vendored real-ip
# plugin overwrites from the unspoofable TCP peer.
#
# But real-ip was only attached to anubis-* backends (ingress_factory:408).
# Verified on the live forgejo Ingress the same day: its chain was
# retry, error-pages, rate-limit, csp-headers, ai-bot-block, anti-ai-headers,
# buffering — no real-ip anywhere. Adding `requestHeaderName` alone would
# therefore have made things WORSE, not better, for the ~110 non-Anubis
# ingresses:
#
#   - Missing header means an empty key, not a fallback. oxy's
#     makeHeaderExtractor returns req.Header.Get() with no missing-header check,
#     so every request without the header shares a single bucket keyed "". For
#     the NON-PROXIED hosts (forgejo, kms, mail) that is a straight regression:
#     pfSense PROXY-protocol already put the real client in the remote address,
#     so they had working per-client buckets and would have lost them.
#   - Without real-ip the header is client-supplied, so a crawler sending a
#     random X-Real-Ip per request would mint itself an unlimited number of
#     buckets.
#
# Putting real-ip inside the chain fixes both in ONE apply of this stack. The
# alternative — attaching real-ip per-ingress in ingress_factory — fans a
# modules/ change out over ~95 app stacks applied serially, and until each one
# re-applied its ingress would carry the new source key with no header to read.
# The other alternative, adding real-ip to the websecure ENTRYPOINT chain, is a
# static-config change (helm upgrade plus a 3-replica roll) and that block is
# deliberately left alone.
#
# ORDER IS LOAD-BEARING and this is the whole reason for the chain: reached
# before real-ip, the header extractor returns "" for every request and they all
# share one bucket again — no error, just silent collapse.
#
# Running real-ip twice on an Anubis-fronted ingress is harmless: it recomputes
# from the TCP peer, which no middleware changes, so the second pass writes the
# same value.
#
# WHAT THIS DOES NOT DO. Per-client buckets still cannot catch a crawl that
# sends one request per address — 1,993 distinct addresses each making a single
# request never fill any per-client bucket. That is what
# viktor/distributed-crawl-range in stacks/crowdsec is for. And the limits stay
# PER-POD across the 3 Traefik replicas, so the real ceiling is ~3x nominal
# (~30 req/s average, ~150 burst). Traefik 3.7 can share buckets through Redis
# (`rateLimit.redis`), which would make the numbers mean what they say; not done
# here because it puts Redis on the hot path of every request.
resource "kubernetes_manifest" "middleware_rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "rate-limit"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      chain = {
        middlewares = [
          { name = kubectl_manifest.middleware_real_ip.name },
          { name = kubernetes_manifest.middleware_rate_limit_per_client.manifest.metadata.name },
        ]
      }
    }
  }

  field_manager {
    force_conflicts = true
  }

  depends_on = [helm_release.traefik]
}

# The actual limiter. Same 10/50 as before — no new ceiling here, deliberately:
# the 2026-09-09 crawl came through with zero 5xx and zero 504s, so the numbers
# are not what failed, and eight prior per-app carve-outs
# (actualbudget, tripit, health, authentik, dawarich, immich, f1, android-emulator)
# say a tighter global ceiling is the change most likely to break real traffic.
#
# What changed is the bucket KEY. Reference it through `rate-limit` above, never
# directly, or real-ip will not have run and the key will be empty.
resource "kubernetes_manifest" "middleware_rate_limit_per_client" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "rate-limit-per-client"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      rateLimit = {
        average = 10
        burst   = 50
        sourceCriterion = {
          # X-Client-Prefix (real-ip plugin, which runs earlier in the chain): the
          # client's IPv4 address, or its IPv6 /64, so one IPv6 client gets one
          # bucket rather than one per address (2026-11-03).
          requestHeaderName = "X-Client-Prefix"
        }
      }
    }
  }

  field_manager {
    force_conflicts = true
  }

  depends_on = [helm_release.traefik]
}

# Authentik forward auth middleware (default — login required).
# Used by ingress_factory `auth = "required"`.
resource "kubernetes_manifest" "middleware_authentik_forward_auth" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "authentik-forward-auth"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      forwardAuth = {
        address            = "http://auth-proxy.traefik.svc.cluster.local:9000/outpost.goauthentik.io/auth/traefik"
        trustForwardHeader = true
        # Bounds the auth server's own response, which Traefik buffers and
        # returns on a non-2xx (a login redirect or block page). Unset, Traefik
        # warned on every request that it was unlimited. Largest seen over 24h
        # on 2026-10-02: 458 bytes, so 1 MiB is wide headroom.
        maxResponseBodySize = 1048576
        authResponseHeaders = [
          "X-authentik-username",
          "X-authentik-uid",
          "X-authentik-email",
          "X-authentik-name",
          "X-authentik-groups",
          # Break-glass marker. When the embedded outpost 5xxs, the auth-proxy
          # nginx @fallback_auth block serves the static htpasswd and stamps
          # `X-authentik-username: admin` plus `X-Auth-Fallback: true`. Without
          # the header listed here Traefik drops it, so backends and logs see a
          # basic-auth break-glass principal as an indistinguishable SSO admin.
          # Listing it also makes it unforgeable: Traefik deletes each listed
          # header from the client request before copying the auth server's
          # value, so a client-supplied X-Auth-Fallback never reaches a backend.
          "X-Auth-Fallback",
          "Set-Cookie",
        ]
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# Authentik forward auth — public tier. Calls the dedicated public outpost
# (`ak-outpost-public.authentik.svc`) where the `Public` proxy provider is the
# only bound provider, so every request runs the `public-auto-login` flow and
# auto-binds anonymous users to the `guest` user. Users with an existing
# Authentik session keep their real identity in `X-authentik-username`.
# Used by ingress_factory `auth = "public"`.
#
# This is intentionally a different upstream from the standard middleware
# (which targets the embedded outpost via the auth-proxy nginx fallback). The
# `?app=` query param is NOT a working dispatch knob in current Authentik —
# the embedded outpost dispatches by Host header alone, and the catchall's
# forward_domain mode already claims viktorbarzin.me, so the only way to
# isolate the public flow is via a dedicated outpost.
resource "kubernetes_manifest" "middleware_authentik_forward_auth_public" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "authentik-forward-auth-public"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      forwardAuth = {
        address             = "http://ak-outpost-public.authentik.svc.cluster.local:9000/outpost.goauthentik.io/auth/traefik"
        trustForwardHeader  = true
        maxResponseBodySize = 1048576 # see authentik-forward-auth
        authResponseHeaders = [
          "X-authentik-username",
          "X-authentik-uid",
          "X-authentik-email",
          "X-authentik-name",
          "X-authentik-groups",
          # Same break-glass marker as the standard middleware. This tier talks
          # to the dedicated public outpost directly, so the auth-proxy nginx
          # fallback cannot fire on it and the header should never be set here.
          # Listed regardless: Traefik deletes every listed header from the
          # client request, so this is what stops a client from spoofing
          # X-Auth-Fallback into a public-tier backend, and it keeps the two
          # lists identical so a future header addition is not missed on one.
          "X-Auth-Fallback",
          "Set-Cookie",
        ]
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# IP allowlist for local-only access
resource "kubernetes_manifest" "middleware_local_only" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "local-only"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      ipAllowList = {
        sourceRange = [
          "192.168.1.0/24",
          "10.0.0.0/8",
          "192.168.8.0/24",       # London LAN: reaches 10.0.20.0/24 without NAT since 2026-11-22 (ADR-0045)
          "2001:470:6f:43d::/64", # management VLAN 10 by SLAAC (devvm); pfSense drops it as a WAN source
          "fc00::/7",
          "fe80::/10",
        ]
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# IP allowlist for household access across ALL home sites: Sofia LAN + the
# WireGuard spoke LANs (London, Valchedrym) + 10/8 (VLANs, K8s pods/services,
# WG tunnel IPs). Deliberately a SEPARATE middleware from `local-only` —
# widening local-only would grant the remote LANs access to the admin surfaces
# that use it (Prometheus, iDRAC, Loki, …). Use for family-facing services
# (e.g. the immich-frame kiosks) that every household device may open but the
# public internet must not. Pair with ingress_factory `dns_type = "internal"`:
# a Cloudflare-proxied record would deliver public traffic from cloudflared
# POD IPs (inside 10/8) and silently bypass this allowlist.
resource "kubernetes_manifest" "middleware_home_lans_only" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "home-lans-only"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      ipAllowList = {
        sourceRange = [
          "192.168.1.0/24",       # Sofia LAN (hub site)
          "10.0.0.0/8",           # VLANs, K8s pod/svc CIDRs, WG tunnel subnet
          "192.168.8.0/24",       # London LAN (via WG tunnel)
          "192.168.9.0/24",       # London GUEST net — the Portal Plus actually leases here (Portal-75AE8F9C2A8A = 192.168.9.198)
          "192.168.0.0/24",       # Valchedrym LAN (via WG tunnel)
          "192.168.3.0/24",       # Mladost 3 LAN (via WG tunnel)
          "2001:470:6f:43d::/64", # management VLAN 10 by SLAAC (devvm); pfSense drops it as a WAN source
          "fc00::/7",
          "fe80::/10",
        ]
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# HTTPS redirect middleware
resource "kubernetes_manifest" "middleware_redirect_https" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "redirect-https"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      redirectScheme = {
        scheme    = "https"
        permanent = true
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# CSP headers middleware (default)
resource "kubernetes_manifest" "middleware_csp_headers" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "csp-headers"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      headers = {
        contentSecurityPolicy = "frame-ancestors 'self' *.viktorbarzin.me viktorbarzin.me"
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# Security headers middleware (HSTS, X-Frame-Options, etc.)
resource "kubernetes_manifest" "middleware_security_headers" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "security-headers"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      headers = {
        stsSeconds           = 31536000
        stsIncludeSubdomains = true
        frameDeny            = true
        contentTypeNosniff   = true
        browserXssFilter     = true
        referrerPolicy       = "strict-origin-when-cross-origin"
        permissionsPolicy    = "camera=(), microphone=(), geolocation=()"
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# The `mtls` TLSOption was removed on 2026-09-19. It asked Traefik to verify
# client certificates against a Secret named `ca-secret` in this namespace, and
# that Secret has never existed anywhere in the cluster — the only near-match is
# cnpg-system/cnpg-ca-secret, which is CNPG's own and unrelated. Nothing
# referenced the option either: zero Ingresses carried a tls-options annotation
# and zero IngressRoutes set spec.tls.options, checked cluster-wide on the same
# date. So mTLS was never actually enforced on any route by this.
#
# What it did do was cost. Every Traefik pod logged
# `Secret traefik/ca-secret does not exist` about 259 times an hour, 780/hour
# across the three replicas, which is noise in the one component whose logs you
# read during an ingress incident.
#
# It dates from the nginx-ingress era: config.tfvars still carries
# `client_certificate_secret_name = "default/ca-secret"`, which
# scripts/gen_service_stacks.py threads into stacks as a variable, and
# stacks/dbaas has the matching commented-out
# `nginx.ingress.kubernetes.io/auth-tls-secret` annotation. That variable is
# left alone here because it is plumbed through every generated stack; this
# change removes only the Traefik object that referenced a Secret nobody
# creates.
#
# Bringing mTLS back means three things together, not one: create the CA
# Secret, re-add the TLSOption, and point a route at it. Doing only the first
# two rebuilds exactly the state removed here.

# ServersTransport for backends with self-signed certificates
resource "kubernetes_manifest" "servers_transport_insecure" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "ServersTransport"
    metadata = {
      name      = "insecure-skip-verify"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      insecureSkipVerify = true
    }
  }

  depends_on = [helm_release.traefik]
}

# Strip Authentik auth headers/cookies before forwarding to backend
# Useful for backends (iDRAC, TP-Link) that break when receiving extra headers.
#
# X-Auth-Fallback is blanked here too, and this is the SAFE DEFAULT. Where this
# middleware is a route's only anti-spoof control (health/health-api, tripit x3,
# vpn-portal/vpn-portal-sub) a client could otherwise send X-Auth-Fallback itself
# and have it reach the backend untouched, claiming the break-glass principal
# that the nginx auth fallback stamps. Routes where this runs AFTER forward-auth
# need the genuine marker instead, and use the keep-fallback variant below.
resource "kubernetes_manifest" "middleware_strip_auth_headers" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "strip-auth-headers"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      headers = {
        customRequestHeaders = {
          "X-authentik-username" = ""
          "X-authentik-uid"      = ""
          "X-authentik-email"    = ""
          "X-authentik-name"     = ""
          "X-authentik-groups"   = ""
          "X-Auth-Fallback"      = ""
        }
      }
    }
  }

  field_manager {
    force_conflicts = true
  }

  depends_on = [helm_release.traefik]
}

# Client-sent identity headers, dropped at the websecure ENTRYPOINT (main.tf)
# so no request reaches a router carrying them. Forward auth runs later, at
# the router, and sets fresh values on gated routes; on auth-free routes the
# backend now sees none. Before this (2026-11-12), an auth-free route was a way
# to hand a backend a forged X-Authentik-Username: pages.viktorbarzin.me served
# a private Space that way, and offline-reader accepted the forged identity on
# /api/ingest. Separate from strip-auth-headers above, which some routes run
# at a different point in their chain; this list also covers entitlements,
# the JWT and the meta headers the outpost can send.
resource "kubernetes_manifest" "middleware_strip_client_identity" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "strip-client-identity"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      headers = {
        customRequestHeaders = {
          "X-authentik-username"      = ""
          "X-authentik-uid"           = ""
          "X-authentik-email"         = ""
          "X-authentik-name"          = ""
          "X-authentik-groups"        = ""
          "X-authentik-entitlements"  = ""
          "X-authentik-jwt"           = ""
          "X-authentik-meta-jwks"     = ""
          "X-authentik-meta-outpost"  = ""
          "X-authentik-meta-provider" = ""
          "X-authentik-meta-app"      = ""
          "X-authentik-meta-version"  = ""
          "X-Auth-Fallback"           = ""
        }
      }
    }
  }

  field_manager {
    force_conflicts = true
  }

  depends_on = [helm_release.traefik]
}

# Marks every answer that leaves the cluster, Traefik's own 502-504 included,
# at the websecure ENTRYPOINT (main.tf). The outage Worker (stacks/cloudflared,
# worker_failover.js, spec 004 serve.edge-5xx-unreachable) reads it: a 502-504
# without it was made by Cloudflare or cloudflared, so the cluster is
# unreachable and the visitor gets the outage page, not Cloudflare's. That
# happens when the cluster loses its internet link while Cloudflare still holds
# the tunnel's connections (OPNsense restart, 2026-12-27).
resource "kubernetes_manifest" "middleware_origin_stamp" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "origin-stamp"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      headers = {
        customResponseHeaders = {
          "X-Homelab-Origin" = "traefik"
        }
      }
    }
  }

  field_manager {
    force_conflicts = true
  }

  depends_on = [helm_release.traefik]
}

# Same strip, but LEAVES X-Auth-Fallback intact. For routes where this runs after
# traefik-authentik-forward-auth, so the header was stamped by our own auth layer
# rather than sent by the client. Used by the reverse-proxy factory (gw, idrac),
# whose middleware chain puts forward-auth on the line above the strip.
resource "kubernetes_manifest" "middleware_strip_auth_headers_keep_fallback" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "strip-auth-headers-keep-fallback"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      headers = {
        customRequestHeaders = {
          "X-authentik-username" = ""
          "X-authentik-uid"      = ""
          "X-authentik-email"    = ""
          "X-authentik-name"     = ""
          "X-authentik-groups"   = ""
        }
      }
    }
  }

  field_manager {
    force_conflicts = true
  }

  depends_on = [helm_release.traefik]
}

# Immich-specific rate limit (higher limits for photo uploads)
resource "kubernetes_manifest" "middleware_immich_rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "immich-rate-limit"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      rateLimit = {
        average = 1000
        burst   = 20000
        # Bucket per IPv6 /64 (IPv4 unchanged): one IPv6 client holds a whole
        # /64, so per-address buckets do not limit it. The key stays the TCP peer.
        sourceCriterion = {
          ipStrategy = { ipv6Subnet = 64 }
        }
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# ActualBudget-specific rate limit. The Actual web app boots with ~70
# near-parallel requests (55 /data/migrations/*.sql + statics, all served
# max-age=0 so every load re-validates them); the default 10/50 limiter
# 429s the tail and stalls every page load with retry backoff (the
# "Server returned an error while checking its status" screen). Burst must
# absorb a few simultaneous device boots from one client IP.
resource "kubernetes_manifest" "middleware_actualbudget_rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "actualbudget-rate-limit"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      rateLimit = {
        average = 50
        burst   = 300
        # Bucket per IPv6 /64 (IPv4 unchanged): one IPv6 client holds a whole
        # /64, so per-address buckets do not limit it. The key stays the TCP peer.
        sourceCriterion = {
          ipStrategy = { ipv6Subnet = 64 }
        }
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# TripIt-specific rate limit. The trip Photos tab proxies every Immich
# thumbnail through tripit's own /api — scrolling a few-hundred-photo trip
# fires that many parallel image GETs from one client IP, and the default
# 10/50 limiter 429s the tail (fourth instance of the parallel-asset
# pattern, after ha-sofia, ActualBudget, and noVNC). Burst must absorb a
# full trip-gallery scroll plus lightbox prefetches.
resource "kubernetes_manifest" "middleware_tripit_rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "tripit-rate-limit"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      rateLimit = {
        average = 100
        burst   = 1000
        # Bucket per IPv6 /64 (IPv4 unchanged): one IPv6 client holds a whole
        # /64, so per-address buckets do not limit it. The key stays the TCP peer.
        sourceCriterion = {
          ipStrategy = { ipv6Subnet = 64 }
        }
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# Health-specific rate limit. The redesigned, data-dense SPA loads the shell
# (JS chunks + two self-hosted Geist woff2) plus a 5-8 call API burst per page,
# and fast tab-to-tab navigation from one client IP blows past the default
# 10/50 limiter — 429ing the tail so cards/pages render empty (fifth instance
# of the burst pattern, after ha-sofia, ActualBudget, noVNC and tripit). Burst
# absorbs a couple of full page loads back-to-back.
resource "kubernetes_manifest" "middleware_health_rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "health-rate-limit"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      rateLimit = {
        average = 100
        burst   = 1000
        # Bucket per IPv6 /64 (IPv4 unchanged): one IPv6 client holds a whole
        # /64, so per-address buckets do not limit it. The key stays the TCP peer.
        sourceCriterion = {
          ipStrategy = { ipv6Subnet = 64 }
        }
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# Authentik-specific rate limit. The login SPA cold-loads its flow-executor
# JS/CSS chunks from /static (app-served, not a CDN) plus an API burst on / —
# ~70 parallel requests on a fresh/empty-cache login. The default 10/50 limiter
# 429s the tail, and a 429'd ES-module import aborts SPA bootstrap → blank login
# screen for cold/incognito/cache-cleared clients and any clients sharing a NAT
# egress IP (sixth instance of the burst pattern, after ha-sofia, ActualBudget,
# noVNC, tripit and health). authentik was the only first-party SPA still on the
# default limiter. Burst absorbs a couple of full cold loads back-to-back.
resource "kubernetes_manifest" "middleware_authentik_rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "authentik-rate-limit"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      rateLimit = {
        average = 100
        burst   = 1000
        # Bucket per IPv6 /64 (IPv4 unchanged): one IPv6 client holds a whole
        # /64, so per-address buckets do not limit it. The key stays the TCP peer.
        sourceCriterion = {
          ipStrategy = { ipv6Subnet = 64 }
        }
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# Dawarich-specific rate limit. The Rails app serves all its fingerprinted
# assets itself (JS/CSS chunks, SVG store badges, favicons, webmanifest) and
# the map view adds a points/API burst on load — a single page load from one
# client IP blows past the default 10/50 limiter and 429s the asset tail
# (seventh instance of the burst pattern, after ha-sofia, ActualBudget, noVNC,
# tripit, health and authentik). Background location ingestion (mobile
# api_key POSTs) rides the same host, so 429s here also risk
# dropped pings. Burst absorbs a couple of full page loads back-to-back.
resource "kubernetes_manifest" "middleware_dawarich_rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "dawarich-rate-limit"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      rateLimit = {
        average = 100
        burst   = 1000
        # Bucket per IPv6 /64 (IPv4 unchanged): one IPv6 client holds a whole
        # /64, so per-address buckets do not limit it. The key stays the TCP peer.
        sourceCriterion = {
          ipStrategy = { ipv6Subnet = 64 }
        }
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# Nextcloud-specific rate limit. The Nextcloud 35 Files app cold-loads well
# over 50 JS/CSS chunks from /dist in one burst (the server serves them itself),
# so the default 10/50 limiter 429s the tail and the page stays blank.
# Measured 2026-10-12: 122 429s for one LAN client in the 6h after the 32 -> 35
# upgrade, and a headless cold load of a file link 429'd ~100 requests. Native
# WebDAV/CalDAV sync clients ride the same host, so the limiter stays per
# client (real-ip first, keyed on X-Real-Ip) at the 100/1000 used by the other
# app carve-outs.
resource "kubernetes_manifest" "middleware_nextcloud_rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "nextcloud-rate-limit"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      chain = {
        middlewares = [
          { name = kubectl_manifest.middleware_real_ip.name },
          { name = kubernetes_manifest.middleware_nextcloud_rate_limit_per_client.manifest.metadata.name },
        ]
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# The limiter behind nextcloud-rate-limit. Reference the chain above, never
# this one directly, or real-ip will not have run and the key will be empty.
resource "kubernetes_manifest" "middleware_nextcloud_rate_limit_per_client" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "nextcloud-rate-limit-per-client"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      rateLimit = {
        average = 100
        burst   = 1000
        sourceCriterion = {
          # X-Client-Prefix (real-ip plugin, which runs earlier in the chain): the
          # client's IPv4 address, or its IPv6 /64, so one IPv6 client gets one
          # bucket rather than one per address (2026-11-03).
          requestHeaderName = "X-Client-Prefix"
        }
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# Grafana-specific rate limit. A dashboard load fires one query per panel and
# per variable on top of Grafana's JS chunks and icons, so the default 10/50
# limiter 429s the tail and those panels show an error. Measured 2026-12-21:
# one cold load of the 13-panel "Agent pool limits" dashboard drew 50 429s,
# including the dashboard itself. Per client (real-ip first, keyed on
# X-Client-Prefix) at the 100/1000 the other app carve-outs use; Authentik
# forward-auth still gates every request.
resource "kubernetes_manifest" "middleware_grafana_rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "grafana-rate-limit"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      chain = {
        middlewares = [
          { name = kubectl_manifest.middleware_real_ip.name },
          { name = kubernetes_manifest.middleware_grafana_rate_limit_per_client.manifest.metadata.name },
        ]
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# The limiter behind grafana-rate-limit. Reference the chain above, never this
# one directly, or real-ip will not have run and the key will be empty.
resource "kubernetes_manifest" "middleware_grafana_rate_limit_per_client" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "grafana-rate-limit-per-client"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      rateLimit = {
        average = 100
        burst   = 1000
        sourceCriterion = {
          requestHeaderName = "X-Client-Prefix"
        }
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# Compress responses to clients at the entrypoint level (outermost).
# Applied at websecure entrypoint so all responses get compressed.
# Uses includedContentTypes (whitelist) instead of excludedContentTypes:
# - Only compresses text-based types that benefit from compression
# - Binary types (images, video, zip) are never compressed (no wasted CPU)
# - SSE (text/event-stream) is not listed = not compressed (safe for streaming)
# - WebSocket is safe regardless (Hijacker interface bypasses compress)
# - gRPC is hardcoded excluded in Traefik source (always safe)
resource "kubernetes_manifest" "middleware_compress" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "compress"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      compress = {
        minResponseBodyBytes = 1024
        includedContentTypes = [
          "text/html",
          "text/css",
          "text/plain",
          "text/xml",
          "text/javascript",
          "application/javascript",
          "application/json",
          "application/xml",
          "application/xhtml+xml",
          "application/rss+xml",
          "application/atom+xml",
          "image/svg+xml",
          "application/wasm",
          "font/woff2",
          "font/woff",
          "font/ttf",
          "application/manifest+json",
        ]
      }
    }
  }

  field_manager {
    force_conflicts = true
  }

  depends_on = [helm_release.traefik]
}

# ForwardAuth middleware to block known AI bot User-Agents
resource "kubernetes_manifest" "middleware_ai_bot_block" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "ai-bot-block"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      forwardAuth = {
        address             = "http://bot-block-proxy.traefik.svc.cluster.local:8080/auth"
        trustForwardHeader  = true
        maxResponseBodySize = 1048576 # see authentik-forward-auth
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# x402 payment-required middleware. Traefik calls the shared x402-gateway
# in this namespace; the gateway returns 200 (allow) to browsers and curl,
# 402 with x402 PaymentRequiredResponse to declared AI-bot UAs (or to any
# request whose X-PAYMENT header fails facilitator validation).
# DRY_RUN until WALLET_ADDRESS is set on the gateway, in which case the
# gateway always returns 200.
resource "kubernetes_manifest" "middleware_x402" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "x402"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      forwardAuth = {
        address             = "http://x402-gateway.traefik.svc.cluster.local:8080/auth"
        trustForwardHeader  = true
        maxResponseBodySize = 1048576 # see authentik-forward-auth
      }
    }
  }

  depends_on = [helm_release.traefik, kubernetes_service.x402_gateway]
}

# real-ip: rewrites X-Real-Ip to the true client. Trusts Cf-Connecting-Ip only
# from the cloudflared pod peer (trustedProxyCIDRs = the pod CIDR); for any other
# peer it sets X-Real-Ip = the TCP peer — so the value is stable AND unspoofable
# by clients. Attached to every Anubis-fronted site via extra_middlewares (Anubis
# binds its auth JWT to X-Real-Ip). Replaced the old drop-x-real-ip strip, which
# fixed the 2026-07-14 home.viktorbarzin.me cookie flap but 500'd header-less
# requests (no X-Real-Ip and no XFF).
# MUST be kubectl_manifest, NOT kubernetes_manifest: a plugin-shaped Middleware
# spec (spec.plugin.<name>) breaks kubernetes_manifest's type inference and
# taints on every apply — same reason the sablier Middleware uses kubectl.
resource "kubectl_manifest" "middleware_real_ip" {
  yaml_body = yamlencode({
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "real-ip"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      plugin = {
        realip = {
          # Pod CIDRs, both families: cloudflared reaches Traefik from a pod
          # address, IPv4 or (since dual-stack, 2026-11-03) the ULA pod pool.
          trustedProxyCIDRs = ["10.10.0.0/16", "fd62:f088:7d06:100::/56"]
        }
      }
    }
  })

  depends_on = [helm_release.traefik]
}

# analytics-inject: the Rybbit script for the `hosted` Analytics site (id 2)
# on HTML pages of the third-party apps we host (ADR-0041, design "Third-party
# apps"). Runs as a websecure entrypoint middleware after compress (main.tf).
# excludeHosts keeps it off authentication, secrets, admin consoles, remote
# browsers and every first-party app, which load the script themselves (they
# also carry the <meta name="analytics" content="sdk"> opt-out). includeHosts,
# while non-empty, limits it to those hosts for the staged start.
locals {
  analytics_inject_exclude_hosts = [
    "authentik.viktorbarzin.me", "public-auth.viktorbarzin.me",
    "vault.viktorbarzin.me", "vaultwarden.viktorbarzin.me",
    "k8s.viktorbarzin.me", "k8s-portal.viktorbarzin.me",
    "proxmox.viktorbarzin.me", "opnsense.viktorbarzin.me", "pfsense.viktorbarzin.me",
    "headscale.viktorbarzin.me",
    "chrome.viktorbarzin.me", "chrome-hub.viktorbarzin.me", "*.chrome-fleet.viktorbarzin.me", "chrome-fleet.viktorbarzin.me", "chrome-fleet-api.viktorbarzin.me", "chrome-hub-emo.viktorbarzin.me",
    "android-emulator.viktorbarzin.me", "terminal.viktorbarzin.me", "terminal-api.viktorbarzin.me",
    "rybbit.viktorbarzin.me", "glitchtip.viktorbarzin.me",
    # First-party apps (Instrumented apps), which load the script themselves.
    "viktorbarzin.me", "www.viktorbarzin.me", "tv.viktorbarzin.me", "f1.viktorbarzin.me",
    "tripit.viktorbarzin.me", "tripit-api.viktorbarzin.me", "health.viktorbarzin.me", "health-api.viktorbarzin.me",
    "offline-reader.viktorbarzin.me",
    "priority-pass.viktorbarzin.me", "vpn.viktorbarzin.me",
    "plotting-book.viktorbarzin.me", "wrongmove.viktorbarzin.me", "kms.viktorbarzin.me",
    "tasks.viktorbarzin.me", "nextcloud-todos.viktorbarzin.me",
    "pages.viktorbarzin.me", "pages-publish.viktorbarzin.me",
    "tatkovagradina.viktorbarzin.me", "tatkovagradina.com", "www.tatkovagradina.com", "new.tatkovagradina.com",
  ]
  # Empty: every host not in the exclude list. The staged start on
  # 2026-11-09 began with cc.viktorbarzin.me (CyberChef) alone; put a host here
  # to narrow the plugin to it again.
  analytics_inject_include_hosts = []
}

resource "kubectl_manifest" "middleware_analytics_inject" {
  yaml_body = yamlencode({
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "analytics-inject"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      plugin = {
        analytics-inject = {
          siteId       = "2"
          excludeHosts = local.analytics_inject_exclude_hosts
          includeHosts = local.analytics_inject_include_hosts
          # Visitors signed in to Authentik also get /_t/id.js, which stores
          # their Authentik uid for the Rybbit script (analytics-identify
          # below). The cookie is the domain-wide session cookie of the
          # catch-all forward-auth outpost (cookie_domain viktorbarzin.me,
          # stacks/authentik/authentik_provider.tf); its name derives from
          # that provider, so recreating the provider changes it.
          identifySrc    = "/_t/id.js"
          identifyCookie = "authentik_proxy_34f8da53"
        }
      }
    }
  })

  depends_on = [helm_release.traefik]
}

# analytics-identify: the same plugin in identify mode. It answers
# /_t/id.js (route in stacks/rybbit/ingest_path.tf, behind
# authentik-forward-auth) with a script that stores the X-authentik-uid of the
# signed-in user under `rybbit-user-id`, where the Rybbit script reads its
# user id at start. Authentik's uid is the same hashed id our own apps send
# as the OIDC sub, so third-party pageviews join the person those apps
# identify. It never passes a request on.
resource "kubectl_manifest" "middleware_analytics_identify" {
  yaml_body = yamlencode({
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "analytics-identify"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      plugin = {
        analytics-inject = {
          mode = "identify"
        }
      }
    }
  })

  depends_on = [helm_release.traefik]
}

# crowdsec: enforces CrowdSec ban decisions in-process. Attached to the
# `websecure` ENTRYPOINT (main.tf), not to individual routers, so it covers all
# ~195 Ingresses, the 10 IngressRoutes and the catchall without per-ingress
# wiring — including the hand-rolled ingresses that bypass ingress_factory.
#
# Why in-process rather than the Cloudflare edge: every HTTP host in the zone is
# proxied (`cloudflare_proxied_names = []`), so proxied traffic reaches Traefik
# from the cloudflared pod and the L3 nftables bouncer only ever sees 10.10.x.x.
# The edge channel that covered those hosts is throttled by a hard 72h floor
# between successful Lists-API writes, so the edge list disagreed with LAPI for
# 107 of 216 observed hours. Here a decision lands within one poll (~30s).
#
# Why not ForwardAuth: Traefik's forward.go answers 500/502 when the auth backend
# is unreachable with no option to allow (which is why auth-proxy and
# bot-block-proxy exist as shims), and a ForwardAuth backend's RemoteAddr is
# always a Traefik pod, so it cannot tell a real Cf-Connecting-Ip from a spoofed
# one. In-process both problems disappear.
#
# MUST be kubectl_manifest, NOT kubernetes_manifest: a plugin-shaped Middleware
# spec (spec.plugin.<name>) breaks kubernetes_manifest's type inference and
# taints on every apply — same reason real-ip and sablier use kubectl.
resource "kubectl_manifest" "middleware_crowdsec" {
  yaml_body = yamlencode({
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "crowdsec"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      plugin = {
        crowdsec = {
          lapiUrl = "http://crowdsec-service.crowdsec.svc.cluster.local:8080"
          # Traefik reads the key from the Secret crowdsec-bouncer (secrets.tf)
          # in this namespace. A missing Secret or key invalidates the
          # Middleware, and every router that uses it.
          lapiKey = "urn:k8s:secret:crowdsec-bouncer:lapiKey"
          # Fresh enough that an unban is felt immediately (the whole point of
          # moving off the edge). With CAPI included the snapshot is ~16k
          # decisions (2.1 MB measured) per poll per pod, all single IPs, so it
          # is map lookups at request time, not a range scan.
          pollSeconds = 30
          # Origins to enforce. CAPI (the community blocklist) was left out until
          # 2026-10-02 for fear of false positives on CGNAT and carrier
          # addresses. It enforces since 2026-10-02 (Viktor) after a 2-hour dry
          # run in which all 13 would-be blocks were scanners: 11 Tencent Cloud
          # addresses with a fake iOS 13 user agent, 7 of them following the
          # Anubis honeypot link, and 2 self-declared Palo Alto Networks scans.
          origins = ["crowdsec", "cscli", "cscli-import", "lists", "console", "CAPI"]
          # Origins listed here are logged as `action=dry-run-block
          # origin=<origin>` and served instead of blocked; an IP banned by an
          # enforcing origin too is still blocked. Put "CAPI" back here (a
          # dynamic reload, no restart) if CAPI starts blocking real clients.
          dryRunOrigins = []
          # Trust Cf-Connecting-Ip / X-Forwarded-For ONLY from the cloudflared pod
          # peer; any other peer is judged on its own unspoofable TCP address.
          # Same model and same CIDR as real-ip.
          trustedProxyCIDRs = ["10.10.0.0/16", "fd62:f088:7d06:100::/56"]
          # Never gate the auth hosts: a false-positive ban must not be able to
          # wall someone out of the login / WebAuthn flow they would need to fix
          # it. Carried over from the Cloudflare WAF rule this replaces.
          skipHosts = ["authentik.viktorbarzin.me", "public-auth.viktorbarzin.me"]
          # Meta's webhook callbacks come from the same address space as the
          # static Meta blocklist (stacks/crowdsec), so that list refused every
          # Messenger and WhatsApp Cloud API delivery and verify request with a
          # 403. Viktor approved this carve-out on 2026-10-21. It lifts ONLY the
          # meta-asn range decisions, ONLY on these exact host+path pairs; any
          # other ban on the address (Ip-scope, CAPI, another static list)
          # still blocks, and AppSec still inspects the request. Everywhere
          # else the Meta ban is unchanged. The compensating control is the
          # backend: webhook-handler answers 403 to any POST whose
          # X-Hub-Signature (HMAC-SHA1 of the body with the app secret) does not
          # match (chatbot/fbapi ValidSignature), and the GET handshake needs
          # the verify token.
          # tatkovagradina.com and www are exempt on every path ("host/*"),
          # approved by Viktor on 2026-12-18: since the shop moved there from
          # Shopify that day, the Meta list refused Meta's link-preview bot
          # (facebookexternalhit, used by Facebook, Instagram and WhatsApp),
          # its ads crawler (meta-externalads) and its catalogue crawler, about
          # 45 requests in the first 45 minutes, so shop links shared on
          # Instagram showed no preview. The shop sells through Instagram. The
          # pages are public and mostly served from Cloudflare's cache; AppSec
          # and the rate limits still apply. Every other host keeps the ban.
          # Allowed requests log `[crowdsec-bouncer] action=exempt-allow`.
          #
          # viktor/distributed-crawl-range is exempt on the same routes
          # (Viktor, 2026-12-31: "the shop should be accessible"). Meta's crawl
          # of forgejo and the blog makes that scenario ban all of
          # 2a03:2880::/32 for 24h (last on 2026-12-28, 45 addresses in 28
          # min), and the ban then refused Meta's link-preview and catalogue
          # crawlers on the shop: 367 shop requests answered 403 on 29-31 Dec,
          # photos and product pages among them. Of Meta's requests in those
          # three days, about 2,100 went to forgejo and the blog and 148 to the
          # shop. The scenario stays in force on every other host. On the shop
          # it is a crawl signal, not an attack: a public, cached catalogue
          # wants crawlers, and AppSec, the rate limits and the shop's
          # Cloudflare probe rule (stacks/tatkovagradina/domain.tf) still
          # apply. The webhook route takes the same lift; it is Meta's own
          # signed callback.
          exemptScenarios = ["static-blocklist/meta-asn", "viktor/distributed-crawl-range"]
          exemptRoutes = [
            "webhook.viktorbarzin.me/fb/webhook",
            "tatkovagradina.com/*",
            "www.tatkovagradina.com/*",
          ]
          # ENFORCING. It landed as dryRun=true first and the measured window was
          # clean: zero organic would-blocks in an hour, since the enforced set is
          # currently the 4 non-CAPI decisions (cscli-import scanner IPs). The
          # only dry-run hits were the deliberate test bans.
          #
          # Flip back to true to decide-and-log without blocking. Either way the
          # decision lines are `[crowdsec-bouncer] action=block|dry-run-block ...`
          # on the traefik pods' stdout, which is also the alerting surface
          # (Prometheus counters are not cheaply available inside Yaegi).
          dryRun = false

          # AppSec check (ADR-0027): each request that passes the ban check is
          # sent to CrowdSec AppSec before it reaches the backend, and a 403
          # from AppSec blocks it. KILL SWITCH: set appsecEnabled = false. This
          # Middleware is dynamic config, so that is a reload, not a restart.
          appsecEnabled = true
          appsecUrl     = "http://crowdsec-appsec-service.crowdsec.svc.cluster.local:7422"
          # Fails open after this; a breaker stops calling AppSec for 30s when
          # half of the last 20 checks failed.
          appsecTimeoutMs = 200
          # Only a form/JSON/XML body with a known length up to this is sent to
          # AppSec. Every other body (uploads, chunked, multipart, compressed)
          # is never read and streams straight to the backend.
          appsecBodyLimit = 65536
          # Hosts that skip the AppSec check but keep ban enforcement. The
          # Authentik hosts are already out via skipHosts above.
          #
          # immich: Viktor asked for it to be skipped (2026-10-02), after an
          # earlier AppSec setup held its uploads at the ingress. The body
          # policy alone already keeps uploads untouched (a 1 GB upload through
          # the inspected path streamed with 2.7ms of Traefik overhead), so
          # this also takes its JSON API out of the generic rules' reach.
          appsecSkipHosts = ["immich.viktorbarzin.me"]
          # Second AppSec listener that adds the OWASP core rule set, for the
          # public hosts with no Authentik in front of them (Viktor's scope,
          # 2026-10-02), computed from the live Ingresses in crs-hosts.tf minus
          # the replay-driven exclusions there. Each listener has its own
          # breaker, so a failing CRS listener cannot switch the default off.
          appsecCrsUrl   = "http://crowdsec-appsec-crs.crowdsec.svc.cluster.local:7423"
          appsecCrsHosts = local.appsec_crs_hosts
        }
      }
    }
  })

  # lapiKey names the Secret crowdsec-bouncer, which must exist first.
  depends_on = [helm_release.traefik, kubernetes_manifest.external_secret]
}

# X-Robots-Tag header to discourage compliant AI crawlers
resource "kubernetes_manifest" "middleware_anti_ai_headers" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "anti-ai-headers"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      headers = {
        customResponseHeaders = {
          "X-Robots-Tag" = "noai, noimageai"
        }
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# Retry middleware for transient backend failures (502/503 during restarts)
resource "kubernetes_manifest" "middleware_retry" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "retry"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      retry = {
        attempts        = 2
        initialInterval = "100ms"
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# android-emulator noVNC rate limit. noVNC 1.3 ships unbundled: vnc.html
# pulls ~60 ES modules in parallel on every page open, and the default
# 10/50 limiter 429s the tail — the loader then waits forever on the
# missing modules ("stuck on loading", verified 38x429 at a 90-request
# burst on 2026-06-12). Same remedy as actualbudget/immich.
resource "kubernetes_manifest" "middleware_android_emulator_rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "android-emulator-rate-limit"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      rateLimit = {
        average = 50
        burst   = 300
        # Bucket per IPv6 /64 (IPv4 unchanged): one IPv6 client holds a whole
        # /64, so per-address buckets do not limit it. The key stays the TCP peer.
        sourceCriterion = {
          ipStrategy = { ipv6Subnet = 64 }
        }
      }
    }
  }

  depends_on = [helm_release.traefik]
}

# f1-stream video rate limit. Separate from the shared `rate-limit` above
# because f1 serves HLS, and HLS is a request-per-segment protocol rather than
# a page load.
#
# Why a separate middleware and not a bump to the shared one: 115 ingresses
# reference `rate-limit`, and raising it for all of them to suit one video host
# would remove a limit those hosts still want.
#
# Two problems it fixes, in order of severity.
#
# 1. THE BUCKET KEY. The shared `rate-limit` sets no `sourceCriterion`, so
#    Traefik falls back to an IPStrategy over "the request's remote address
#    field" (rate_limiter.go New(): a nil SourceCriterion becomes
#    &dynamic.IPStrategy{}). Behind the cloudflared tunnel that remote address
#    is the cloudflared pod, so every viewer on the planet shares ONE bucket of
#    10 req/s. `requestHeaderName = "X-Real-Ip"` moves the key to the real
#    client. This works because ingress_factory auto-attaches the `real-ip`
#    plugin FIRST for every anubis-* backend and extra_middlewares are appended
#    LAST, so real-ip has already stamped X-Real-Ip by the time this runs —
#    on the tunnel path from Cf-Connecting-Ip, on the grey-cloud path from the
#    unspoofable TCP peer (real-ip-plugin/main.go:125 sets it unconditionally
#    once the peer parses). Order is load-bearing: reached before real-ip, the
#    oxy header extractor returns "" for every request and they all share one
#    bucket again — no error, just silent collapse (oxy utils/source.go
#    makeHeaderExtractor returns req.Header.Get() with no missing-header check).
#    FIXED FLEET-WIDE 2026-09-09. The shared `rate-limit` became a chain
#    (real-ip, then rate-limit-per-client with the same X-Real-Ip source key),
#    so blog, jsoncrack, cyberchef, homepage and real-estate-crawler get
#    per-client buckets too. Verified live against forgejo: 600 concurrent
#    requests from one client returned 82 × 200 and 518 × 429, while a second
#    client with a different X-Real-Ip got 10 × 200 and zero 429s during the
#    same burst.
#
# 2. THE CEILING. Measured against the app's own constants rather than guessed:
#      - live ladder: SEGMENT_SECONDS = 4, PLAYLIST_LENGTH = 6
#        (f1-stream backend/transcode.py:75, :91)
#      - replay ladder: SEGMENT_SECONDS = 6, three rungs
#        (backend/replays/library.py:51, :87), and the upstream feeds run 6s too
#        (backend/pdt.py:75-77)
#    So one viewer costs ~0.5 req/s live (a segment plus a media-playlist
#    refresh every 4s) and ~0.33 req/s on a replay. The bursts are what bite:
#    a cold start with p2p-media-loader prefetching a 20-30s buffer pulls ~8
#    segments plus two playlists at once, a replay seek fires a Range storm,
#    and the SvelteKit SPA shell has the same parallel-asset shape that already
#    pushed actualbudget, tripit, health, authentik, dawarich and noVNC off the
#    default 10/50.
#    average 200 / burst 2000 (per second — Traefik's default period) is ~80x
#    the worst realistic steady state (a five-person watch party sharing one
#    CGNAT egress, ~2.5 req/s) and ~25x its worst burst. Deliberately loose:
#    a 429 on a segment is a stall mid-race, the request itself is a static
#    file read or a proxy pass, and abuse is already covered by CrowdSec at the
#    entrypoint, the Anubis PoW on the HTML and the x402 gateway. Sits between
#    the 100/1000 SPA family and immich's 1000/20000.
#
# RIGHTSIZING NOTE: do not fold this back into the shared 10/50. The numbers
# above are the reason it exists, and the sourceCriterion is not optional on a
# tunnelled host.
resource "kubernetes_manifest" "middleware_f1_rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "f1-rate-limit"
      namespace = kubernetes_namespace.traefik.metadata[0].name
    }
    spec = {
      rateLimit = {
        average = 200
        burst   = 2000
        sourceCriterion = {
          # X-Client-Prefix (real-ip plugin, which runs earlier in the chain): the
          # client's IPv4 address, or its IPv6 /64, so one IPv6 client gets one
          # bucket rather than one per address (2026-11-03).
          requestHeaderName = "X-Client-Prefix"
        }
      }
    }
  }

  depends_on = [helm_release.traefik]
}
