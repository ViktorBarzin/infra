variable "tls_secret_name" {}
variable "tier" { type = string }
# The namespace's entry of local.restart_groups (root terragrunt.hcl): its
# restart-group label and its pods' PriorityClass.
variable "restart_group" {
  type = object({
    group          = string
    class          = string
    gpu_class      = string
    hub            = bool
    ns_labels      = map(string)
    ns_annotations = map(string)
  })
}
variable "public_ip" {
  type        = string
  description = "The home WAN IPv4 (config.tfvars public_ip). CrowdSec never bans it; its overflows are logged only (crowdsec_home_never_ban_*)."
  validation {
    condition     = can(regex("^\\d{1,3}(\\.\\d{1,3}){3}$", var.public_ip)) && can(cidrhost("${var.public_ip}/32", 0))
    error_message = "public_ip must be one IPv4 address."
  }
}
variable "mysql_host" { type = string }
variable "postgresql_host" { type = string }
resource "kubernetes_namespace" "crowdsec" {
  metadata {
    name = "crowdsec"
    labels = merge({
      tier                               = var.tier
      "resource-governance/custom-quota" = "true"
    }, var.restart_group.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Held in a local, as the whitelist below is, so the agent Deployment
# (agent.tf) can hash it into its pod template. Each scenario is a subPath
# mount, which never hot-updates, so before 2026-12-10 an edit here changed
# the ConfigMap and nothing else until the agents restarted.
locals {
  crowdsec_custom_scenarios = {
    "http-403-abuse.yaml" = <<-YAML
      type: leaky
      name: crowdsecurity/http-403-abuse
      description: "Detect IPs triggering too many HTTP 403s in NGINX ingress logs"
      filter: "evt.Meta.log_type == 'http_access-log' && evt.Parsed.status == '403'"
      groupby: "evt.Meta.source_ip"
      leakspeed: "2s"
      capacity: 10
      blackhole: 5m
      labels:
        service: http
        behavior: abusive_403
        remediation: true
    YAML
    # terminal-api.viktorbarzin.me (stacks/terminal/terminal_api.tf) is the
    # public machine API for Terminal Lobby. A legitimate caller never gets a
    # 401 there, so a handful of failures from one address is a credential
    # guess or a stale token: ban after 5 inside roughly a minute. Router name,
    # not target_fqdn: evt.Parsed.traefik_router_name is the field the traefik
    # parser actually populates (see the immich whitelist below). Every router
    # of that IngressRoute is named terminal-terminal-api-<hash>.
    "terminal-api-auth-bf.yaml" = <<-YAML
      type: leaky
      name: viktor/terminal-api-auth-bf
      description: "Repeated 401s on terminal-api.viktorbarzin.me (bearer-token guessing)"
      filter: "evt.Meta.log_type == 'http_access-log' && evt.Parsed.status == '401' && evt.Parsed.traefik_router_name contains 'terminal-terminal-api-'"
      groupby: "evt.Meta.source_ip"
      leakspeed: "12s"
      capacity: 5
      blackhole: 5m
      labels:
        service: http
        behavior: http:bruteforce
        remediation: true
    YAML
    # Emergency Access password guessing. While the Authentik outpost is down
    # the auth-proxy nginx (stacks/traefik, @fallback_auth) gates every
    # forward-auth host with one basic-auth password. A browser sends that as
    # a GET with an Authorization header, which LePresidente/http-generic-
    # 401-bf (POST only) never counted. A wrong password answers 401 with
    # X-Auth-Fallback-Credentials: sent; 5 inside roughly a minute from one
    # address bans (Viktor, 2027-01-01). Requests with no password are the
    # outage itself and are dropped by viktor/auth-fallback-no-credentials.
    "auth-fallback-bf.yaml" = <<-YAML
      type: leaky
      name: viktor/auth-fallback-bf
      description: "Repeated wrong Emergency Access passwords on the sign-in proxy fallback"
      filter: "evt.Meta.log_type == 'http_access-log' && evt.Parsed.status == '401' && evt.Unmarshaled.traefik?.['downstream_X-Auth-Fallback'] == 'true' && evt.Unmarshaled.traefik?.['downstream_X-Auth-Fallback-Credentials'] == 'sent'"
      groupby: "evt.Meta.source_ip"
      leakspeed: "12s"
      capacity: 5
      blackhole: 5m
      labels:
        service: http
        behavior: http:bruteforce
        remediation: true
    YAML
    # Actual Budget (budget-viktor / budget-anca) password guessing. A wrong
    # password on POST /account/login answers 400 (reason invalid-password),
    # and Actual's own limiter answers 429 after 5 failures in 15 minutes
    # (read from the running sync-server, 2026-10-26). Both count. A person
    # who mistypes a few times stays under capacity; a 6th failure while the
    # bucket drains one per minute bans. This is the detection that is meant
    # to stay on Actual once viktor/actualbudget-app-files-whitelist below
    # stops the app's own boot downloads from scoring.
    "actualbudget-login-bf.yaml" = <<-YAML
      type: leaky
      name: viktor/actualbudget-login-bf
      description: "Repeated failed logins on Actual Budget (password guessing)"
      filter: "evt.Meta.log_type == 'http_access-log' && evt.Parsed.traefik_router_name startsWith 'actualbudget-budget-' && evt.Parsed.verb == 'POST' && evt.Parsed.request startsWith '/account/login' && evt.Parsed.status in ['400', '429']"
      groupby: "evt.Meta.source_ip"
      leakspeed: "1m"
      capacity: 5
      blackhole: 5m
      labels:
        service: http
        behavior: http:bruteforce
        remediation: true
    YAML
    # ---------------------------------------------------------------------
    # Two hub scenarios re-declared LOCALLY to fix their groupby. Upstream both
    # group by "evt.Meta.source_ip + '/' + evt.Parsed.target_fqdn", but NEITHER
    # traefik parser path ever creates evt.PARSED.target_fqdn — verified with
    # `cscli explain` on a real access-log line in both formats (CLF, and JSON
    # since 2026-09-01): the field is absent from evt.Parsed in both, while
    # traefik_router_name is populated
    # ("forgejo-forgejo-forgejo-viktorbarzin-me@kubernetes"). The JSON node of
    # crowdsecurity/traefik-logs does set target_fqdn, but as `meta:`, so it
    # lands in evt.META.target_fqdn — a different map from the one upstream's
    # groupby reads. The same finding is why the nextcloud-webdav whitelist
    # below is scoped by traefik_router_name.
    #
    # Grouping by router rather than by host is kept deliberately now that
    # evt.Meta.target_fqdn exists: a router is at least as specific as a host
    # (several routers can share one host), so switching would loosen the key
    # rather than tighten it, and it is not a change worth riding along with a
    # log-format change.
    #
    # So the key collapses to "<ip>/" and every host shares ONE bucket per IP.
    # That is more aggressive than upstream intends, not less: 10 distinct 404
    # paths spread across ten different hosts look identical to 10 probes against
    # one. Grouping by router restores the per-host partitioning upstream is
    # written for, which is a LOOSENING — it removes cross-host false positives
    # rather than adding detections.
    #
    # These are verbatim copies of the hub definitions with ONLY groupby changed,
    # so they need re-diffing against the hub when crowdsec's collections update.
    "http-probing.yaml" : <<-YAML
      # 404 scan
      type: leaky
      name: crowdsecurity/http-probing
      description: "Detect site scanning/probing from a single ip"
      filter: "evt.Meta.service == 'http' && evt.Meta.http_status in ['404', '403', '400'] && evt.Parsed.static_ressource == 'false'"
      groupby: "evt.Meta.source_ip + '/' + evt.Parsed.traefik_router_name"
      distinct: "evt.Meta.http_path"
      capacity: 10
      reprocess: true
      leakspeed: "10s"
      blackhole: 5m
      labels:
        remediation: true
        classification:
          - attack.T1595
        behavior: "http:scan"
        label: "HTTP Probing"
        spoofable: 0
        service: http
        confidence: 1
      YAML
    "http-crawl-non_statics.yaml" : <<-YAML
      type: leaky
      name: crowdsecurity/http-crawl-non_statics
      description: "Detect aggressive crawl on non static resources"
      filter: "evt.Meta.log_type in ['http_access-log', 'http_error-log'] && evt.Parsed.static_ressource == 'false' && evt.Parsed.verb in ['GET', 'HEAD']"
      distinct: "evt.Parsed.file_name"
      leakspeed: 0.5s
      capacity: 40
      cache_size: 5
      groupby: "evt.Meta.source_ip + '/' + evt.Parsed.traefik_router_name"
      blackhole: 1m
      labels:
        confidence: 1
        spoofable: 0
        classification:
          - attack.T1595
        behavior: "http:crawl"
        service: http
        label: "Aggressive Crawl"
        remediation: true
      YAML
    # viktor/forgejo-crawl-slow LIVED HERE and was retired 2026-09-10 on
    # Viktor's call. The scenario and the measurements behind its thresholds are
    # in the history of this file, one commit back.
    #
    # Why it went: measured on node3 during a live crawl, once the agents were
    # finally scraped, it held 12,521 leaky buckets and had overflowed 0 times,
    # against viktor/distributed-crawl-range's 1,373 buckets and 5,023
    # overflows. It grouped by IPv6 /64 and this crawler rotates ACROSS /64s, so
    # nearly every request minted a bucket that caught nobody. Each bucket
    # carries a queue of parsed events, so the agent climbed 566 -> 788 MiB in
    # two hours against the 1 GiB limit raised the day before. An OOM restarts
    # the pod and drops EVERY scenario's in-memory state, so a detector catching
    # nothing was endangering the one doing the work.
    #
    # What is given up: it was written for a SLOW crawler reading forgejo
    # patiently from a single address. It never caught one, and Anubis has
    # fronted forgejo since 2026-09-09, which challenges exactly that client.
    # A crawl that sends ONE request per source address, from hundreds of
    # addresses at once. Groups by the source's registered prefix
    # (evt.Meta.SourceRange, from crowdsecurity/geoip-enrich) and counts DISTINCT
    # ADDRESSES rather than requests, because the number of addresses is the only
    # part of the signature that separates this from ordinary traffic.
    #
    # WHY NEITHER EXISTING SCENARIO SEES IT. Measured on the live agent
    # 2026-09-09: crowdsecurity/http-crawl-non_statics instantiated 10,510
    # buckets, poured 1.3 events into each, and overflowed 0 times.
    # viktor/forgejo-crawl-slow groups by IPv6 /64 and fails the same way,
    # because this crawler rotates ACROSS /64s. Per-source bucketing cannot
    # work on one request per address, whatever the threshold.
    #
    # WHY DISTINCT ADDRESSES AND NOT REQUEST RATE. A per-range request-rate
    # bucket cannot separate the two populations: the crawl ran at ~150-210
    # req/min per range, while the largest confirmed legitimate single client
    # here bursts to 587 req/min (Viktor's phone syncing to immich). Distinct
    # addresses per range separates them by two orders of magnitude, and 587
    # requests from one phone pour exactly ONE token.
    #
    # MEASURED, three windows of traefik access logs (distinct source addresses
    # per netblock, private + CGNAT excluded):
    #
    #   window                          legitimate max   crawler /29s
    #   2026-09-08 12:00-12:05Z         2                27, 36, 50, 56, 58
    #   2026-09-08 19:00-19:05Z         3                42, 52, 55, 61, 61
    #   2026-09-09 08:05-08:06Z (1min)  3                328, 328, 338, 338
    #
    # Legitimate p99 is 2-3 addresses per netblock in every window, and the
    # median is 1. capacity 30 sits 10x above the measured legitimate ceiling
    # and fills in ~5s at the crawl's peak rate.
    #
    # leakspeed 30s drains 2 addresses/minute, so a range that presents a new
    # client every half minute forever never overflows; only a burst of 30
    # net-new addresses does.
    #
    # SIX rotating-proxy ranges were active in those windows
    # (2a10:4a00::/29, 2a10:7b00::/29, 2a12:da80::/29, 2a12:f540::/29,
    # 2a13:dcc0::/29, 2a13:f40::/29) while the static blocklist added the same
    # day covers two ASNs. That gap is what this scenario is for: it needs no
    # list, no ASN lookup and no advance knowledge of the operator.
    #
    # GROUPED BY SourceRange, NOT BY ASN, for three reasons:
    #   - The two databases disagree. MaxMind resolves the crawler's addresses
    #     to AS54852 / F4-NETWORKS where RIPE's route object says AS214483, so
    #     an AS-keyed rule's behaviour depends on which one you ask.
    #   - scope: AS is SILENTLY DISCARDED by our Traefik bouncer plugin, which
    #     handles only `ip` and `range` (crowdsec-bouncer-plugin/main.go:193-197).
    #     An AS-scoped decision would detect and then enforce nothing — the same
    #     shape as the captcha_remediation trap removed on 2026-09-02.
    #   - Detection and enforcement stay the same prefix, so the ban covers
    #     exactly what tripped it.
    #
    # EMPTY-SourceRange FALLBACK. GeoLite2-ASN.mmdb is baked into the image and
    # dated 11 May, so a prefix allocated since then resolves to nothing. Without
    # the fallback every unknown source would share one bucket keyed "" and emit
    # a decision with an empty scope; with it they fall back to /64 (IPv6) or /24
    # (IPv4). A crawler inside an unknown prefix then gets one bucket per /64
    # again, which is the pre-existing blind spot rather than a new one — the
    # durable fix is refreshing the mmdb.
    #
    # A false positive bans one registered prefix for 4h via
    # default_range_remediation, announces it in Slack, and lifts with
    # `homelab crowdsec unban <cidr>` — NOT `cscli decisions delete --ip`, which
    # does not match a range-scoped decision (docs/runbooks/crowdsec-manual-bans.md).
    "distributed-crawl-range.yaml" : <<-YAML
      type: leaky
      name: viktor/distributed-crawl-range
      description: "Detect a crawl spread across many addresses in one registered prefix"
      filter: "evt.Meta.log_type in ['http_access-log', 'http_error-log']"
      # Distinct ADDRESSES, not distinct pages: one request per address is the
      # whole signature, so counting requests would see nothing.
      distinct: "evt.Meta.source_ip"
      capacity: 30
      leakspeed: 30s
      # cache_size >= capacity, so an evicted address cannot pour a second time
      # and inflate the count (same reasoning as forgejo-crawl-slow above).
      cache_size: 60
      groupby: 'evt.Meta.SourceRange != "" ? evt.Meta.SourceRange : (IsIPV6(evt.Meta.source_ip) ? IpToRange(evt.Meta.source_ip, "/64") : IpToRange(evt.Meta.source_ip, "/24"))'
      scope:
        type: Range
        expression: 'evt.Meta.SourceRange != "" ? evt.Meta.SourceRange : (IsIPV6(evt.Meta.source_ip) ? IpToRange(evt.Meta.source_ip, "/64") : IpToRange(evt.Meta.source_ip, "/24"))'
      blackhole: 5m
      labels:
        confidence: 3
        spoofable: 0
        classification:
          - attack.T1595
        behavior: "http:crawl"
        service: http
        label: "Distributed crawl from one registered prefix"
        remediation: true
    YAML
    # The Wrongmove app's own 429s on /api do not count (Viktor's decision,
    # 2026-12-10, realestate-crawler bead wm-cyaq). The app limits each address
    # itself (10 searches a minute per pod, api-rate-limit.server.ts) and
    # answers 429 with Retry-After. On 2026-12-02 six of those in 1.3 s banned
    # the UK VPN exit for 4h, and the ban answers 403 on every homelab host,
    # not only Wrongmove. A client that retries a refused stream, or several
    # people behind one office or CGNAT address, lost every site that way.
    #
    # Scoped to the 429s the app answered (OriginStatus 429). A 429 from a
    # Traefik rate-limit middleware never reaches the backend (OriginStatus 0)
    # and still counts, so a real flood is still banned. Every other host and
    # every other Wrongmove path still counts too. The exclusion is in this
    # filter, not in a parser whitelist, so the same lines still feed
    # http-crawl-non_statics and the other scenarios. The router name is the
    # one in the live access log
    # (wrongmove-wrongmove-wrongmove-viktorbarzin-me@kubernetes).
    "http-429-abuse.yaml" : <<-YAML
      type: leaky
      name: crowdsecurity/http-429-abuse
      description: "Detect IPs repeatedly triggering rate-limit (HTTP 429)"
      filter: "evt.Meta.log_type == 'http_access-log' && evt.Parsed.status == '429' && !(evt.Parsed.traefik_router_name startsWith 'wrongmove-wrongmove-wrongmove-viktorbarzin-me' && evt.Parsed.request startsWith '/api/' && int(evt.Unmarshaled.traefik?.OriginStatus ?? 0) == 429)"
      groupby: "evt.Meta.source_ip"
      leakspeed: "10s"
      capacity: 5
      blackhole: 1m
      labels:
        service: http
        behavior: rate_limit_abuse
        remediation: true
      YAML
  }
}

resource "kubernetes_config_map" "crowdsec_custom_scenarios" {
  metadata {
    name      = "crowdsec-custom-scenarios"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
    labels = {
      "app.kubernetes.io/name" = "crowdsec"
    }
  }

  data = local.crowdsec_custom_scenarios
}

# Whitelist for trusted IPs that should never be blocked. Held in a local
# rather than inline so the agent Deployments and helm_release (AppSec) can
# hash it: hashing the configmap's
# data attribute fails at plan time with templatefile "returned an
# inconsistent result", because that attribute is unknown while it changes.
locals {
  crowdsec_whitelist_yaml = <<-YAML
    name: crowdsecurity/whitelist-trusted-ips
    description: "Whitelist for trusted IPs that should never be blocked"
    whitelist:
      reason: "Trusted IP - never block"
      # The home address is NOT listed: this parser whitelist would stop
      # detection on its traffic. It is never banned instead; the
      # postoverflow whitelists crowdsec_home_never_ban_* below drop its
      # overflows after detection (Viktor, 2027-01-01).
      # London is deliberately NOT listed (Viktor, 2026-10-02): its addresses
      # are treated like any public IP. Since the Flint took the Hyperoptic
      # line directly, the London IPv4 137.220.71.46 is a carrier-grade NAT
      # address very likely shared with other Hyperoptic customers, and the
      # IPv6 /56 2a01:4b00:ab23:1200::/56 is left unlisted too. Accepted
      # risk: a ban on the IPv4 cuts off every device in the flat for its
      # duration. If London reports being blocked, `cscli decisions list`
      # and `cscli decisions delete --id` lift it in about 33 s. The path
      # whitelists below (Nextcloud WebDAV, Immich assets, bouncer refusals)
      # still cover the scenarios that caused the earlier false bans.
      # Plan: docs/plans/2026-10-02-london-dns-block-monitoring.md.
      cidr:
        # Meta CORPORATE egress, Viktor's work VPN. Added 2026-09-07 after
        # finding he was blocked from his own sites twice over whenever it was
        # on: this /44 was inside the static Meta-ASN blocklist (removed from
        # it in the same commit), AND viktor/forgejo-crawl-slow had separately
        # banned 2620:10d:c092:400::4:2f8a, a single address inside it, which
        # was him browsing.
        #
        # This is NOT the crawler. The crawl runs from 2a03:2880::/32; corp
        # egress is a different prefix, so exempting it costs nothing against
        # the swarm. The occupants are employees on a managed network.
        #
        # NOTE the two halves are both needed and do different jobs: a
        # whitelist is PARSER-STAGE, so it stops scenarios from CREATING
        # decisions but does nothing about an already-imported one. Removing
        # the range from the static list is what lifts the existing block.
        - "2620:10d:c090::/44"
        # The IPv4 halves of the same corporate egress, added 2026-09-11 after
        # it happened a SECOND time. The 2026-09-07 fix above covered only the
        # v6 prefix, so connecting over Meta corp IPv4 was still blocked
        # zone-wide: 129 refusals in 24 h across seven hosts, worst on terminal
        # (56), then ha-london (23), ha-sofia (20), f1 (12). Both ranges were
        # removed from the static list in the same commit, and AS54115 was
        # dropped from the regeneration sweep so it cannot return.
        #
        # Measured the same day: all 23 AS54115 prefixes are disjoint from
        # everything AS32934 and AS63293 announce, so this exempts no crawler.
        - "163.114.128.0/20"  # Meta corp egress, v4
        - "199.201.64.0/22"   # Meta corp egress, v4
        # Never ban internal/cluster/LAN/tailnet sources. Enforcement (edge
        # Worker + firewall-bouncer) drops on real source IP, so an internal
        # range slipping into a decision could blackhole legit traffic — this
        # makes that structurally impossible at the decision layer.
        - "10.0.0.0/8"        # k8s nodes/pods/services + VLAN 10/20
        - "172.16.0.0/12"     # RFC1918
        - "192.168.0.0/16"    # LAN (192.168.1.0/24) + Sofia
        - "100.64.0.0/10"     # Headscale tailnet (CGNAT)
    ---
    name: viktor/immich-asset-paths-whitelist
    description: "Don't penalise legit Immich timeline bursts (mobile scrub, web grid)"
    # WAS INERT FROM THE DAY IT WAS WRITTEN UNTIL 2026-09-09. It read
    # evt.Parsed.target_fqdn, which no traefik parser path creates — the JSON
    # node writes evt.Meta.target_fqdn, a different map, and CLF writes
    # neither. `cscli explain` on an Immich 404 reported "unchanged" in both
    # log formats, so it never suppressed anything and Immich has had no
    # false-positive protection at all.
    #
    # Fixed here to evt.Parsed.traefik_router_name, the field
    # viktor/nextcloud-webdav-whitelist below already uses and which is
    # verified working at 4,397 suppressions. The router name is the FULL one
    # (immich-immich-immich-viktorbarzin-me@kubernetes, confirmed in the live
    # access log 2026-09-09) rather than a shorter substring, because
    # "immich-viktorbarzin-me" alone would also match the three
    # highlights-immich* routers, which are public share pages and are NOT
    # what this exemption is for.
    #
    # This does START suppressing detections, which is why it lands BEFORE the
    # new range-grouped scenario rather than after: tightening detection while
    # Immich's own exemption is dead is how the earlier self-blocking
    # happened.
    whitelist:
      reason: "Immich asset endpoints are auth-gated; mobile scrub legitimately bursts"
      expression:
        - >
          evt.Parsed.traefik_router_name contains "immich-immich-immich-viktorbarzin-me" &&
          (evt.Parsed.request startsWith "/api/assets/" ||
           evt.Parsed.request startsWith "/api/timeline/" ||
           evt.Parsed.request startsWith "/api/asset/" ||
           evt.Parsed.request startsWith "/api/search/" ||
           evt.Parsed.request startsWith "/api/memories" ||
           evt.Parsed.request startsWith "/api/albums" ||
           evt.Parsed.request startsWith "/api/activities")
    ---
    name: viktor/nextcloud-webdav-whitelist
    description: "Nextcloud WebDAV paths carry the account name 'admin' — not admin-panel probing"
    whitelist:
      reason: "Nextcloud-iOS/desktop PROPFIND 404s on /remote.php/dav/files/admin/... are legit sync misses; crowdsecurity/http-admin-interface-probing matches 'admin' in the path and banned the client's shared egress IP (Viktor's London Hyperoptic line, 2026-07-19). Scoped by traefik_router_name (no traefik parser path populates evt.Parsed.target_fqdn — the JSON node sets it as evt.Meta.target_fqdn instead, re-verified 2026-09-01) plus the Nextcloud-exclusive /remote.php/ prefix. Also /index.php/core/preview, whose thumbnail 404 bursts tripped http-probing (2026-09-27). Nextcloud's own auth (401/403) still gates it."
      expression:
        - >
          evt.Parsed.traefik_router_name contains "nextcloud-viktorbarzin-me" &&
          evt.Parsed.request startsWith "/remote.php/"
        # Thumbnails. Nextcloud-iOS asks for ~100 previews at once when a
        # photo folder opens, and every file without a preview answers 404.
        # That is 10 distinct 404 paths within seconds, so
        # crowdsecurity/http-probing banned Viktor's phone on 2026-09-27
        # (82.77.92.194, Digi Romania, 100 preview 404s in one minute at
        # 02:19 UTC). The endpoint needs a logged-in session, so Nextcloud's
        # own auth still gates it.
        - >
          evt.Parsed.traefik_router_name contains "nextcloud-viktorbarzin-me" &&
          evt.Parsed.request startsWith "/index.php/core/preview"
    ---
    name: viktor/terminal-authed-whitelist
    description: "Terminal Lobby backends only answer a logged-in user, so their 404s are not probing"
    # The four IngressRoutes in stacks/terminal that reach the lobby's own
    # backends (session-events, file-api, skills-api, tmux-api) all run
    # authentik-forward-auth and then tl-proxy-secret before the backend.
    # A request without an Authentik session is answered by the forward-auth
    # middleware and never reaches the backend, so it is logged with
    # OriginStatus 0 and stays scored. A non-zero OriginStatus on these
    # routers means a logged-in user's own page made the request.
    #
    # On 2026-10-03 at 15:11 UTC Viktor's phone (148.252.140.64, Vodafone UK)
    # was banned by crowdsecurity/http-probing: the text view asked for 34
    # transcript pictures that session-events could not find, about 12 times
    # each in seven seconds, which made 421 distinct-path 404s on
    # /result/<session>/<toolId>/image/0. The pictures sat in a subagent's
    # transcript, which the picture route did not read at the time.
    #
    # Router names come from the live access log (terminal-session-events-
    # 136d9220e8254f339cf9@kubernetescrd); the suffix is a hash of the route,
    # so the match is on the prefix.
    whitelist:
      reason: "Authentik-gated Terminal Lobby backend answered, so the client is a logged-in user"
      expression:
        - >
          (evt.Parsed.traefik_router_name startsWith "terminal-session-events-" ||
           evt.Parsed.traefik_router_name startsWith "terminal-file-api-" ||
           evt.Parsed.traefik_router_name startsWith "terminal-skills-api-" ||
           evt.Parsed.traefik_router_name startsWith "terminal-tmux-api-") &&
          (evt.Unmarshaled.traefik?.OriginStatus ?? 0) != 0
    ---
    name: viktor/homepage-api-whitelist
    description: "Homepage dashboard's own API calls burst on every page load"
    # Opening home.viktorbarzin.me fires one /api/kubernetes/status/<ns>/<app>
    # call per tile plus the /api/services/proxy widget calls, all in parallel.
    # On 2026-10-13 at 22:09:44 UTC that was about 50 non-static requests
    # within 3 s from Viktor's London IPv6 (2a01:4b00:ab23:1200::/56): around
    # 25 status lookups answered 404 (tiles whose app has no matching
    # workload) and the default Traefik rate limit answered 6 with 429. That
    # tripped http-crawl-non_statics, http-probing and http-429-abuse together
    # and banned the address from every host for 4h.
    #
    # Every path under /api/ on this router is Homepage's own read-only API,
    # reached only after Anubis's proof-of-work (an unsolved client gets the
    # 200 challenge page instead). The rate limit still applies; this only
    # stops those responses from counting toward a ban. The router name is the
    # one in the live access log (homepage-homepage-home-viktorbarzin-me@kubernetes).
    whitelist:
      reason: "Homepage's per-tile API burst on page load is normal, not crawling or probing"
      expression:
        - >
          evt.Parsed.traefik_router_name startsWith "homepage-homepage-home-viktorbarzin-me" &&
          evt.Parsed.request startsWith "/api/"
    ---
    name: viktor/actualbudget-app-files-whitelist
    description: "Actual Budget downloads its own SQL migrations on every cold start"
    # A browser without a cached copy of Actual (logged out, new device,
    # cleared storage) fetches /data/default-db.sqlite and about 60
    # /data/migrations/*.sql|js files in a few seconds. Every .sql path matches
    # crowdsecurity/http-sensitive-files (capacity 4, no status filter), and
    # the burst also fills http-crawl-non_statics. On 2026-10-26 at 11:59 UTC
    # that banned Viktor's phone (148.252.141.221, Vodafone UK) for 4h from
    # opening budget-viktor while logged out, confirmed with cscli explain on
    # the real line.
    #
    # Scoped to responses the backend actually served (200, or 304 from
    # cache), so a request for a migration file that does not exist still
    # scores. Failed logins are covered by viktor/actualbudget-login-bf above.
    # Router names are actualbudget-budget-<viktor|anca>-...@kubernetes in the
    # live access log.
    whitelist:
      reason: "Actual Budget's bundled migration files, served by the app itself"
      expression:
        - >
          evt.Parsed.traefik_router_name startsWith "actualbudget-budget-" &&
          (evt.Parsed.request startsWith "/data/migrations/" ||
           evt.Parsed.request == "/data/default-db.sqlite") &&
          int(evt.Unmarshaled.traefik?.OriginStatus ?? 0) in [200, 304]
    ---
    name: viktor/music-assistant-imageproxy-whitelist
    description: "Music Assistant loads one album cover per tile through /imageproxy/"
    # Opening a library view in Music Assistant (music-assistant.viktorbarzin.me,
    # proxied to ha-sofia:8095) asks for every visible cover through
    # /imageproxy/<hash>. On 2026-11-22 at 22:05 UTC that was 46 requests in
    # 21 s from Viktor's London IPv6, all answered 200, which tripped
    # http-crawl-non_statics and banned the address and its /64 for 4h.
    #
    # Scoped to covers the backend actually served (200, or 304 from cache),
    # so a request for a path that does not exist still scores. The
    # ha-sofia-rate-limit middleware still applies. The router name is the one
    # in the live access log
    # (reverse-proxy-music-assistant-music-assistant-viktorbarzin-me@kubernetes).
    whitelist:
      reason: "Music Assistant's per-tile album covers, served by the app itself"
      expression:
        - >
          evt.Parsed.traefik_router_name startsWith "reverse-proxy-music-assistant-" &&
          evt.Parsed.request startsWith "/imageproxy/" &&
          int(evt.Unmarshaled.traefik?.OriginStatus ?? 0) in [200, 304]
    ---
    name: viktor/bouncer-refusals-whitelist
    description: "Don't score the 403s our own Traefik bouncer returns"
    # A request the bouncer refuses is logged by Traefik like any other 403,
    # with OriginStatus 0 because it never reached a backend. Scoring those
    # meant a banned client's retries re-fired http-probing and http-403-abuse
    # every ~30 minutes, each firing adding a fresh 4h decision, so a false
    # positive never expired while the client kept retrying. On 2026-09-27
    # that stacked 24 decisions on Viktor's own IP over five hours, from
    # Calendar, Nextcloud and Bitwarden retrying in the background.
    #
    # What else returns a 403 without a backend, measured over 24h the same
    # day: 33,286 such 403s against 32,999 bouncer blocks, and the per-router
    # difference was ~290 on paperless-mcp, all from an in-cluster 10.10.x
    # address the trusted-ips whitelist already exempts. So this exempts the
    # bouncer's refusals and nothing else today. An attacker loses nothing
    # either: while banned there is nothing left to judge, and once the
    # decision expires, real backend responses are scored again.
    #
    # OriginStatus is only in evt.Unmarshaled.traefik (the JSON node of
    # crowdsecurity/traefik-logs keeps the raw map there; it is not copied
    # into evt.Parsed), verified with `cscli explain` on a live block line.
    # The ?. keeps a line without that map from erroring.
    whitelist:
      reason: "403 returned by the crowdsec bouncer itself (no backend), not client behaviour"
      expression:
        - >
          evt.Parsed.status == '403' &&
          evt.Unmarshaled.traefik?.OriginStatus == 0
    ---
    name: viktor/auth-fallback-no-credentials
    description: "Don't score the sign-in proxy's outage 401s to requests without a password"
    # When the Authentik outpost fails, the auth-proxy nginx (stacks/traefik,
    # @fallback_auth) answers every forward-auth request with a 401 Emergency
    # Access challenge, marked X-Auth-Fallback: true. A healthy Authentik never
    # answers 401 (it redirects), so these 401s come from the outage, not from
    # the client: an open tab or app polling a signed-in host. Scored, they
    # banned the home address twice, on 2026-12-27 (Terminal, 79 fallback
    # 401s) and 2027-01-01 (26), through LePresidente/http-generic-401-bf; any
    # other client polling through an outage would be banned the same way.
    #
    # Only requests that sent no password are exempt
    # (X-Auth-Fallback-Credentials: none, set by nginx from the Authorization
    # header). A wrong Emergency Access password (sent) is still scored, by
    # viktor/auth-fallback-bf. 401s an app returns itself have OriginStatus
    # set and no marker, so they are untouched, as are OwnTracks' Traefik
    # basic-auth 401s. The downstream_* keys are in evt.Unmarshaled.traefik
    # only (Traefik's accessLog.fields.headers keeps them, stacks/traefik).
    whitelist:
      reason: "sign-in proxy outage 401 to a request without a password, not client behaviour"
      expression:
        - >
          evt.Parsed.status == '401' &&
          evt.Unmarshaled.traefik?.OriginStatus == 0 &&
          evt.Unmarshaled.traefik?.["downstream_X-Auth-Fallback"] == 'true' &&
          evt.Unmarshaled.traefik?.["downstream_X-Auth-Fallback-Credentials"] == 'none'
  YAML
}

# The home address is never banned (Viktor, 2027-01-01), and detection still
# runs on its traffic. It replaces the 2026-11-19 decision (V8 follow-up), under
# which probing and attack scenarios could ban it and only the crawl and
# rate-limit scenarios logged only. Bans on it locked the household out:
# 2026-12-23 a Thunderbird calendar sync (appsec-native, infra#321) and
# 2026-12-27 a Terminal tab retrying through a sign-in outage
# (LePresidente/http-generic-401-bf). Since 2027-01-01 a repeat ban lasts 48h.
#
# Cloud's Project pods leave through the home WAN, so a Project App's request
# to a homelab host through Cloudflare carries the same address, and this
# exemption covers Project Apps too. Viktor's reason: assume nothing malicious
# runs on Cloud. AppSec still refuses each attack request (in-band blocks
# ignore whitelists). As a backstop, lapi-reconcile.sh (crowdsec-reconciler)
# deletes every automatic ban that holds the address every 5 minutes:
# blocklists, and our own from an agent without these files (OPNsense's).
#
# Mechanism: POSTOVERFLOW whitelists (docs.crowdsec.net, "Postoverflow
# whitelists"), mounted on every agent that runs our scenarios: the pod-log
# agent (agent.tf), the AppSec pods (values.yaml) and the journals agent
# (journals.tf). They run after a bucket overflows and before the agent sends
# the alert, so the agent logs "Ban for <source> whitelisted, reason [...]"
# and sends nothing: no alert, no decision, and no signal about the household
# to the Central API. That log line is how to see what the household and
# Project Apps trip.
#
# WHY NOT A LAPI PROFILE OR THE LAPI ALLOWLIST. A LAPI profile with no
# decision, or a simulated one, still stores the alert AND sends it to the
# Central API as a signal: CreateAlert in pkg/apiserver/controllers/v1/alerts.go
# (v1.8.1) pushes every saved alert, and shouldShareAlert in apic.go skips
# only alerts the agent marked simulated, which a profile cannot set. That
# would report the household to the community blocklist as an attacker. The
# LAPI allowlist drops the alert too and also skips AppSec entirely.
#
# Range-scoped scenarios (distributed-crawl-range) have the registered prefix
# as their source, and a ban on a prefix that contains the home address bans
# the household too, so the expression matches any prefix that holds it.
#
# Two files. The agent stops processing an overflow at the first postoverflow
# stage where no node succeeds, and the hub's only s00-enrich node,
# crowdsecurity/rdns, accepts Ip-scoped overflows only, so a Range overflow
# never reaches s01-whitelist (tested on v1.8.1, 2026-11-20).
#   - s00-enrich: filter = the whole match, any scope. It succeeds only for a
#     matching overflow, so every other overflow passes s00-enrich exactly as
#     before. It does not depend on rdns.
#   - s01-whitelist: the same match. It catches an Ip overflow when rdns ran
#     first in s00-enrich and moved it on (node order inside a stage).
#
# If the expression fails to run, CrowdSec treats the overflow as not
# whitelisted and bans, so var.public_ip is validated as an IPv4.
locals {
  home_never_ban_match     = "any(evt.Overflow.GetSources(), {# == \"${var.public_ip}\" || IpInRange(\"${var.public_ip}\", #)})"
  home_never_ban_whitelist = <<-YAML
    whitelist:
      reason: "home address, never banned (decision 2027-01-01)"
      expression:
        - '${local.home_never_ban_match}'
  YAML
  # postoverflows/s00-enrich
  crowdsec_home_never_ban_s00_yaml = <<-YAML
    name: viktor/home-never-ban-s00
    description: "The home address is never banned; its overflows are logged only"
    filter: '${local.home_never_ban_match}'
    ${chomp(local.home_never_ban_whitelist)}
  YAML
  # postoverflows/s01-whitelist
  crowdsec_home_never_ban_s01_yaml = <<-YAML
    name: viktor/home-never-ban
    description: "The home address is never banned; its overflows are logged only"
    ${chomp(local.home_never_ban_whitelist)}
  YAML
  # Rolls every pod that mounts these files: subPath mounts never hot-update.
  crowdsec_whitelists_checksum = sha256(join("", [local.crowdsec_whitelist_yaml, local.crowdsec_home_never_ban_s00_yaml, local.crowdsec_home_never_ban_s01_yaml, local.crowdsec_appsec_probing_yaml]))
}

# Which core-rule-set blocks can ban an address (Viktor, 2027-01-02: normal
# browsing must never trigger a ban). It replaces the hub's
# crowdsecurity/appsec-native, which banned after more than 3 CRS blocks of
# ANY kind in 30s and is switched off in values.yaml (DISABLE_SCENARIOS).
#
# A count cannot tell people from scanners: in the week to 2027-01-02 a
# typical scanner sent 6-7 blocked requests, while real people sent 4
# (Nextcloud icons), 9 (Home Assistant webhooks from a phone), 11 (wardrobe)
# and 15 (a Thunderbird sync, 2026-12-23). What they match tells them apart.
# 72 of appsec-native's 73 bans that week came from rule families 930 (file
# access such as /.env and /.git/config, path traversal) and 913 (scanner
# tools). Every ban of a real person on record came from other families:
# 932 (shell words like "gzip" in a Nextcloud icon query), 941 (HTML in
# session replay and shop text), 942 (SQL-like GlitchTip queries) and 920
# (WebDAV headers, Cloud's YAML uploads).
#
# So only blocks that matched a 913 or 930 rule fill this bucket. Other CRS
# blocks still refuse the request; they no longer ban. The timing is the hub
# scenario's. rule_ids is evt.Appsec.GetRuleIDs() printed as "[id id ...]"
# (parser crowdsecurity/appsec-logs).
locals {
  crowdsec_appsec_probing_yaml = <<-YAML
    type: leaky
    format: 3.0
    name: viktor/appsec-probing
    description: "Core-rule-set blocks for file probing or scanner tools"
    filter: >-
      evt.Meta.log_type == 'appsec-block' &&
      evt.Meta.rule_name startsWith 'native_rule' &&
      any(split(trim(evt.Meta.rule_ids, "[]"), " "), {# matches "^9(13|30)[0-9]{3}$"})
    leakspeed: "30s"
    capacity: 3
    groupby: evt.Meta.source_ip
    blackhole: 1m
    labels:
      service: http
      confidence: 1
      spoofable: 0
      classification:
        - attack.T1190
      label: "Blocked by CrowdSec AppSec for probing"
      behavior: "http:scan"
      remediation: true
  YAML
}

resource "kubernetes_config_map" "crowdsec_whitelist" {
  metadata {
    name      = "crowdsec-whitelist"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
    labels = {
      "app.kubernetes.io/name" = "crowdsec"
    }
  }

  data = {
    "whitelist.yaml"          = local.crowdsec_whitelist_yaml
    "home-never-ban-s00.yaml" = local.crowdsec_home_never_ban_s00_yaml
    "home-never-ban.yaml"     = local.crowdsec_home_never_ban_s01_yaml
    "appsec-probing.yaml"     = local.crowdsec_appsec_probing_yaml
  }
}


resource "helm_release" "crowdsec" {
  namespace        = kubernetes_namespace.crowdsec.metadata[0].name
  create_namespace = true
  name             = "crowdsec"
  atomic           = true
  cleanup_on_fail  = true
  version          = "0.24.3"

  repository = "oci://ghcr.io/crowdsecurity/helm-charts"
  chart      = "crowdsec"

  values        = [templatefile("${path.module}/values.yaml", { mysql_host = var.mysql_host, postgresql_host = var.postgresql_host, whitelist_checksum = local.crowdsec_whitelists_checksum, priority_class_name = var.restart_group.class })]
  timeout       = 1200
  wait          = true
  wait_for_jobs = true

  # The LAPI env reads the Secret crowdsec-lapi-env (secrets.tf).
  depends_on = [kubernetes_manifest.external_secret]
}

# Keeps one of the two AppSec pods up through node drains. The chart has no
# PDB template for AppSec. The Traefik bouncer fails open when AppSec is down,
# so this protects inspection coverage, not availability.
resource "kubernetes_pod_disruption_budget_v1" "crowdsec_appsec" {
  metadata {
    name      = "crowdsec-appsec"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
  }
  spec {
    min_available = "1"
    selector {
      match_labels = {
        "k8s-app" = "crowdsec"
        type      = "appsec"
      }
    }
  }
}

# The core-rule-set AppSec listener (:7423). The chart's crowdsec-appsec-service
# only exposes the default listener (:7422), so the second one gets its own
# Service; the Traefik bouncer's appsecCrsUrl points here.
resource "kubernetes_service" "crowdsec_appsec_crs" {
  metadata {
    name      = "crowdsec-appsec-crs"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
    labels = {
      app = "crowdsec-appsec-crs"
    }
  }
  spec {
    selector = {
      "k8s-app" = "crowdsec"
      type      = "appsec"
    }
    port {
      name        = "appsec-crs"
      port        = 7423
      target_port = 7423
    }
  }
}

# LAPI for OPNsense's CrowdSec agent (ADR-0038), machine opnsense-edge. Its
# firewall bouncer pulled from here until 2026-12-15; the Sofia Flint now
# enforces bans from the ban mirror (blocklist_mirrors.tf, ADR-0048).
# Only the two firewall addresses may connect: 10.0.20.1 (production) and
# 10.0.20.2 (staging until cutover).
resource "kubernetes_service" "crowdsec_lapi_edge" {
  metadata {
    name      = "crowdsec-lapi-edge"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
    labels = {
      app = "crowdsec-lapi-edge"
    }
    annotations = {
      "metallb.io/loadBalancerIPs" = "10.0.20.210"
    }
  }
  spec {
    type                        = "LoadBalancer"
    load_balancer_source_ranges = ["10.0.20.1/32"]
    selector = {
      "k8s-app" = "crowdsec"
      type      = "lapi"
    }
    port {
      name        = "lapi"
      port        = 8080
      target_port = 8080
      protocol    = "TCP"
    }
  }
  lifecycle {
    ignore_changes = [metadata[0].annotations["metallb.io/ip-allocated-from-pool"]]
  }
}

# Deployment for my custom dashboard that helps me unblock myself when I blocklist myself
resource "kubernetes_deployment" "crowdsec-web" {
  metadata {
    name      = "crowdsec-web"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
    labels = {
      app                             = "crowdsec_web"
      "kubernetes.io/cluster-service" = "true"
      tier                            = var.tier
      # Scale-to-zero (ADR-0022): parked when idle, woken by the first
      # request through the ingress, after Authentik.
      "sablier.enable"      = "true"
      "sablier.group"       = "crowdsec-web"
      "sablier.ready-after" = "5s"
    }
  }
  spec {
    replicas = 0
    strategy {
      type = "RollingUpdate"
    }
    selector {
      match_labels = {
        app = "crowdsec_web"
      }
    }
    template {
      metadata {
        labels = {
          app                             = "crowdsec_web"
          "kubernetes.io/cluster-service" = "true"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        container {
          name = "crowdsec-web"
          # Own image (ADR-0002): viktor/crowdsec_web builds on GitHub Actions,
          # pushes ghcr.io/viktorbarzin/crowdsec_web:<X.Y.Z>, and its Woodpecker
          # deploy (repo 444) sets this tag (CI_SETS_IMAGE below). Until
          # 2026-10-19 this ran a hand-built Docker Hub :latest from 2025-10.
          image = "ghcr.io/viktorbarzin/crowdsec_web:bc1d69cf"
          env {
            name  = "CS_API_URL"
            value = "http://crowdsec-service.crowdsec.svc.cluster.local:8080/v1"
          }
          env {
            name = "CS_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.external_secret["crowdsec-web"].manifest.metadata.name
                key  = "CS_API_KEY"
              }
            }
          }
          env {
            name = "CS_MACHINE_ID"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.external_secret["crowdsec-web"].manifest.metadata.name
                key  = "CS_MACHINE_ID"
              }
            }
          }
          env {
            name = "CS_MACHINE_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.external_secret["crowdsec-web"].manifest.metadata.name
                key  = "CS_MACHINE_PASSWORD"
              }
            }
          }
          port {
            name           = "http"
            container_port = 8000
            protocol       = "TCP"
          }
          # /openapi.json is FastAPI's built-in schema: no login and no CrowdSec API call ("/" lists every decision).
          readiness_probe {
            http_get {
              path = "/openapi.json"
              port = 8000
            }
            initial_delay_seconds = 5
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
          resources {
            requests = {
              cpu    = "15m"
              memory = "128Mi"
            }
            limits = {
              memory = "128Mi"
            }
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
      spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: first-party image, deployed by its own CI
      spec[0].replicas,                               # SABLIER_MANAGED_REPLICAS — sablier scales 0<->1 (ADR-0022)
    ]
  }
}

resource "kubernetes_service" "crowdsec-web" {
  metadata {
    name      = "crowdsec-web"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
    labels = {
      "app" = "crowdsec_web"
    }
  }

  spec {
    selector = {
      app = "crowdsec_web"
    }
    port {
      port        = "80"
      target_port = "8000"
    }
  }
}
module "ingress" {
  source    = "../../../../modules/kubernetes/ingress_factory"
  dns_type  = "proxied"
  namespace = kubernetes_namespace.crowdsec.metadata[0].name
  name      = "crowdsec-web"
  # Pin service_name explicitly (== name, so routing is unchanged) so
  # ingress_factory's real-ip auto-attach — startswith(var.service_name,
  # "anubis-") at ingress_factory/main.tf — doesn't hit the module's null
  # default and abort the whole crowdsec apply. Kept local to this stack; the
  # shared-module null-guard is a broader regression left to the in-flight
  # ingress_factory work (fixing it there forces a full-platform re-apply).
  service_name = "crowdsec-web"
  auth         = "required"
  # Scale-to-zero (ADR-0022): loading page on a cold hit, 3h idle park.
  sablier = {
    group = "crowdsec-web"
  }
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/description" = "CrowdSec decisions and alerts UI"
    "gethomepage.dev/icon"        = "crowdsec.png"
  }
}

# Static, reviewable blocklist: Meta's announced address space.
#
# On 2026-09-02 a Meta crawler swarm walked forgejo's git history — per-commit
# /commits, /src, /blame and /raw, the four most expensive pages the forge
# renders — from hundreds of addresses in AS32934, using spoofed desktop Chrome
# user-agents rather than declaring a bot. It OOMKilled all three traefik pods
# and forgejo itself, taking every ingress down intermittently.
#
# This lives in Terraform rather than as a `cscli decisions add` because ad-hoc
# decisions expire silently and nothing reminds anyone (the 363-day self-ban of
# 2026-08-16 is the counter-example in the other direction). The import step in
# the CronJob below re-applies it daily at 04:00 with a 168h duration, so the
# block renews itself and a deliberate `terraform apply` is what removes it.
#
# ACCEPTED COST, Viktor's decision: no Facebook, Instagram, WhatsApp or
# Messenger link previews for any viktorbarzin.me URL, because those fetches
# originate from this same address space. Outbound is unaffected — our own
# devices reaching Meta still work.
#
# WEBHOOK CARVE-OUT (Viktor, 2026-10-21). Meta's webhook deliveries also come
# from this space, so the list refused every Messenger and WhatsApp Cloud API
# callback. The Traefik bouncer now lets decisions with this list's scenario
# (static-blocklist/meta-asn) through on exactly one webhook route:
# webhook.viktorbarzin.me/fb/webhook. It is
# configured as exemptScenarios/exemptRoutes on the crowdsec Middleware in
# stacks/traefik/modules/traefik/middleware.tf, because the bouncer, not LAPI,
# is where a decision meets a host and path. Every other host and path stays
# banned. Renaming the --reason below silently ends the carve-out.
#
# AS54115 IS DELIBERATELY NOT SWEPT (2026-09-11). It is FACEBOOK-CORP, the
# network Meta employees browse from, and Viktor is one of them. The 2026-09-02
# crawl came from AS32934, and measured on 2026-09-11 all 23 CORP prefixes are
# DISJOINT from every prefix AS32934 and AS63293 announce, so dropping corp from
# the sweep costs exactly nothing against the swarm.
#
# This is the SECOND time corp space has locked him out of his own sites. The
# 2026-09-07 fix removed the IPv6 corp prefix (2620:10d:c090::/44) and
# whitelisted it, but left the generator sweeping AS54115 and left the two IPv4
# halves in the list, so the next time he connected over Meta corp IPv4 he was
# blocked zone-wide again: 129 refusals in 24 h across seven hosts, worst on
# terminal (56), then ha-london (23), ha-sofia (20), f1 (12), every one a 403
# with no backend reached. Removing the ASN from the SWEEP is what prevents a
# third occurrence, because a regeneration would otherwise put them straight
# back.
#
# Regenerate (748 announced prefixes collapse to 115 aggregates as of
# 2026-09-19; was 746 -> 114 on 2026-09-11, the delta being 163.77.160.0/20):
#   for as in AS32934 AS63293; do
#     curl -s "https://stat.ripe.net/data/announced-prefixes/data.json?resource=$as" \
#       | jq -r '.data.prefixes[].prefix'
#   done | sort -u | python3 -c 'import sys,ipaddress as i; \
#       n=[i.ip_network(l.strip()) for l in sys.stdin if l.strip()]; \
#       print("\n".join(str(x) for x in list(i.collapse_addresses([a for a in n if a.version==4])) \
#                                      + list(i.collapse_addresses([a for a in n if a.version==6]))))'
resource "kubernetes_config_map" "crowdsec_static_blocklist" {
  metadata {
    name      = "crowdsec-static-blocklist"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
    labels = {
      "app.kubernetes.io/name" = "crowdsec"
    }
  }

  data = {
    # One CIDR per line — cscli decisions import --format values.
    "meta-asn.txt" = <<-LIST
      31.13.24.0/21
      31.13.64.0/18
      45.64.40.0/22
      57.141.0.0/24
      57.141.2.0/23
      57.141.4.0/23
      57.141.6.0/24
      57.141.8.0/24
      57.141.10.0/24
      57.141.12.0/23
      57.141.14.0/24
      57.141.16.0/22
      57.141.20.0/24
      57.141.22.0/24
      57.141.24.0/24
      57.144.0.0/14
      66.220.144.0/20
      69.63.176.0/20
      69.171.224.0/19
      74.119.76.0/22
      102.132.96.0/20
      102.132.112.0/24
      102.132.115.0/24
      102.132.116.0/23
      102.132.119.0/24
      102.132.120.0/23
      102.132.123.0/24
      102.132.125.0/24
      102.132.126.0/24
      102.221.188.0/22
      103.4.96.0/22
      129.134.0.0/17
      129.134.130.0/24
      129.134.132.0/24
      129.134.135.0/24
      129.134.136.0/22
      129.134.140.0/24
      129.134.143.0/24
      129.134.144.0/24
      129.134.148.0/23
      129.134.150.0/24
      129.134.154.0/23
      129.134.156.0/22
      129.134.160.0/22
      129.134.164.0/23
      129.134.168.0/21
      129.134.176.0/20
      129.134.194.0/23
      129.134.196.0/23
      157.240.0.0/17
      157.240.128.0/23
      157.240.131.0/24
      157.240.132.0/24
      157.240.134.0/24
      157.240.136.0/23
      157.240.139.0/24
      157.240.140.0/24
      157.240.156.0/22
      157.240.169.0/24
      157.240.170.0/24
      157.240.175.0/24
      157.240.177.0/24
      157.240.179.0/24
      157.240.181.0/24
      157.240.182.0/23
      157.240.184.0/21
      157.240.192.0/18
      163.70.128.0/17
      163.77.160.0/20
      163.77.132.0/23
      163.77.136.0/23
      173.252.64.0/18
      179.60.192.0/22
      185.60.216.0/22
      185.89.216.0/22
      204.15.20.0/22
      2620:0:1c00::/40
      2a03:2880::/32
      2a03:2887:ff00::/48
      2a03:2887:ff02::/47
      2a03:2887:ff04::/46
      2a03:2887:ff09::/48
      2a03:2887:ff0a::/48
      2a03:2887:ff1b::/48
      2a03:2887:ff1e::/48
      2a03:2887:ff20::/48
      2a03:2887:ff22::/47
      2a03:2887:ff27::/48
      2a03:2887:ff28::/46
      2a03:2887:ff2e::/47
      2a03:2887:ff30::/48
      2a03:2887:ff33::/48
      2a03:2887:ff37::/48
      2a03:2887:ff38::/46
      2a03:2887:ff3e::/47
      2a03:2887:ff40::/46
      2a03:2887:ff44::/47
      2a03:2887:ff48::/46
      2a03:2887:ff4d::/48
      2a03:2887:ff4e::/47
      2a03:2887:ff50::/45
      2a03:2887:ff58::/47
      2a03:2887:ff5a::/48
      2a03:2887:ff5f::/48
      2a03:2887:ff60::/48
      2a03:2887:ff62::/47
      2a03:2887:ff64::/46
      2a03:2887:ff68::/46
      2a03:2887:ff6f::/48
      2a03:2887:ff70::/46
      2c0f:ef78:3::/48
      2c0f:ef78:5::/48
      2c0f:ef78:9::/48
      2c0f:ef78:c::/47
      2c0f:ef78:10::/47
    LIST

    # Static, reviewable blocklist: two IPv6 proxy-lease ASNs.
    #
    # On 2026-09-09 at 07:58Z a crawler walked forgejo's issue and pull-request
    # filter space — /viktor/infra/issues? and /pulls? with every combination of
    # labels, assignee, milestone, poster, project and state, which Forgejo
    # renders as a fresh DB query each time. 19,450 requests in 16 minutes
    # against a 48 req/min baseline.
    #
    # It was built to defeat per-IP detection: 1,993 distinct source addresses in
    # 2,000 sampled requests (one request per address), and eight spoofed desktop
    # Chrome/Edge user-agents rotated evenly. Every address traced to AS214483
    # (Rapidseedbox) or AS62610, both of which lease IPv6 space to rotating-proxy
    # operators. No rate-limit scenario can fire on a single request per address,
    # which is the same conclusion the 2026-09-02 Meta swarm reached and the
    # reason that block is also an ASN list rather than a scenario.
    #
    # Safe to block at ASN granularity: neither ASN served a single request to
    # any viktorbarzin.me host in the 7 days before the crawl (checked in Loki
    # across all eight /29s that appeared).
    #
    # ACCEPTED COST, Viktor's decision 2026-09-09: anyone reaching us from a
    # Rapidseedbox VPS or an AS62610 lease is refused on every host, not just
    # forgejo, because the firewall bouncer drops in-kernel. Outbound is
    # unaffected.
    #
    # Regenerate (754 announced prefixes collapse to 556 aggregates):
    #   for as in AS214483 AS62610; do
    #     curl -s "https://stat.ripe.net/data/announced-prefixes/data.json?resource=$as" \
    #       | jq -r '.data.prefixes[].prefix'
    #   done | sort -u | python3 -c 'import sys,ipaddress as i; \
    #       n=[i.ip_network(l.strip()) for l in sys.stdin if l.strip()]; \
    #       print("\n".join(str(x) for x in list(i.collapse_addresses([a for a in n if a.version==4])) \
    #                                      + list(i.collapse_addresses([a for a in n if a.version==6]))))'
    "proxy-asn.txt" = <<-LIST
      23.91.105.0/24
      23.136.164.0/24
      23.136.188.0/24
      23.137.204.0/24
      23.137.220.0/24
      23.137.228.0/24
      23.138.252.0/24
      23.139.108.0/24
      23.139.124.0/24
      23.139.148.0/24
      23.139.172.0/24
      23.139.188.0/24
      23.142.52.0/24
      23.142.188.0/24
      23.146.44.0/24
      23.147.36.0/24
      23.147.44.0/24
      23.148.244.0/24
      23.149.116.0/24
      23.149.140.0/24
      23.149.148.0/24
      23.149.156.0/24
      23.149.180.0/24
      23.149.204.0/24
      23.149.212.0/24
      23.149.244.0/24
      23.150.28.0/24
      23.150.36.0/24
      23.150.44.0/24
      23.150.52.0/24
      23.150.76.0/24
      23.150.100.0/24
      23.150.108.0/24
      23.150.116.0/24
      23.150.140.0/24
      23.150.148.0/24
      23.150.156.0/24
      23.150.188.0/24
      23.150.196.0/24
      23.150.212.0/24
      23.150.220.0/24
      23.150.236.0/24
      23.151.4.0/24
      23.151.12.0/24
      23.151.28.0/24
      23.152.52.0/24
      23.153.100.0/24
      23.153.124.0/24
      23.153.140.0/24
      23.169.0.0/24
      23.174.200.0/24
      23.185.16.0/24
      23.251.33.0/24
      23.251.36.0/22
      23.251.40.0/23
      23.251.43.0/24
      23.251.44.0/24
      23.251.47.0/24
      23.251.48.0/22
      23.251.52.0/24
      23.251.55.0/24
      23.251.56.0/22
      23.251.60.0/23
      23.251.62.0/24
      31.56.80.0/24
      31.56.217.0/24
      31.56.238.0/24
      31.57.213.0/24
      31.58.212.0/24
      38.67.19.0/24
      38.93.200.0/21
      38.179.80.0/21
      38.248.192.0/20
      38.248.208.0/21
      38.248.216.0/22
      38.248.220.0/23
      38.248.224.0/19
      43.224.150.0/24
      43.230.8.0/23
      43.252.210.0/24
      43.255.116.0/23
      45.12.185.0/24
      45.121.212.0/23
      45.121.214.0/24
      45.158.11.0/24
      46.202.101.0/24
      46.202.118.0/24
      46.202.124.0/24
      46.203.18.0/24
      46.203.31.0/24
      46.203.78.0/24
      46.203.155.0/24
      46.236.204.0/23
      46.236.206.0/24
      51.146.32.0/22
      51.194.251.0/24
      64.145.13.0/24
      64.204.8.0/24
      64.204.39.0/24
      64.204.133.0/24
      64.204.140.0/24
      64.204.162.0/24
      64.204.165.0/24
      64.204.172.0/24
      64.204.236.0/24
      64.205.176.0/22
      64.205.180.0/24
      64.205.182.0/24
      64.205.200.0/23
      64.205.203.0/24
      64.205.204.0/23
      64.205.206.0/24
      66.80.1.0/24
      66.92.5.0/24
      66.92.9.0/24
      66.92.10.0/24
      66.92.13.0/24
      66.92.17.0/24
      66.92.19.0/24
      66.93.8.0/24
      66.93.15.0/24
      66.93.29.0/24
      66.93.31.0/24
      66.93.33.0/24
      66.93.34.0/24
      66.93.40.0/24
      66.93.42.0/24
      66.93.44.0/24
      66.93.53.0/24
      66.93.57.0/24
      66.93.59.0/24
      66.93.74.0/24
      66.93.81.0/24
      66.93.128.0/24
      66.93.130.0/24
      66.93.132.0/24
      66.93.151.0/24
      66.93.154.0/24
      66.93.169.0/24
      66.93.173.0/24
      66.93.176.0/24
      66.93.179.0/24
      66.93.248.0/24
      66.253.10.0/23
      66.253.13.0/24
      66.253.14.0/24
      66.253.38.0/24
      66.253.45.0/24
      66.253.47.0/24
      68.166.215.0/24
      68.166.219.0/24
      68.166.228.0/24
      68.166.232.0/24
      68.166.240.0/24
      69.17.8.0/24
      69.33.216.0/24
      69.33.224.0/24
      69.165.69.0/24
      69.165.76.0/24
      74.2.221.0/24
      74.2.222.0/24
      82.21.112.0/24
      82.22.119.0/24
      82.22.166.0/24
      82.23.191.0/24
      82.24.70.0/24
      82.26.78.0/23
      82.29.64.0/24
      82.47.141.0/24
      82.47.143.0/24
      82.47.194.0/24
      82.109.151.0/24
      82.153.218.0/24
      83.147.41.0/24
      83.147.43.0/24
      83.147.44.0/22
      84.75.1.0/24
      84.75.179.0/24
      84.75.222.0/24
      87.83.47.0/24
      87.84.64.0/24
      89.116.10.0/24
      89.213.50.0/24
      89.213.224.0/24
      91.124.24.0/24
      91.124.94.0/23
      92.112.230.0/24
      95.134.63.0/24
      95.134.119.0/24
      95.134.240.0/20
      95.135.182.0/24
      95.135.192.0/24
      95.135.233.0/24
      95.155.172.0/23
      95.155.174.0/24
      98.96.221.0/24
      98.96.225.0/24
      98.96.232.0/23
      98.96.240.0/24
      98.96.248.0/23
      98.96.250.0/24
      98.98.23.0/24
      98.98.69.0/24
      98.98.74.0/24
      98.98.134.0/24
      101.47.94.0/24
      103.49.60.0/24
      103.49.62.0/23
      103.62.52.0/24
      103.62.54.0/24
      103.103.246.0/23
      103.215.127.0/24
      103.225.197.0/24
      103.225.198.0/24
      103.235.19.0/24
      103.237.101.0/24
      103.237.102.0/23
      103.239.103.0/24
      104.140.120.0/24
      104.166.83.0/24
      104.218.167.0/24
      104.254.194.0/24
      107.151.141.0/24
      107.151.153.0/24
      107.151.174.0/24
      107.151.192.0/23
      107.151.195.0/24
      107.151.196.0/22
      107.151.200.0/21
      107.151.208.0/22
      107.151.213.0/24
      107.151.214.0/23
      107.151.216.0/21
      107.151.234.0/24
      107.151.238.0/23
      107.151.240.0/22
      107.151.248.0/21
      109.65.235.0/24
      109.66.76.0/24
      109.66.78.0/24
      109.66.80.0/24
      109.66.94.0/24
      109.66.106.0/24
      109.66.131.0/24
      109.66.160.0/24
      109.66.164.0/24
      109.66.192.0/24
      118.26.60.0/22
      128.1.12.0/24
      128.1.24.0/24
      128.1.28.0/24
      128.1.120.0/23
      128.1.123.0/24
      128.1.147.0/24
      128.1.152.0/23
      128.1.162.0/24
      128.1.180.0/24
      128.1.195.0/24
      128.1.222.0/24
      128.1.237.0/24
      128.1.250.0/24
      128.14.24.0/24
      128.14.30.0/24
      128.14.37.0/24
      128.14.50.0/24
      128.14.61.0/24
      128.14.68.0/22
      128.14.79.0/24
      128.14.82.0/24
      128.14.127.0/24
      128.14.133.0/24
      128.14.134.0/23
      128.14.136.0/23
      128.14.142.0/24
      128.14.145.0/24
      128.14.146.0/23
      129.227.139.0/24
      134.202.225.0/24
      143.14.81.0/24
      143.14.140.0/24
      143.20.65.0/24
      143.20.72.0/24
      143.20.74.0/24
      143.20.102.0/24
      143.20.120.0/24
      143.20.200.0/24
      150.107.0.0/24
      150.107.3.0/24
      150.129.40.0/24
      150.129.42.0/24
      151.240.0.0/24
      151.240.5.0/24
      151.240.6.0/24
      151.240.133.0/24
      151.241.1.0/24
      151.241.148.0/24
      151.241.150.0/24
      151.241.157.0/24
      151.241.220.0/24
      151.242.1.0/24
      151.242.12.0/24
      151.242.14.0/24
      151.242.59.0/24
      151.242.77.0/24
      151.242.119.0/24
      151.242.157.0/24
      151.243.21.0/24
      151.243.47.0/24
      151.243.49.0/24
      151.243.51.0/24
      151.243.57.0/24
      151.243.60.0/23
      151.243.88.0/24
      151.243.114.0/24
      151.243.120.0/24
      151.244.105.0/24
      151.244.142.0/24
      151.244.178.0/24
      151.244.236.0/24
      151.245.29.0/24
      151.245.38.0/24
      151.245.48.0/24
      151.245.52.0/24
      151.245.60.0/23
      151.245.63.0/24
      151.245.65.0/24
      151.245.102.0/24
      151.245.109.0/24
      151.245.120.0/24
      151.245.138.0/24
      151.245.141.0/24
      151.245.148.0/24
      151.245.162.0/24
      151.245.170.0/24
      151.245.226.0/24
      151.245.241.0/24
      151.246.179.0/24
      151.246.180.0/24
      151.246.222.0/24
      151.246.248.0/24
      151.247.45.0/24
      151.247.108.0/24
      151.247.137.0/24
      154.16.41.0/24
      154.16.91.0/24
      154.16.96.0/24
      154.16.122.0/24
      154.16.159.0/24
      154.16.177.0/24
      154.16.184.0/24
      154.16.218.0/24
      154.16.220.0/24
      154.16.237.0/24
      154.84.167.0/24
      154.86.116.0/23
      154.208.113.0/24
      155.117.139.0/24
      155.229.87.0/24
      155.229.197.0/24
      156.59.73.0/24
      156.59.123.0/24
      156.59.146.0/24
      156.59.184.0/24
      156.59.223.0/24
      157.119.20.0/24
      162.128.64.0/23
      162.128.66.0/24
      162.128.68.0/22
      162.128.72.0/22
      162.128.76.0/23
      162.128.80.0/21
      162.128.89.0/24
      162.128.90.0/23
      162.128.92.0/22
      162.128.101.0/24
      162.128.113.0/24
      162.128.132.0/24
      162.128.146.0/24
      163.53.244.0/24
      163.53.247.0/24
      165.49.235.0/24
      167.148.40.0/24
      167.148.120.0/23
      167.148.169.0/24
      168.222.74.0/24
      168.222.117.0/24
      169.197.101.0/24
      172.81.127.0/24
      174.140.239.0/24
      174.140.251.0/24
      178.83.15.0/24
      178.83.106.0/24
      178.83.208.0/24
      178.92.228.0/24
      178.93.17.0/24
      178.93.58.0/24
      178.93.193.0/24
      178.93.236.0/24
      178.93.243.0/24
      178.94.195.0/24
      178.94.197.0/24
      178.94.201.0/24
      178.94.204.0/24
      178.94.207.0/24
      178.94.216.0/24
      178.94.228.0/24
      178.94.253.0/24
      178.95.8.0/24
      178.95.84.0/24
      178.95.87.0/24
      178.95.92.0/24
      178.95.97.0/24
      178.95.98.0/23
      178.95.113.0/24
      178.95.193.0/24
      178.95.219.0/24
      178.95.222.0/24
      178.95.226.0/24
      178.95.252.0/24
      178.95.254.0/24
      178.132.196.0/24
      179.61.152.0/24
      179.61.207.0/24
      181.214.220.0/24
      181.214.229.0/24
      181.215.198.0/24
      181.215.238.0/24
      188.220.95.0/24
      188.220.198.0/24
      188.220.249.0/24
      188.221.212.0/24
      188.221.216.0/24
      191.101.175.0/24
      191.101.189.0/24
      191.101.200.0/24
      192.6.35.0/24
      192.6.94.0/24
      193.8.113.0/24
      193.31.113.0/24
      194.231.139.0/24
      194.231.158.0/24
      194.231.208.0/24
      194.231.210.0/24
      198.44.164.0/22
      198.44.168.0/23
      198.44.171.0/24
      198.44.175.0/24
      198.44.188.0/22
      199.190.45.0/24
      204.27.77.0/24
      207.210.111.0/24
      209.101.52.0/24
      212.17.234.0/24
      212.134.16.0/24
      212.134.18.0/23
      212.134.22.0/24
      212.134.24.0/24
      212.134.58.0/23
      212.134.80.0/24
      212.134.83.0/24
      212.134.99.0/24
      212.134.104.0/24
      212.134.110.0/24
      212.134.120.0/24
      212.134.134.0/24
      212.134.136.0/24
      212.134.143.0/24
      212.134.160.0/24
      212.134.171.0/24
      212.134.175.0/24
      212.134.176.0/24
      212.134.181.0/24
      212.134.184.0/23
      212.134.202.0/24
      212.134.219.0/24
      212.134.233.0/24
      212.134.234.0/24
      212.134.237.0/24
      212.134.238.0/24
      212.134.244.0/24
      212.134.246.0/24
      212.134.251.0/24
      212.135.66.0/24
      212.135.98.0/24
      212.135.140.0/23
      212.135.150.0/24
      212.135.158.0/24
      212.135.168.0/24
      212.135.171.0/24
      212.135.204.0/24
      212.135.250.0/24
      216.27.173.0/24
      216.27.174.0/24
      216.115.187.0/24
      216.116.190.0/23
      216.133.144.0/24
      216.133.154.0/23
      216.133.157.0/24
      216.133.158.0/23
      216.231.51.0/24
      216.231.62.0/24
      217.147.168.0/24
      217.216.221.0/24
      217.216.222.0/23
      2400:3280::/32
      2401:a180::/32
      2401:bb80::/32
      2403:58c0::/32
      2602:f4e0::/40
      2602:f524::/40
      2602:f52b::/40
      2602:f54a::/40
      2602:ffe4:c68::/46
      2602:ffe4:c74::/46
      2602:ffe4:c80::/45
      2602:ffe4:c88::/46
      2602:ffe4:c90::/47
      2602:ffe4:c93::/48
      2602:ffe4:c94::/47
      2602:ffe4:c96::/48
      2602:ffe4:c98::/46
      2604:980:e016::/47
      2604:980:e01a::/47
      2604:980:e01c::/46
      2604:980:e020::/45
      2604:980:e028::/47
      2604:980:e02c::/46
      2604:980:e030::/47
      2604:980:e036::/47
      2604:980:e038::/46
      2604:980:e03c::/47
      2604:980:e044::/46
      2604:980:efc0::/42
      2a01:f2c0::/29
      2a09:3940::/29
      2a0b:21c1:600c::/46
      2a0b:21c1:6013::/48
      2a0b:21c1:6014::/46
      2a0b:21c1:6018::/47
      2a0b:21c1:601a::/48
      2a0b:21c1:601e::/47
      2a0b:21c1:6020::/47
      2a0b:21c1:6024::/46
      2a0b:21c1:6032::/47
      2a0c:a580::/29
      2a0e:1c00::/29
      2a10:4a00::/29
      2a10:7b00::/29
      2a11:c40::/29
      2a11:4500::/29
      2a11:7940::/29
      2a12:6180::/29
      2a12:da80::/29
      2a12:f540::/29
      2a13:f40::/29
      2a13:dcc0::/29
    LIST
  }
}

# CronJob to import public blocklists into CrowdSec
# https://github.com/wolffcatskyy/crowdsec-blocklist-import
# Uses kubectl exec to run in an existing CrowdSec agent pod that's already registered
resource "kubernetes_cron_job_v1" "crowdsec_blocklist_import" {
  metadata {
    name      = "crowdsec-blocklist-import"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
    labels = {
      app  = "crowdsec-blocklist-import"
      tier = var.tier
    }
  }

  spec {
    # Run daily at 4 AM
    schedule                      = "0 4 * * *"
    timezone                      = "Europe/London"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3

    job_template {
      metadata {
        labels = {
          app = "crowdsec-blocklist-import"
        }
      }

      spec {
        backoff_limit = 3
        template {
          metadata {
            labels = {
              app = "crowdsec-blocklist-import"
            }
          }

          spec {
            priority_class_name  = var.restart_group.class
            service_account_name = kubernetes_service_account.blocklist_import.metadata[0].name

            volume {
              name = "static-blocklist"
              config_map {
                name = kubernetes_config_map.crowdsec_static_blocklist.metadata[0].name
              }
            }
            restart_policy = "OnFailure"

            container {
              name  = "blocklist-import"
              image = "bitnami/kubectl:latest@sha256:c6149e8b08dd684f5f65ddf3049c70ab6395d0c67c04943ad78ecc786c5ba8b3"

              command = ["/bin/bash", "-c"]

              volume_mount {
                name       = "static-blocklist"
                mount_path = "/static"
                read_only  = true
              }
              args = [
                <<-EOF
                set -e

                echo "Finding CrowdSec agent pod..."
                # Running pods only: a Deployment pod left Completed by a node shutdown
                # still carries the labels, and exec into it fails.
                AGENT_POD=$(kubectl get pods -n crowdsec -l k8s-app=crowdsec,type=agent --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')

                if [ -z "$AGENT_POD" ]; then
                  echo "ERROR: Could not find CrowdSec agent pod"
                  exit 1
                fi

                echo "Using agent pod: $AGENT_POD"

                # ---- our own policy FIRST -------------------------------------
                # Re-applied every run so the 168h decisions never lapse. It runs
                # before the third-party feeds and outside the set +e below,
                # deliberately: on 2026-09-02 the public-list download died with
                # `curl: (35) TLS connect error: ... method not supported` (the
                # image is bitnami/kubectl:latest and moved under us), and with
                # `set -e` that aborted the whole job. Our reviewed blocklist must
                # not be hostage to somebody else's CDN or to an unpinned image.
                # NOT `kubectl cp`. A ConfigMap mount is a directory of
                # symlinks — /static/meta-asn.txt points at ..data/meta-asn.txt —
                # and `kubectl cp` tars the source without following symlinks, so
                # it delivered a dangling link and every run since 2026-09-02
                # died on `unable to open /tmp/meta-asn.txt: no such file or
                # directory`. Shell redirection follows the symlink, so pipe the
                # bytes through exec's stdin instead.
                # Each entry is "<file>|<reason>". Both lists get the identical
                # stage-verify-import treatment, so a second list can never be
                # added with weaker guards than the first.
                for ENTRY in \
                  "meta-asn.txt|static-blocklist/meta-asn (git-history crawler swarm 2026-09-02)" \
                  "proxy-asn.txt|static-blocklist/proxy-asn (rotating-proxy crawl 2026-09-09, AS214483+AS62610)"
                do
                  LIST_FILE="$${ENTRY%%|*}"
                  LIST_REASON="$${ENTRY#*|}"

                  echo "Importing static blocklist ($LIST_FILE)..."
                  EXPECTED=$(grep -cvE '^[[:space:]]*(#|$)' "/static/$LIST_FILE")
                  kubectl exec -i -n crowdsec "$AGENT_POD" -- \
                    sh -c "cat > /tmp/$LIST_FILE" < "/static/$LIST_FILE"

                  # Prove the file arrived before importing. The failure this
                  # guards against was silent for a day: the import errored, the
                  # job went red for what looked like the third-party feeds, and
                  # the 168h decisions quietly kept ticking down.
                  LANDED=$(kubectl exec -n crowdsec "$AGENT_POD" -- \
                    sh -c "grep -cvE '^[[:space:]]*(#|\$)' /tmp/$LIST_FILE 2>/dev/null || echo 0")
                  if [ "$LANDED" != "$EXPECTED" ]; then
                    echo "ERROR: static blocklist did not reach the agent:" \
                         "expected $EXPECTED CIDRs, found $LANDED in /tmp/$LIST_FILE"
                    kubectl exec -n crowdsec "$AGENT_POD" -- rm -f "/tmp/$LIST_FILE" || true
                    exit 1
                  fi
                  echo "Staged $LANDED CIDRs from $LIST_FILE on $AGENT_POD."

                  kubectl exec -n crowdsec "$AGENT_POD" -- cscli decisions import \
                    -i "/tmp/$LIST_FILE" --format values --scope range \
                    --duration 168h --reason "$LIST_REASON"
                  kubectl exec -n crowdsec "$AGENT_POD" -- rm -f "/tmp/$LIST_FILE"
                done

                # ---- third-party feeds, non-fatal -----------------------------
                # A failure here still exits non-zero at the end so the job goes
                # red and is visible, but only AFTER our own policy has landed.
                set +e
                (
                set -e

                # Download the import script
                echo "Downloading blocklist import script..."
                curl -fsSL -o /tmp/import.sh \
                  https://raw.githubusercontent.com/wolffcatskyy/crowdsec-blocklist-import/main/import.sh
                chmod +x /tmp/import.sh

                # Copy script to agent pod and execute
                echo "Copying script to agent pod and executing..."
                kubectl cp /tmp/import.sh crowdsec/$AGENT_POD:/tmp/import.sh

                kubectl exec -n crowdsec "$AGENT_POD" -- /bin/bash -c '
                  set -e

                  # Run with native mode since we are inside the CrowdSec container
                  export MODE=native
                  export DECISION_DURATION=168h
                  export FETCH_TIMEOUT=60
                  export LOG_LEVEL=INFO

                  /tmp/import.sh

                  # Cleanup
                  rm -f /tmp/import.sh
                '
                )
                EXT_RC=$?
                set -e

                if [ "$EXT_RC" -ne 0 ]; then
                  echo "WARNING: public blocklist import failed (exit $EXT_RC)."
                  echo "The static blocklist above WAS applied; only the third-party feeds were skipped."
                  exit "$EXT_RC"
                fi

                echo "Blocklist import completed successfully!"
                EOF
              ]
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

# IPv6 ban widener (2026-11-03). CrowdSec decides per address, and an IPv6
# client normally holds a whole /64, so a ban on one address is sidestepped by
# moving to the next. CrowdSec profiles cannot turn an Ip decision into a
# range (a profile's decision `value` is a fixed string), so this copies every
# local IPv6 ban (origin crowdsec, i.e. our own scenarios; not CAPI or the
# lists) to a ban on its /64 for the time the original has left. Both
# enforcement points act on range decisions: the nftables bouncer on the
# nodes and the Traefik crowdsec plugin. It never widens into our own space
# (the routed /48, the VLAN 10 and tunnel /64s, ULA). Viktor asked for IPv6 to
# get the same protection as IPv4 (where one ban covers one NAT'd household).
# Same mechanism as the blocklist import below: cscli in an agent pod via
# kubectl exec, so it needs no machine credentials of its own.
resource "kubernetes_config_map" "crowdsec_ipv6_ban_widen" {
  metadata {
    name      = "crowdsec-ipv6-ban-widen"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
  }
  data = {
    "ipv6-ban-widen.sh" = file("${path.module}/ipv6-ban-widen.sh")
  }
}

# LAPI-side allowlist and the OPNsense agent's machine (docs/runbooks/opnsense.md).
# The edge firewall's CrowdSec agent sends its alerts here, and a remote
# agent's alerts never pass the cluster agents' parser whitelist
# (crowdsec_whitelist_yaml above), so the LAPI itself must refuse to ban our
# own space. A centralized allowlist ("trusted-infra") does that for every
# agent and also filters our addresses out of the community blocklists. It is
# the parser whitelist's ip/cidr entries plus our IPv6 prefixes, which a
# firewall sees on its own blocked traffic. The crowdsec-reconciler Deployment
# below keeps the LAPI's list equal to this one and registers the agent
# (password in Vault secret/opnsense crowdsec_agent_password).
locals {
  lapi_allowlist = [
    { value = "2620:10d:c090::/44", comment = "Meta corporate egress, Viktor's work VPN (v6)" },
    { value = "163.114.128.0/20", comment = "Meta corporate egress, v4" },
    { value = "199.201.64.0/22", comment = "Meta corporate egress, v4" },
    { value = "10.0.0.0/8", comment = "VLANs, k8s nodes, pods, services, WireGuard" },
    { value = "172.16.0.0/12", comment = "RFC1918" },
    { value = "192.168.0.0/16", comment = "home LAN and the WireGuard site LANs" },
    { value = "100.64.0.0/10", comment = "Headscale tailnet" },
    { value = "2001:470:5a7f::/48", comment = "routed HE /48 (VLAN 20 and services)" },
    { value = "2001:470:6f:43d::/64", comment = "HE /64 on VLAN 10" },
    { value = "2001:470:6e:43d::/64", comment = "HE tunnel link" },
    { value = "fdfe:e989:d3ce::/48", comment = "home ULA" },
    { value = "fd7a:115c:a1e0::/48", comment = "tailnet ULA" },
    # Network IDS phase 3 (docs/plans/2026-11-10-network-ids.md): addresses we
    # depend on, so a Suricata alert on traffic to or from them can never ban
    # them, inbound or as a C2 destination. Ranges as published on 2026-11-10;
    # re-check https://www.cloudflare.com/ips/ and https://api.github.com/meta.
    { value = "216.66.86.122", comment = "HE tunnel server (6in4 endpoint)" },
    { value = "1.1.1.1", comment = "upstream resolver (Cloudflare DoT, OPNsense Unbound)" },
    { value = "1.0.0.1", comment = "upstream resolver (Cloudflare DoT, OPNsense Unbound)" },
    { value = "8.8.8.8", comment = "upstream resolver (Google)" },
    { value = "8.8.4.4", comment = "upstream resolver (Google)" },
    { value = "94.140.14.14", comment = "upstream resolver (AdGuard)" },
    { value = "94.140.15.15", comment = "upstream resolver (AdGuard)" },
    { value = "173.245.48.0/20", comment = "Cloudflare" },
    { value = "103.21.244.0/22", comment = "Cloudflare" },
    { value = "103.22.200.0/22", comment = "Cloudflare" },
    { value = "103.31.4.0/22", comment = "Cloudflare" },
    { value = "141.101.64.0/18", comment = "Cloudflare" },
    { value = "108.162.192.0/18", comment = "Cloudflare" },
    { value = "190.93.240.0/20", comment = "Cloudflare" },
    { value = "188.114.96.0/20", comment = "Cloudflare" },
    { value = "197.234.240.0/22", comment = "Cloudflare" },
    { value = "198.41.128.0/17", comment = "Cloudflare" },
    { value = "162.158.0.0/15", comment = "Cloudflare" },
    { value = "104.16.0.0/13", comment = "Cloudflare" },
    { value = "104.24.0.0/14", comment = "Cloudflare" },
    { value = "172.64.0.0/13", comment = "Cloudflare" },
    { value = "131.0.72.0/22", comment = "Cloudflare" },
    { value = "2400:cb00::/32", comment = "Cloudflare" },
    { value = "2606:4700::/32", comment = "Cloudflare" },
    { value = "2803:f800::/32", comment = "Cloudflare" },
    { value = "2405:b500::/32", comment = "Cloudflare" },
    { value = "2405:8100::/32", comment = "Cloudflare" },
    { value = "2a06:98c0::/29", comment = "Cloudflare" },
    { value = "2c0f:f248::/32", comment = "Cloudflare" },
    # GitHub's own address space (AS36459: web, git, api, ghcr.io and its
    # blob CDN). The Azure-hosted /32s in api.github.com/meta rotate and are left out.
    { value = "140.82.112.0/20", comment = "GitHub and ghcr.io" },
    { value = "143.55.64.0/20", comment = "GitHub and ghcr.io" },
    { value = "185.199.108.0/22", comment = "GitHub and ghcr.io" },
    { value = "192.30.252.0/22", comment = "GitHub and ghcr.io" },
    { value = "2606:50c0::/32", comment = "GitHub and ghcr.io" },
    { value = "2a0a:a440::/29", comment = "GitHub and ghcr.io" },
  ]
  # Our sites with a dynamic public IPv4. The reconciler resolves each name on
  # every run and allowlists the current address. Valchedrym's router forwards
  # its WAN :443 to Sofia's xray REALITY (a second VPN entrypoint) and
  # masquerades, so every internet scan of Valchedrym reaches Suricata with
  # Valchedrym's own address as the source. Without this entry CrowdSec bans
  # the site and that entrypoint, as it did on 2026-11-14.
  lapi_allowlist_dns = [
    { name = "valchedrym.ddns.net", comment = "Valchedrym WAN (dynamic A1 IP, VPN relay to Sofia)" },
  ]
}

resource "kubernetes_config_map" "crowdsec_lapi_reconcile" {
  metadata {
    name      = "crowdsec-lapi-reconcile"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
  }
  data = {
    "lapi-reconcile.sh" = file("${path.module}/lapi-reconcile.sh")
    "allowlist.txt"     = join("", [for e in local.lapi_allowlist : "${e.value}\t${e.comment}\n"])
    "allowlist-dns.txt" = join("", [for e in local.lapi_allowlist_dns : "${e.name}\t${e.comment}\n"])
    # lapi-reconcile.sh deletes automatic decisions that hold it.
    "home-ip" = var.public_ip
  }
}

resource "kubernetes_manifest" "crowdsec_opnsense_agent_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "crowdsec-opnsense-agent"
      namespace = kubernetes_namespace.crowdsec.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "crowdsec-opnsense-agent"
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "opnsense"
          property = "crowdsec_agent_password"
        }
      }]
    }
  }
}

# crowdsec-reconciler (2026-12-27): one long-running pod that runs the LAPI
# reconcile (lapi-reconcile.sh in a LAPI pod: list and CAPI decisions on the
# home IP, the trusted-infra allowlist with the dynamic site addresses, the
# OPNsense, journals and pods agents, the crowdsec-web credentials) and then the IPv6 ban widener
# (ipv6-ban-widen.sh in an agent pod) every 5 minutes, start to start. Until
# 2026-12-27 they were the crowdsec-lapi-reconcile and crowdsec-ipv6-ban-widen
# CronJobs, each */5: 576 pods a day (Viktor, R730 disk-operations plan,
# docs/plans/2026-12-27-iops-ci-programme.md). The cadence is unchanged: a
# dynamic site address (lapi_allowlist_dns) is unprotected from its change
# until the next run, and a ban reaches its /64 within one interval.
#
# Each task retries for 3 minutes inside a run, as the CronJobs did (LAPI
# restarts re-add the shared cscli machine, infra#331; agents come up after a
# host boot, infra#338), and pushes its own last-success timestamp
# (crowdsec_reconciler_last_success_timestamp{task}) for CrowdSecReconcilerStale.
#
# Leak guard: a long-lived bash loop that forks kubectl grows until the cgroup
# OOM-kills children while bash survives (kured's gate, 2026-05-31). The loop
# exits 0 after 12 runs, about an hour, and kubelet starts the container
# fresh: a container restart, not a new pod. One replica with Recreate keeps
# one run at a time, as concurrency_policy = "Forbid" did.
resource "kubernetes_deployment" "crowdsec_reconciler" {
  metadata {
    name      = "crowdsec-reconciler"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
    labels = {
      app  = "crowdsec-reconciler"
      tier = var.tier
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "crowdsec-reconciler"
      }
    }
    template {
      metadata {
        labels = {
          app = "crowdsec-reconciler"
        }
      }
      spec {
        priority_class_name  = var.restart_group.class
        service_account_name = kubernetes_service_account.blocklist_import.metadata[0].name

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map.crowdsec_lapi_reconcile.metadata[0].name
          }
        }
        volume {
          name = "widen"
          config_map {
            name = kubernetes_config_map.crowdsec_ipv6_ban_widen.metadata[0].name
          }
        }
        volume {
          name = "agent"
          secret {
            secret_name = "crowdsec-opnsense-agent"
          }
        }
        volume {
          name = "journals-agent"
          secret {
            secret_name = "crowdsec-journals-agent"
          }
        }
        volume {
          name = "pods-agent"
          secret {
            secret_name = "crowdsec-pods-agent"
          }
        }
        volume {
          name = "web"
          secret {
            secret_name = kubernetes_manifest.external_secret["crowdsec-web"].manifest.metadata.name
          }
        }

        container {
          name    = "reconcile"
          image   = "bitnami/kubectl:latest@sha256:c6149e8b08dd684f5f65ddf3049c70ab6395d0c67c04943ad78ecc786c5ba8b3"
          command = ["/bin/bash", "-c"]
          args = [
            <<-EOF
            set -uo pipefail
            INTERVAL=300
            MAX_RUNS=12
            PUSH=http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/crowdsec-reconciler/task
            # A Ready pod of type $1 (lapi or agent) that is not shutting down.
            ready_pod() {
              kubectl get pods -n crowdsec -l k8s-app=crowdsec,type="$1" \
                -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{" "}{.metadata.deletionTimestamp}{"\n"}{end}' |
                while read -r name ready deleting; do
                  if [ "$ready" = "True" ] && [ -z "$deleting" ]; then echo "$name"; break; fi
                done
            }
            lapi_reconcile() {
              # Password and list go in on stdin, never in the exec command.
              {
                printf "OPNSENSE_AGENT_PASSWORD='%s'\n" "$(cat /agent/password)"
                printf "JOURNALS_AGENT_PASSWORD='%s'\n" "$(cat /journals-agent/password)"
                printf "PODS_AGENT_PASSWORD='%s'\n" "$(cat /pods-agent/password)"
                printf "WEB_BOUNCER_KEY='%s'\n" "$(cat /web/CS_API_KEY)"
                printf "WEB_MACHINE_ID='%s'\n" "$(cat /web/CS_MACHINE_ID)"
                printf "WEB_MACHINE_PASSWORD='%s'\n" "$(cat /web/CS_MACHINE_PASSWORD)"
                printf "HOME_IP='%s'\n" "$(cat /config/home-ip)"
                printf "cat > /tmp/allowlist.txt <<'ALLOWLIST'\n"
                cat /config/allowlist.txt
                printf "ALLOWLIST\n"
                printf "cat > /tmp/allowlist-dns.txt <<'ALLOWLIST'\n"
                cat /config/allowlist-dns.txt
                printf "ALLOWLIST\n"
                cat /config/lapi-reconcile.sh
                printf "rm -f /tmp/allowlist.txt /tmp/allowlist-dns.txt\n"
              } | kubectl exec -i -n crowdsec "$1" -c crowdsec-lapi -- sh -s
            }
            ipv6_ban_widen() {
              # A run only adds /64 bans not yet present.
              kubectl exec -i -n crowdsec "$1" -c crowdsec-agent -- sh -s < /widen/ipv6-ban-widen.sh
            }
            # run_task <task> <pod type> <function>: retries for 3 minutes; every
            # step is idempotent. Pushes the task's timestamp on success.
            run_task() {
              local task=$1 type=$2 fn=$3 start=$SECONDS attempt=1 pod
              while :; do
                pod=$(ready_pod "$type") || pod=""
                if [ -z "$pod" ]; then
                  echo "$task attempt $attempt: no Ready CrowdSec $type pod"
                elif "$fn" "$pod"; then
                  printf 'crowdsec_reconciler_last_success_timestamp %s\n' "$(date +%s)" |
                    curl -fsS --max-time 15 --data-binary @- "$PUSH/$task" >/dev/null ||
                    echo "$task: heartbeat push failed"
                  return 0
                else
                  echo "$task attempt $attempt on $pod failed"
                fi
                if [ $((SECONDS - start)) -ge 180 ]; then
                  echo "$task: giving up after $((SECONDS - start)) s and $attempt attempts"
                  return 1
                fi
                attempt=$((attempt + 1))
                sleep 15
              done
            }
            for run in $(seq "$MAX_RUNS"); do
              start=$SECONDS
              run_task lapi-reconcile lapi lapi_reconcile
              run_task ipv6-ban-widen agent ipv6_ban_widen
              left=$((INTERVAL - (SECONDS - start)))
              if [ "$left" -gt 0 ]; then sleep "$left"; fi
            done
            echo "leak guard: $MAX_RUNS runs done, exit 0 for a fresh container"
            EOF
          ]

          volume_mount {
            name       = "config"
            mount_path = "/config"
            read_only  = true
          }
          volume_mount {
            name       = "widen"
            mount_path = "/widen"
            read_only  = true
          }
          volume_mount {
            name       = "agent"
            mount_path = "/agent"
            read_only  = true
          }
          volume_mount {
            name       = "journals-agent"
            mount_path = "/journals-agent"
            read_only  = true
          }
          volume_mount {
            name       = "pods-agent"
            mount_path = "/pods-agent"
            read_only  = true
          }
          volume_mount {
            name       = "web"
            mount_path = "/web"
            read_only  = true
          }

          resources {
            requests = {
              cpu    = "10m"
              memory = "32Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }
        }
      }
    }
  }
  depends_on = [kubernetes_manifest.crowdsec_opnsense_agent_secret, kubernetes_manifest.crowdsec_journals_agent_secret, kubernetes_manifest.crowdsec_agent_secret]
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

# Service account for the blocklist import job (needs kubectl exec permissions)
resource "kubernetes_service_account" "blocklist_import" {
  metadata {
    name      = "crowdsec-blocklist-import"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
  }
}

resource "kubernetes_role" "blocklist_import" {
  metadata {
    name      = "crowdsec-blocklist-import"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
  }

  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods/exec"]
    verbs      = ["create"]
  }
}

resource "kubernetes_role_binding" "blocklist_import" {
  metadata {
    name      = "crowdsec-blocklist-import"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.blocklist_import.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.blocklist_import.metadata[0].name
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
  }
}

# Custom ResourceQuota for CrowdSec: needs more than the default 1-cluster quota
# for the firewall-bouncer DaemonSet, 3 LAPI replicas, 4 AppSec pods and the agents.
#
# limits.memory: steady state since 2026-12-28 is about 9.7Gi = 4 appsec x 1Gi
# + 3 LAPI x 1Gi + crowdsec-agent-logs 1Gi + 7 firewall bouncers x 128Mi
# + journals 256Mi + mirrors, reconciler, web. 16Gi leaves room for a LAPI
# rolling-update surge pod (1Gi), the 04:00 blocklist-import Job and more
# nodes. It was 20Gi for a few hours while the per-node agent DaemonSet (6 x
# 1Gi) and crowdsec-agent-logs ran side by side for the parity check.
resource "kubernetes_resource_quota" "crowdsec" {
  metadata {
    name      = "crowdsec-quota"
    namespace = kubernetes_namespace.crowdsec.metadata[0].name
  }
  spec {
    hard = {
      "requests.cpu"    = "4"
      "requests.memory" = "8Gi"
      "limits.memory"   = "16Gi"
      pods              = "30"
    }
  }
}
