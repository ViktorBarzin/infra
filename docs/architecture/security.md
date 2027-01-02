# Security & L7 Protection

## Overview

The homelab implements defense-in-depth security using CrowdSec for threat intelligence and IP reputation, Kyverno for policy enforcement and resource governance, and a 3-layer anti-AI scraping defense (reduced from 5 in April 2026 after removing the rewrite-body plugin). CrowdSec enforcement has **two surfaces** (see the CrowdSec section): an in-process Traefik plugin on the `websecure` entrypoint, which is what covers Cloudflare-proxied hosts — i.e. every HTTP host in the zone — and in-kernel nftables drops on every node, which cover direct hosts and non-HTTP ports. The Traefik hop costs one in-memory map lookup per request. All security components fail open (a CrowdSec outage stops new bans but never blocks legitimate traffic; the plugin keeps serving its last known decision set). Security policies are deployed in audit mode first, then selectively enforced after validation.

## Architecture Diagram

CrowdSec enforcement is the FIRST hop of the Traefik chain for HTTP, and an
in-kernel drop below it for direct hosts. The `crowdsec` middleware is attached to
the `websecure` ENTRYPOINT, so it is prepended to every router on it — all ~195
Ingresses, the 10 IngressRoutes and the catchall — ahead of
compress → anti-AI → Authentik ForwardAuth → rate-limit → retry.

Why an in-process hop and not the Cloudflare edge: proxied traffic reaches Traefik
from the in-cluster cloudflared pod, so at L3 the node only ever sees 10.10.x.x
and the nftables bouncer cannot identify the client. Enforcement lived at the edge
for that reason until 2026-08-18 — see "Why the edge channel was retired" below.

```mermaid
graph TB
    Internet[Internet]

    subgraph "Proxied hosts (orange-cloud) — every HTTP host in the zone"
        CFedge[Cloudflare edge<br/>managed DDoS L7 + Bot Fight Mode<br/>no CrowdSec rule since 2026-08-18]
    end
    subgraph "Direct hosts (grey-cloud / internal) + non-HTTP ports"
        NFT[Host nftables<br/>table crowdsec/crowdsec6<br/>drop in input + forward]
    end

    Tunnel[Cloudflared Tunnel]
    Bouncer[crowdsec middleware<br/>entrypoint hop on websecure<br/>in-process, one map lookup]
    Traefik[Traefik chain<br/>compress → anti-AI → Authentik → rate-limit → retry]
    Backend[Backend Service]

    LAPI[CrowdSec LAPI<br/>3 replicas]
    Agent[CrowdSec Agent<br/>parses Traefik logs]
    FWB[cs-firewall-bouncer<br/>DaemonSet, every node]

    Internet -->|proxied| CFedge
    Internet -->|direct| NFT
    CFedge --> Tunnel
    Tunnel --> Bouncer
    NFT -->|allowed| Bouncer
    Bouncer -->|allowed| Traefik
    Bouncer -->|banned| Deny[403 Forbidden]
    Traefik --> Backend

    Agent -.->|report| LAPI
    LAPI -.->|all decisions incl. CAPI| FWB
    FWB -.->|program drop rules| NFT
    LAPI -.->|poll /v1/decisions every 30s<br/>ban only, CAPI included| Bouncer

    style Bouncer fill:#f9f,stroke:#333
    style NFT fill:#f9f,stroke:#333
    style Deny fill:#fbb,stroke:#333
```

## Components

| Component | Version | Location | Purpose |
|-----------|---------|----------|---------|
| CrowdSec LAPI | Pinned | `stacks/crowdsec/` | Local API, threat intelligence aggregation (3 replicas) |
| CrowdSec Agent | Pinned | `stacks/crowdsec/` | Log parser, scenario detection |
| cs-firewall-bouncer | v0.0.34 | `stacks/crowdsec/modules/crowdsec/firewall_bouncer.tf` | In-kernel nftables drop on every node (DIRECT hosts, non-HTTP ports). Bouncer key `firewall` |
| crowdsec-bouncer-plugin | v0.1.0 | `stacks/traefik/modules/traefik/crowdsec-bouncer-plugin/` | In-process Traefik middleware on the `websecure` entrypoint (PROXIED hosts, i.e. all HTTP). Bouncer key `traefik` |
| Kyverno | Pinned chart | `stacks/kyverno/` | Policy engine for K8s admission control |
| poison-fountain | Latest | `stacks/poison-fountain/` | Anti-AI bot detection and tarpit service |
| cert-manager/certbot | - | `stacks/cert-manager/` | TLS certificate management |
| Traefik | Latest | `stacks/platform/` | Ingress controller with HTTP/3 (QUIC) |

## How It Works

### Request Security Layers

For direct hosts, banned IPs are dropped in-kernel before Traefik sees them. For
proxied hosts — every HTTP host in the zone — the drop cannot identify the client,
so enforcement is the first hop of the Traefik chain instead (see CrowdSec Threat
Intelligence below):

1. **Cloudflare WAF / edge** - managed DDoS L7 protection and Bot Fight Mode. No CrowdSec rule here since 2026-08-18
2. **Cloudflared Tunnel** - Zero Trust tunnel, hides origin IP (proxied hosts)
3. **CrowdSec** - in-kernel nftables drop on direct hosts, and the `crowdsec` entrypoint middleware for all HTTP (one map lookup; 403 on a hit), which also runs the AppSec check on request content (see "AppSec check" below). A browser (`Accept` names `text/html`) gets a self-contained block page with its address, the site and the time in UTC; every other client gets the plain `Forbidden` body. The page has two variants: an address ban, and one request refused by AppSec. It never names the scenario or rule (`crowdsec-bouncer-plugin/block_page.go`)
4. **Anti-AI Scraping** - 3-layer bot defense (optional per service, updated 2026-04-17)
5. **Authentik ForwardAuth** - Authentication check (if `protected = true`)
6. **Rate Limiting** - per-client limits keyed on `X-Real-Ip`, 10/s average and 50 burst per Traefik pod (returns 429 on breach). A chain: `real-ip` then the limiter
7. **Retry Middleware** - Auto-retry on transient errors (2 attempts, 100ms delay)
8. **Anubis proof-of-work** - on 8 hosts, including forgejo since 2026-09-09. The only layer that stops an undeclared crawler without recognising it first

### CrowdSec Threat Intelligence

CrowdSec operates in a hub-and-agent model:

**LAPI (Local API)**:
- 3 replicas for high availability
- Aggregates threat intelligence from agent + community
- Maintains ban list (IP reputation database)
- Version pinned to prevent breaking changes

**Agent**:
- Parses Traefik access logs. **Format-independent since 2026-09-01**: the
  access log moved from CLF to JSON, and `crowdsecurity/traefik-logs` already
  carries a JSON node alongside its CLF grok. Verified with `cscli explain` on
  the live agent against the same Immich 404 in both formats — identical
  parsers green, identical enrichers, identical scenarios firing, and
  `evt.Parsed.status` stringifies so the local `http-403-abuse` /
  `http-429-abuse` overrides (which compare against `'403'`) keep matching.
  One behaviour difference worth knowing: the JSON node populates
  `evt.Meta.target_fqdn`, which CLF never did. Nothing here reads it —
  `viktor/immich-asset-paths-whitelist` reads `evt.Parsed.target_fqdn`, a
  different map, and has therefore never matched in either format.
- Detects attack scenarios (SQL injection, directory traversal, brute force)
- Reports malicious IPs to LAPI
- Shares threat intel with CrowdSec community (anonymized)

Enforcement has **two surfaces**, split by what can identify the client.

**Surface 1 — DIRECT (non-Cloudflare-proxied) hosts and non-HTTP ports → in-kernel nftables drop**
(`cs-firewall-bouncer` DaemonSet, `stacks/crowdsec/modules/crowdsec/firewall_bouncer.tf`):
- Runs on **every node** (no nodeSelector). Programs the HOST nftables — `table ip
  crowdsec` / `table ip6 crowdsec6` — with drop rules in **both the `input` AND
  the `forward` hooks**. The `forward` hook is required because Traefik is a
  LoadBalancer with `externalTrafficPolicy=Local`: client traffic is DNAT'd to the
  Traefik **pod** and transits the node's `forward` hook (not `input`) with the
  real client IP preserved. Chains use `policy accept` (only set members drop —
  it can never blackhole normal traffic).
- Pulls **all** decisions from LAPI, **including the CAPI community blocklist**
  (22,715 of the 22,719 live decisions on 2026-08-18). Packets from banned IPs
  are dropped in-kernel before reaching Traefik.
- **How much public web traffic this actually covers: almost none.**
  `cloudflare_proxied_names = []`, so every HTTP host rides the zone-wide wildcard
  and is proxied; the only non-proxied names are `turn`, `vpn` and
  `xray-reality`, none of which is HTTP. For a proxied request the node sees the
  cloudflared pod (10.10.x.x), not the client. This surface is what protects the
  non-HTTP ports and any direct host, and it is a real second layer — but it is
  not the one gating the websites.
- **Packaging**: cs-firewall-bouncer publishes no container image, so the
  **v0.0.34** static binary is fetched at runtime by an initContainer onto a
  `debian:bookworm-slim` runtime container. Needs `hostNetwork` +
  `NET_ADMIN`/`NET_RAW` to talk netlink directly. Registered bouncer key:
  **`firewall`**.
- **Fail-open**: if LAPI is unreachable it just stops receiving new decisions
  (existing drop rules persist); it never blocks legitimate traffic.
- **A manual ban on an internal address is enforced here too, and it bites.**
  The whitelist below is a PARSER-stage whitelist: it stops scenarios from
  *generating* decisions, and does nothing about one added by hand. A
  `cscli decisions add --ip 10.0.10.10` blackholes that address in-kernel on every
  node — including its DNS to Technitium. Observed 2026-08-18 while testing;
  `cscli decisions delete` restored it within ~3s.

**Surface 2 — PROXIED hosts, i.e. all HTTP → in-process Traefik middleware**
(`stacks/traefik/modules/traefik/crowdsec-bouncer-plugin/`, Middleware `crowdsec`
in that module's `middleware.tf`, attached to the `websecure` entrypoint):
- A background goroutine polls LAPI `/v1/decisions` every **30s** into an
  in-memory set; per-request work is one map lookup. A hit returns **403**.
- Attached to the **entrypoint**, so it is prepended to every router on
  `websecure`: all ~195 Ingresses, the 10 IngressRoutes and the catchall,
  including hand-rolled ingresses that never go through `ingress_factory`. Doing
  it per-ingress through the factory would fan a `modules/` change across 33
  platform + ~95 app stacks applied serially, where lock-contended stacks are
  *skipped rather than failed* — some ingresses would silently keep the old chain.
- **The client IP comes from the unspoofable TCP peer**, exactly as
  `real-ip-plugin` does it: `Cf-Connecting-Ip` / `X-Forwarded-For` are honoured
  only when the peer is inside `trustedProxyCIDRs` (`10.10.0.0/16`, where
  cloudflared runs); any other peer is judged on its own address and all of its
  forwarding headers are ignored. This matters because the origin is reachable
  without transiting Cloudflare (OPNsense NATs WAN :443 straight to Traefik), so
  a banned client can connect directly and claim to be anyone. Verified live in
  both directions on 2026-08-18.
- **Ban only.** `captcha` decisions are ignored, and `scope=Range` is handled as
  well as `scope=Ip`. **The `captcha_remediation` profile was REMOVED on
  2026-09-02** — it diverted `http-429-abuse`, `http-403-abuse`,
  `http-crawl-non_statics` and `http-sensitive-files` to a captcha decision that
  nothing enforces, so those four detected and did nothing. It cost us: a Meta
  crawler swarm walked forgejo's git history that day and OOMKilled all three
  traefik pods plus forgejo, while `http-crawl-non_statics` fired **60 times**
  and every decision was discarded. A soft-fail that fails to nothing is worse
  than no rule, because the scenario metrics look like coverage. All four now
  fall through to `default_ip_remediation` and ban for 4h (48h for a returning
  address). They are genuinely
  false-positive-prone, which is why the divert existed — the mitigation is the
  trusted-ips whitelist, which pins the origin. London's egress is not listed
  since 2026-10-02: `137.220.71.46` became a carrier-grade NAT address shared
  with other Hyperoptic customers, so London is treated like any public IP. **If a legitimate source starts getting banned,
  whitelist it; do not reintroduce a remediation that goes nowhere.**
- **CAPI is enforced (since 2026-10-02).** The `origins` config lists
  `crowdsec`, `cscli`, `cscli-import`, `lists`, `console` and `CAPI`, so the
  ~16k community bans now apply to proxied hosts too. It went live after two
  hours in dry run: `dryRunOrigins` on the Middleware logs a hit from a listed
  origin as `action=dry-run-block origin=<origin>` and lets the request through.
  Every block line names its `origin=`. If a legitimate client gets blocked with
  `origin=CAPI`, put `"CAPI"` back in `dryRunOrigins` (a dynamic reload) or
  whitelist the address. Each poll now carries the full CAPI set: 2.1 MB measured on 2026-10-02,
  against 1 KB without it.
- **One agent reads the pod logs through the Kubernetes API (since
  2026-12-28).** `crowdsec-agent-logs` (`stacks/crowdsec/modules/crowdsec/agent.tf`,
  machine `pods`) streams the Traefik and mailserver containers' logs with the
  `kubernetes` datasource, which starts at the end of each log and follows pods
  as they come and go. It replaced the chart's per-node DaemonSet, whose file
  tailing went blind after every rotation until `poll_without_inotify` was
  forced on (2026-09-03), and whose buckets were split per Traefik replica.
  Loki is not in the path, so a Loki outage does not stop detection. Mail lines
  carry `type: syslog`, so the postfix and dovecot parsers both match. Parity was
  checked before the switch: the new agent ran simulated beside the DaemonSet
  over the same window.
- **Per-IP detection cannot catch a distributed crawl, measured twice
  (2026-09-03).** Meta sent 9,300-11,000 requests/hour to forgejo from 61-63
  addresses, each in its own `/64`, at 0.059-0.121 req/s. Replaying that trace
  through a simulated bucket, and accounting for requests being split across 3
  traefik replicas (buckets are per-agent and in-memory), no usable threshold
  works: capacity 10, 6 and 4 each catch **0 of 63**, and even capacity 2 catches
  only 19 while banning any human who views three pages. `viktor/forgejo-crawl-slow`
  (capacity 10, leakspeed 120s, forgejo router only) therefore catches *faster*
  crawlers the stock rule misses but not this one. **What stops Meta is the
  Terraform-managed static blocklist** of 117 collapsed ranges from AS32934,
  AS63293 and AS54115, re-imported daily at 04:00 so its 168h decisions never
  lapse.
- **Crawls that get past the gate are alerted on from the access log
  (2026-11-09).** From 2026-11-01 a crawler running a real browser on a
  residential proxy pool, one IP per page, walked Forgejo's issue and PR filter
  permutations. It solved Turnstile itself or waited it out and solved Anubis,
  and no existing alert saw it: it was invisible to `EdgeBlockSurge` (403
  volume), `DistributedCrawlDetected` (no range ever filled) and the old
  `ForgejoCrawlSurge` (backend rate, which internal clients dominate; removed).
  `ForgejoFilterCrawlReachingBackend` (Loki ruler, group "Forgejo crawl")
  counts filter pages served by the backend to outside addresses. Other crawls
  are judged by what they cost: `ForgejoCpuHigh` fires above 1 core over an
  hour. A crawl that passes the gate one IP per page but costs little is
  accepted, because per-IP bans cannot act on it. Runbook:
  `docs/runbooks/forgejo-crawl.md`.
- **Cold filter opens on Forgejo are refused (2026-11-09, ADR-0040).** The
  same crawler always opened a filtered issue or PR list as the first request
  from a fresh IP, with a forged `google.com` Referer or none, which a person
  clicking a filter in Forgejo never does. The Turnstile gate's Forgejo site
  rule refuses such a request before any challenge; code, issues and PRs stay
  public, and a person who opens a pasted filter link is one click from the
  view. Replayed against 2026-11-08 it would have refused all 1,526 pages the
  crawler was served that day. A crawler that forges one of our hostnames as
  the Referer gets past it and is back to solving challenges.
- **Webhook carve-out from the Meta blocklist (2026-10-21, Viktor).** Meta's
  webhook callbacks come from the blocked space, so the Traefik bouncer's
  `exemptScenarios = ["static-blocklist/meta-asn"]` and `exemptRoutes` let that
  list's range decisions through on exactly `webhook.viktorbarzin.me/fb/webhook`
  (host and exact path; no prefix). An Ip-scope
  ban, a CAPI ban or another static list on the same address still blocks, and
  AppSec still inspects the request. The compensating control is the backend's
  HMAC check: webhook-handler answers 403 to a POST whose `X-Hub-Signature` does
  not match. Allowed requests log `[crowdsec-bouncer] action=exempt-allow`.
- **Range-grouped detection is the axis that does work (added 2026-09-09).**
  `viktor/distributed-crawl-range` groups by `evt.Meta.SourceRange`, the
  source's registered prefix from `crowdsecurity/geoip-enrich`, and counts
  **distinct source addresses** rather than requests: capacity 30, leakspeed
  30s, `scope: Range`, so the ban covers exactly the prefix that tripped it.
  Counting addresses is what separates the two populations. A per-range
  *request-rate* bucket cannot: the 2026-09-09 crawl ran at 150-210 req/min per
  range while the largest confirmed legitimate single client here bursts to 587
  req/min. Measured over three windows of real traffic, distinct addresses per
  netblock were 2-3 for legitimate traffic (median 1) against 27-338 for
  crawler ranges. Replaying two of those windows through the deployed scenario
  overflowed 4 and 5 ranges respectively, every one of them a crawler, and
  three of the four rotating-proxy ranges present were not covered by either
  static blocklist. Grouped by prefix and not by ASN because MaxMind and RIPE
  disagree on the AS for these addresses, and because `scope: AS` is silently
  discarded by our bouncer plugin, which handles only `ip` and `range`.
  `crowdsecurity/geoip-enrich` is declared in the agent's `PARSERS` for this
  reason — it arrived as an undeclared hub dependency before, and losing it
  would turn the scenario into a no-op with no error.
- **This scenario bans for 24h, every other one for 4h (2026-09-11).** The
  `persistent_crawl_remediation` profile sits ahead of the two defaults and
  matches `Alert.GetScenario() == "viktor/distributed-crawl-range"`. A 4h ban
  against a crawl that runs for days is re-issued rather than effective: over
  three days the scenario minted **359** separate ban decisions for Meta's
  `2a03:2880::/32`, of which only **two** followed a ban that had actually
  lapsed. The other 357 were the scenario overflowing again while the range was
  already banned, each writing a LAPI row and sending a Slack message. 24h
  brings that to roughly three. Every other scenario keeps 4h, since the two
  default profiles filter on scope and a Range alert from anywhere else still
  falls through to `default_range_remediation`.
- **Exponential ban escalation was considered here and rejected on the data.**
  `duration_expr`, `GetDecisionsCount` and `GetDecisionsSinceCount` are all
  present in the running v1.7.8 binary, so an escalating expression would load.
  The obstacle is that `GetDecisionsCount` returns raw decision rows rather
  than distinct ban episodes, and this LAPI mints a fresh decision on every
  overflow even while a ban is active. Meta's `/32` would therefore have
  computed 2^359 hours, and `45.148.10.123`, which collected 20 decisions
  inside nine minutes from a single burst, would have computed 2^20. No
  built-in helper returns an episode count. The population is also the wrong
  shape for escalation: of **25,632** banned addresses, **25,568 (99.75%)**
  were banned exactly once, only 64 ever returned, and 3 exceeded three
  episodes, because these crawlers rotate addresses instead of coming back. If
  escalation is ever revisited it needs an episode count and a hard cap, and
  the flat per-scenario duration above should be tried first.
- **A returning address gets 48h instead of 4h (2027-01-01).** Unbounded
  escalation stays rejected for the reasons above; `default_ip_remediation`
  has one step instead. Its `duration_expr` gives 48h when
  `GetDecisionsSinceCount(value, "168h")` is larger than the same count over
  `"4h"`, that is, when the address had a decision before the current episode
  and within 7 days, and 4h otherwise. The test is yes/no, so a burst of rows
  cannot grow the ban. In the 7 days to 2027-01-01, 22 of 238 banned addresses
  returned after their ban lapsed (53 return visits, 47 of them within 48h),
  most of them mail senders on a blocklist and web scanners. The look-back
  stops at 7 days because `db_config.flush` deletes older alerts and their
  decisions. Known cost: an address banned by mistake twice in a week, such as
  a Site's shared address, stays banned for 48h until lifted with
  `homelab crowdsec unban`. The home WAN is never banned (2027-01-01,
  `docs/runbooks/cloud.md`, "CrowdSec and the home address").
- **`viktor/immich-asset-paths-whitelist` was inert until 2026-09-09.** It read
  `evt.Parsed.target_fqdn`, which no traefik parser path creates, so Immich had
  no false-positive exemption at all. Now scoped by
  `evt.Parsed.traefik_router_name`, matching the nextcloud whitelist that is
  verified working; `cscli explain` on an Immich asset 404 reports
  `[whitelisted]` where it previously reported `unchanged`.
- **Cloudflare's AI-bot block does NOT catch Meta (measured 2026-09-03).**
  `ai_bots_protection` was enabled on the zone, and forgejo was proxied as a
  test. Of 73 residual Meta requests in 20 minutes, **66 arrived through the
  cloudflared tunnel** and were stopped by our own bouncer behind it. Cloudflare
  verifies bot identity by ASN and reverse DNS, and Meta never claimed to be a
  bot — it sent spoofed desktop Chrome user-agents, so there is nothing to match
  on. Sending `meta-externalagent`, `GPTBot` and `ClaudeBot` user agents from our
  own address all return 200 for the same reason, so that is not a valid test.
  forgejo was reverted to `non-proxied`: with no bot-blocking benefit, only the
  100MB request-body cap remained, which would reject a fresh full push of
  `infra.git` (183 MB). `ai_bots_protection` stays on — it still covers the
  proxied hosts against crawlers that do declare themselves.
- **Auth carve-out**: `authentik.viktorbarzin.me` and `public-auth.viktorbarzin.me`
  are never gated, so a false-positive ban cannot wall someone out of the login /
  WebAuthn flow they would need in order to fix it. Carried over from the WAF rule
  this replaced; auth keeps `traefik-rate-limit` for brute-force protection.
- **Fail-open is structural**: LAPI unreachable → serve the last known set; never
  loaded → allow. There is no auth backend to be unreachable, which is what made
  in-process the only workable shape (Traefik's `forward.go` answers 500/502 when
  a ForwardAuth backend is down, with no option to allow — the reason `auth-proxy`
  and `bot-block-proxy` exist as shims). Drilled live: with `crowdsec-lapi` scaled
  to 0, traffic kept flowing and the plugin logged `serving=last-known-set`.
- `dryRun` decides and logs without blocking. Registered bouncer key: **`traefik`**.

#### AppSec check (since 2026-10-02, ADR-0027)

The same plugin also sends each request that passes the ban check to the
CrowdSec AppSec component (`crowdsec-appsec`, 2 pods) before the backend sees
it. The pods serve two listeners: `:7422` with `appsec-virtual-patching` +
`appsec-generic-rules`, and `:7423` with those plus the OWASP core rule set
(CRS) in ban mode, used for the hosts in `appsecCrsHosts`. A 403 from AppSec blocks the request; every other
outcome lets it through.

- **Uploads are never read.** A body goes to AppSec only when it is form, JSON
  or XML, uncompressed, with a known length of 64 KiB or less. Everything else,
  every multipart, chunked or media upload included, is checked on method, URI
  and headers, and its body streams to the backend untouched. This is what
  keeps the Immich problem (uploads held at the ingress, then re-sent) from
  coming back; the stock CrowdSec Traefik bouncer reads up to 10 MB per body.
- **Which hosts get the CRS.** Public hosts with no Authentik in front, where
  the app's own login is the only gate. `appsecCrsHosts` is computed at plan
  time in `stacks/traefik/modules/traefik/crs-hosts.tf` from the live
  Ingresses: no Authentik forward-auth on any of the host's Ingresses, not
  LAN-only (`home-lans-only`, `traefik-local-only`, `.lan`), and not on
  `appsec_crs_exclude_hosts`, which lists the hosts whose normal content looks
  like attack payloads (Forgejo, Vault, and the free-text apps), each with its
  reason. 35 hosts on 2026-10-03. A new public host without Authentik joins on
  the next traefik apply. IngressRoute hosts stay on `:7422`. On a CRS host,
  plain static-asset fetches (GET or HEAD, no body or query, a plain path
  ending in a script, style, image or font extension) also go to `:7422`, so
  a page that loads hundreds of modules at once cannot time out the CRS
  listener and open its breaker.
- **CRS tuning** lives in the crowdsec values as `viktor/crs-setup`, loaded
  before the CRS: the allowed methods include PUT, PATCH, DELETE and WebDAV
  (rule 911100), the allowed versions include HTTP/3 (920430; without it every
  HTTP/3 request was blocked on go-live), the allowed request content types
  include `text/plain` (920420; Home Assistant's login page posts with it, and
  every HA login got a 403 from 2026-10-02 to 2026-10-14), and narrow
  path exclusions
  (Vaultwarden `/icons/`, Home Assistant `/api/camera_proxy`, Woodpecker's
  signed webhook `ci.viktorbarzin.me/api/hook`, and Rybbit session replay
  `/_t/r/session-replay/` on every host, whose DOM snapshots trip the XSS
  rules; there only the CRS detection rules are removed, so virtual patching
  still runs, and GlitchTip's dashboard API `glitchtip.viktorbarzin.me/api/0/`,
  whose `field=sum(quantity)` query strings trip SQLi rule 942100; there only
  the SQLi rules 942100-942999 are removed), plus the HA fleet Boxes' signed
  event reports `fleet-boot.viktorbarzin.me/api/report`, whose failure text
  trips the Unix shell rule 932160: a Box's report retries 3 times, so one
  report made 4 CRS blocks and appsec-native banned the Site's address for
  4h, which also cut its Home Assistant backups off from `ha-fleet-backups`
  (2026-12-20); there only the CRS detection rules are removed, plus
  Nextcloud's DAV tree `nextcloud.viktorbarzin.me/remote.php/dav/`, where
  only the restricted-header rule 920450 is removed: its list holds the
  WebDAV headers `If` and `Lock-Token`, and one Thunderbird calendar sync
  made 15 blocks and got the home WAN banned for 4h (2026-12-23, infra#321),
  plus the HA fleet Sites' backup uploads
  `ha-fleet-backups.viktorbarzin.me/sites/`, whose encrypted backup tar CRS
  403'd on every PUT from 2026-12-22 to 2026-12-24; there only the CRS
  detection rules are removed, plus Nextcloud's file-type icons
  `/core/mimeicon` on the nextcloud, docs and sheets hosts, where
  `?mime=application/gzip` trips the Unix shell rule 932260 and one folder
  view got the London /64 banned for 4h (2026-12-29, 2027-01-02); there only
  the CRS detection rules are removed.
  Rule 931100 (a parameter
  holding an `http://<IPv4>` URL) is off on every host: in 7 days only Music
  Assistant's Home Assistant login sent one (2026-10-03). Fix a false
  positive with a path exclusion there, or exclude the host in `crs-hosts.tf`.
- **Opt-out per host**: `appsecSkipHosts` on the `crowdsec` Middleware
  (`stacks/traefik/modules/traefik/middleware.tf`). Those hosts keep ban
  enforcement. `skipHosts` (the Authentik hosts) skip the plugin entirely.
- **Fails open.** 200 ms per check; 401, 5xx, timeouts and errors allow. A
  circuit breaker per listener, shared by every middleware instance, stops
  calling that listener for 30s when half of its last 20 checks failed.
  Capacity is CPU: a CRS check costs ~20 ms of CPU, so one AppSec pod clears
  ~300 CRS checks/s. There are 4 AppSec pods on different nodes (8 workers on
  the CRS listener, 4 on the default one), because one homepage dashboard
  load sends ~230 CRS checks in about a second and 2 pods queued them past
  the 200 ms deadline, opening every Traefik pod's CRS breaker.
- **Bans.** `appsec-vpatch` bans an address for 4h on every host when two
  distinct rules match it within 60s. The trusted-IP whitelist is mounted in the
  AppSec pods, so home, London, Meta corp and internal ranges are never banned,
  though a single request from them can still get a 403. On the CRS listener,
  `viktor/appsec-probing` bans an address that collects more than 3 blocks in
  30s, counting only blocks that matched a file-probing rule (930xxx: `/.env`,
  `/.git/config`, path traversal) or a scanner-tool rule (913xxx). Other CRS
  blocks (shell, HTML, SQL, protocol rules) refuse the request and never ban:
  real apps trip those by accident, and a block count cannot tell people from
  scanners (scanners sent 6-7 in the week to 2027-01-02, people 4 to 15). It
  replaced the hub's `appsec-native`, which counted every CRS block and banned
  real people at least 7 times from 2026-12-04 to 2027-01-02; 72 of its 73 bans that week
  matched 930 or 913.
- **No LAPI alert per blocked request** (`viktor/appsec-no-alerts`). The
  per-request alerts filled the 10,000-alert cap (replay tests wrote most of
  them; real traffic adds about 1,000 a day), and the cap's
  flush deletes the oldest alerts whatever they hold: on 2026-10-02 it deleted
  the static blocklist import and the Meta and proxy-ASN ranges went
  unenforced for 12 hours. Scenario alerts and bans are unaffected. If the
  static ranges ever go missing, `kubectl -n crowdsec create job
  --from=cronjob/crowdsec-blocklist-import <name>` re-imports them.
- **Kill switch**: `appsecEnabled = false` on the Middleware. A dynamic reload;
  no Traefik pod restarts.
- **Signals**: `[crowdsec-bouncer] action=appsec-block ... ruleset=crs|default`
  and `action=appsec-breaker ... listener=` lines on the Traefik pods; alerts
  CrowdSecAppsecBreakerOpen, CrowdSecAppsecBlockSurge, TraefikOverheadHigh,
  TraefikPluginsDisabled (Loki) and CrowdSecAppsecDown, TraefikMemoryHigh,
  TraefikRestarting (Prometheus).
- **Plugin changes roll Traefik.** Traefik loads local plugins only at startup,
  so `checksum/local-plugins` on the pod template restarts the pods when a
  shipped plugin file changes. Run `scripts/yaegi-plugin-gate` before landing
  one: a plugin that fails to load disables every plugin on that pod.

#### Why the edge channel was retired (2026-08-18)

Proxied hosts were enforced at the Cloudflare edge from 2026-06-20 to 2026-08-18:
one account IP List `crowdsec_ban` plus a zone WAF rule `(ip.src in $crowdsec_ban)`,
fed by a `crowdsec-cf-sync` CronJob in the `rybbit` namespace.

**The Lists API enforces a hard ~72-hour floor between successful item writes.**
From the account audit log (`resource.type=iplists`, complete history since the
list was created; 22 events, 16 intervals): 8 of 16 intervals fall in
`[72h, 72h+120s)`, **three land on exactly 259,200s**, and no interval anywhere
sits between 4.5h and 72h. Rejected attempts do not consume the budget —
`08-01 01:12:03 → 08-04 01:12:03` is exactly 72h 0s with ~1,900 refusals in
between — but every window in which drift existed was fully consumed: **the edge
list disagreed with CrowdSec for 107 of 216 observed hours over 30 days.** (An
earlier reading in this document described it as "one write every 3.0–4.9 days,
mean ~3.4"; the floor is the sharper statistic, and it is what the interval
distribution actually shows.)

The failure that ended it: on 2026-08-16 a hand-written ban on our own London WAN
egress (`137.220.71.46`, a legitimate Nextcloud desktop client) reached the edge
two days later and blocked every proxied host. The LAPI decision was deleted the
same morning, but the list could not be corrected for days, so a temporary
`ip.src ne 137.220.71.46` clause in the WAF rule was what kept access working.

In-cluster, the same unban takes effect in **33 seconds** (measured 2026-08-18).

What was removed: the IP List (with its stale `137.220.71.46` entry), the
least-privilege API token, the CronJob with its Secret and ConfigMap,
`lapi_kv_sync.py`, the `kvsync` bouncer key and its 442 leaked LAPI rows, and the
three `CrowdSecEdge*` alerts. What was deliberately **kept**:
`cloudflare_ruleset.crowdsec` was reduced to the unrelated disabled `skip` rule it
had always carried and then detached from state with
`removed { lifecycle { destroy = false } }` — it is the zone's `default`
`http_request_firewall_custom` **phase entrypoint**, so destroying it would have
wiped the zone's entire custom-rules phase. Cloudflare's managed DDoS L7
protection and Bot Fight Mode are independent of all this and were never touched.

**Monitoring moved with the enforcement.** The `CrowdSecEdge*` alerts watched a
sync that no longer exists; the lesson behind them did not go away, since that
sync sat broken for days with `crowdsec_cf_list_sync_success` correctly pushed as
`0` and nothing reading it. Replacements:
- `CrowdSecL7BouncerNotPolling` (Prometheus) — LAPI counts requests per bouncer
  (`cs_lapi_bouncer_requests_total{bouncer=~"traefik.*"}` — the label carries the
  pod IP, as `traefik@10.10.x.y`, so an exact match finds nothing). Guarded on
  LAPI being up, because the series goes absent rather than flat when it is not,
  and `CrowdSecDown` covers that.

  **It counts polling pods against replicas rather than summing their request
  rate (2026-09-19).** The sum could only see a total outage, and the outage
  that happened was partial: one traefik pod lost its plugins while the other
  two polled normally, so the sum stayed healthy and nothing fired for seven
  hours. A partial loss is not a proportional loss here — IPv6 ingress is pinned
  to one node by `externalTrafficPolicy: Local`, so whichever pod sits on that
  node handles **all** IPv6 traffic. Measured across the gap: 2 of 3 pods
  polling, cluster 403 rate 0.34/s → 0.005/s (98% down) with total request
  volume flat at 7-8/s, and Meta's crawl switching from a CrowdSec 403 to a bare
  Traefik 404 because that pod's routers had also lost their plugin-backed
  middleware. It self-healed on the next traefik roll, which is why nothing was
  left to find afterwards.

  Diagnosing this class: compare `count(count by (bouncer) (rate(...) > 0))`
  against the replica count, not the summed rate. If Traefik is answering a bare
  19-byte `404 page not found` with `OriginStatus: 0`, its router is invalid
  rather than its backend missing, and a lost plugin is the first thing to check.
- `CrowdSecL7BouncerRefreshFailing` (Loki) — fail-open makes a LAPI outage a
  *staleness* incident, not an availability one: new bans are not enforced and a
  deleted ban keeps blocking.
The plugin runs under Yaegi, where Prometheus counters are not cheaply available,
so its own decisions are structured log lines (`[crowdsec-bouncer] action=…`) on
the Traefik pods' stdout and are alerted on from Loki.

**Whitelist** (the `crowdsec-whitelist` configmap in
`stacks/crowdsec/modules/crowdsec/main.tf`, mounted into the agents at
`parsers/s02-enrich/whitelist.yaml`): a CrowdSec whitelist covers RFC1918 + the
tailnet + internal CIDRs (plus one specific external IP), so internal users are
never enforced. Internal access uses split-horizon DNS straight to Traefik, and
direct internal clients are RFC1918 — both whitelisted. Two path-scoped
whitelists suppress false positives on first-party apps' own traffic:
`viktor/immich-asset-paths-whitelist` (auth-gated `/api/assets|timeline|…`
timeline bursts) and `viktor/nextcloud-webdav-whitelist`
(`nextcloud.viktorbarzin.me` `/remote.php/` — Nextcloud-iOS PROPFIND 404s carry
the account name `admin` in the path and otherwise trip
`crowdsecurity/http-admin-interface-probing`, banning the client's shared egress
IP; 2026-07-19; plus `/index.php/core/preview`, where a thumbnail burst of 404s
tripped `crowdsecurity/http-probing` on 2026-09-27).
`viktor/terminal-authed-whitelist` drops any response the Terminal Lobby
backends (the `terminal-session-events-`, `-file-api-`, `-skills-api-` and
`-tmux-api-` routers) actually returned. Those routes run Authentik
forward-auth first, so a backend answer means a logged-in user; a request
Authentik turns away has `OriginStatus` 0 and is still scored. Added
2026-10-03 after the text view's 421 picture 404s in seven seconds tripped
`crowdsecurity/http-probing` on Viktor's phone.
`viktor/homepage-api-whitelist` drops everything under `/api/` on the
Homepage router (`home.viktorbarzin.me`). Each page load sends one status
call per tile plus the widget proxy calls in parallel, about 50 in 3 s, with
many 404s from tiles that have no matching workload. On 2026-10-13 that
tripped `http-crawl-non_statics`, `http-probing` and `http-429-abuse` at once
and banned Viktor's London address. The paths sit behind Anubis, and the
default rate limit still applies to them.
`viktor/actualbudget-app-files-whitelist` drops Actual Budget's own
`/data/migrations/*` and `/data/default-db.sqlite` downloads when the backend
served them (`OriginStatus` 200 or 304). A browser with no cached copy fetches
about 60 of these files in a few seconds, and every `.sql` path matches
`crowdsecurity/http-sensitive-files`; on 2026-10-26 opening budget-viktor
while logged out banned Viktor's phone. Login guessing on Actual is covered
separately by the `viktor/actualbudget-login-bf` scenario, which bans after
more than 5 failed `POST /account/login` (400, or Actual's own 429) draining
one per minute.
`viktor/music-assistant-imageproxy-whitelist` drops Music Assistant's album
covers (`/imageproxy/` on `music-assistant.viktorbarzin.me`) when the backend
served them (`OriginStatus` 200 or 304). A library view asks for one cover per
tile; on 2026-11-22 that was 46 requests in 21 s, which tripped
`http-crawl-non_statics` and banned Viktor's London IPv6 /64. The
`ha-sofia-rate-limit` middleware still applies.
`viktor/bouncer-refusals-whitelist` drops the 403s the Traefik bouncer returns
itself (`OriginStatus` 0 in the access log), so a banned client's retries
cannot renew its own ban; before it, one false positive stacked 24 decisions
over five hours.
`viktor/auth-fallback-no-credentials` drops the 401s the auth-proxy's
Emergency Access fallback sends, during an Authentik outage, to requests that
carried no password (`downstream_X-Auth-Fallback-Credentials: none` in the
access log). Those are signed-in tabs and apps still polling, and they banned
the home address twice (2026-12-27, 2027-01-01). A wrong Emergency Access
password (`sent`) still counts: `viktor/auth-fallback-bf` bans after 5 inside
about a minute, which the POST-only `http-generic-401-bf` never caught.
The local `crowdsecurity/http-429-abuse` override does not count the 429s the
Wrongmove app answers itself under `/api/` (`OriginStatus` 429 on the
`wrongmove-wrongmove-wrongmove-viktorbarzin-me` router). The app limits each
address to 10 searches a minute per pod. On 2026-12-02 six of its 429s in
1.3 s banned the UK VPN exit from every host for 4h, so Viktor decided on
2026-12-10 that they do not feed the scenario. A 429 from a Traefik
rate-limit middleware (`OriginStatus` 0) and every other host still count.
The exclusion is in the scenario's filter, not a parser whitelist, so those
lines still feed the crawl scenarios.
The whitelist file and the custom scenarios are `subPath` mounts, which
don't hot-update, so the agent pod carries `checksum/whitelist` and
`checksum/custom-scenarios` annotations and Terraform rolls the
`crowdsec-agent-logs` Deployment whenever either changes.

#### The earlier Traefik bouncer plugin, and why this one is not a repeat

An inline Traefik bouncer existed before: the upstream
`crowdsec-bouncer-traefik-plugin`, removed in 2026-06. The reason recorded at the
time was that "on Traefik 3.7.5 the Yaegi handler was never invoked". That claim
traces back to a bare parenthetical in commit `84a18a55` with no log line, test or
metric behind it, and was then copied into this document and ADR-0022. The commit
that actually removed it (`c23b0386`) removed it as **dead config** — zero live
ingresses referenced `traefik-crowdsec@kubernetescrd`.

Two differences matter for the current plugin:

- It was a **catalog** plugin with a hand-forged `state.json`. ADR-0022 names
  exactly that failure class: Traefik ≥3.5.3 re-validates catalog plugins against
  `plugins.traefik.io` at startup, so a transient registry failure disables all
  catalog plugins. The remedy ADR-0022 settled on — **vendor as a local plugin,
  pin exactly, fail open** — is what `sablier` and `realip` have been running on
  in production, and is what this plugin does.
- It depended on a **Redis client**, which does not work under Yaegi. The current
  plugin is standard library only.

The interpreter itself was never the obstacle it was recorded as being. Before
this plugin was applied it was loaded under **the same Yaegi version Traefik
embeds** (v0.16.1) and exercised end to end — see `scripts/yaegi-plugin-gate`.
That gate earned itself immediately: the plugin compiled and passed 26 unit tests
while panicking Yaegi at import, because it held a **variadic func in a struct
field** (fine as a parameter or a package-level func; fatal in a field). Neither
`go build` nor `go test` sees that, and the consequence would have been every
Traefik plugin disabled at startup, `api-token-middleware` included.

**All four plugins are vendored locally as of 2026-09-21**, and the fourth one
took two outages to get there. `api-token-middleware` was the only remote
plugin, fetched from plugins.traefik.io on every pod start. Traefik disables
every plugin when any one fails to load, so a fetch timeout also removed the
local `crowdsec`, `realip` and `sablier` plugins. That made
`traefik-crowdsec@kubernetescrd` unresolvable, and because it is attached to
the `websecure` **entrypoint** every router on that entrypoint became invalid
and was dropped. The affected pod then answered a bare `404 page not found`
for every host on the estate while `/ping` kept it Ready and in the Service
endpoints. It happened on 2026-09-19T01:17:44Z (pod `traefik-7d8bc5c7f5-gsphv`,
~8h) and again on 2026-09-21T02:30:24Z (pod `traefik-59fb954f47-lwx7t`, ~4h and
~2,700 bare 404s), one replica in three each time, so roughly a third of
requests failed and a browser retry usually succeeded.

The `download-plugins` initContainer that guarded this between the two
incidents did not work and has been removed. It staged the release zip under
`/plugins-storage/archives/` and exited 0 after verifying 1,424,602 bytes;
Traefik then cleaned that directory and fetched from plugins.traefik.io
regardless. The evidence is that the failed pod's `archives/` was empty after
its initContainer had logged a successful download, while a healthy pod's
`state.json` was pretty-printed by Traefik rather than written by the
initContainer's compact `printf`. Pre-seeding that path does not substitute for
a download; vendoring removes the download.

**Metabase** (disabled by default):
- Dashboard for CrowdSec analytics
- CPU-intensive, only enable when investigating incidents

### Kyverno Policy Engine

Kyverno enforces cluster-wide policies via admission webhooks. Every policy uses `failurePolicy: Ignore` so a Kyverno outage does not block cluster operations, with one exception: `crowdsec-agent-idempotent-register` is `Fail`, and its webhook covers only crowdsec agent and appsec pods (infra#338, 2026-12-26). A pod of those two kinds admitted without the mutation wedges at its node's next reboot, so it waits for Kyverno instead. The chart's `forceFailurePolicyIgnore` flag, which used to force every webhook to Ignore, is off, and so is the built-in `protectGenerationLabels` webhook, which would have been Fail on every generated object. A new CEL policy must set `failurePolicy`, because the default is Fail; a plan of `stacks/kyverno` stops with a precondition error (`terraform_data.policies_set_failure_policy`) when a Mutating, Validating or ImageValidating policy under `policies/` leaves it out.

#### 5-Tier Resource Governance

Namespaces are labeled with a tier (`tier: 0` through `tier: 4`). Kyverno auto-generates:

- **LimitRange** - Per-container CPU/memory limits
- **ResourceQuota** - Namespace-wide resource caps

| Tier | CPU Limit/Container | Memory Limit/Container | Namespace CPU Quota | Namespace Memory Quota |
|------|---------------------|------------------------|---------------------|------------------------|
| 0 | 100m | 128Mi | 500m | 512Mi |
| 1 | 250m | 256Mi | 1000m | 1Gi |
| 2 | 500m | 512Mi | 2000m | 2Gi |
| 3 | 1000m | 1Gi | 4000m | 4Gi |
| 4 | 2000m | 2Gi | 8000m | 8Gi |

This prevents resource exhaustion and enforces governance without manual quota management.

#### Security Policies

**Why audit mode first?** Gradual rollout without breaking existing workloads. Policies collect violations, then selectively enforced after cleanup.

**Wave 1 plan (locked 2026-05-18, see beads `code-8ywc`):** all four below flip from Audit → Enforce with `failurePolicy: Ignore` preserved and an exclude list covering the 31 critical namespaces (keel, calico-system, authentik, vault, cnpg-system, dbaas, monitoring, traefik, technitium, mailserver, kyverno, metallb-system, external-secrets, proxmox-csi, nfs-csi, nvidia, kube-system, cloudflared, crowdsec, reverse-proxy, reloader, descheduler, vpa, redis, sealed-secrets, headscale, wireguard, xray, infra-maintenance, metrics-server, tigera-operator). Phased: one policy per day with PolicyReport observation.

| Policy | Purpose | Current | Planned (wave 1) |
|--------|---------|---------|------------------|
| `deny-privileged-containers` | Block privileged pods | Audit | **Enforce** |
| `deny-host-namespaces` | Block hostNetwork/hostPID/hostIPC | Audit | **Enforce** |
| `restrict-sys-admin` | Block CAP_SYS_ADMIN | Audit | **Enforce** |
| `require-trusted-registries` | Only allow approved image registries (forgejo.viktorbarzin.me, docker.io, ghcr.io, quay.io, registry.k8s.io, gcr.io, oci://ghcr.io/sergelogvinov) | Audit | **Enforce** |

**PolicyExceptions** are enabled since 2026-10-10 (`features.policyExceptions`, chart flags `--enablePolicyException=true --exceptionNamespace=kyverno`). Kyverno honours an exception only when it lives in the `kyverno` namespace, so creating one needs write access there rather than in the workload's namespace. Exceptions are defined next to the policies in `stacks/kyverno/modules/kyverno/security-policies.tf`. A PolicyException is narrower than the shared namespace exclude list, which exempts a whole namespace from all four policies at once.

| Exception | Policy and rules | Scope | Why |
|-----------|------------------|-------|-----|
| `trivy-node-collector-hostpid` | `deny-host-namespaces` (Pod rule and the Job autogen rule) | `Pod`/`Job` named `node-collector-*` in `trivy-system` | The Trivy Operator node-collector sets `hostPID: true` and mounts node config read-only. It is not privileged, drops all capabilities and uses a trusted image, so hostPID is the only exemption it needs. See `docs/architecture/trivy.md`. |
| `tetragon-agent` | `deny-host-namespaces`, `restrict-sys-admin`, `deny-privileged-containers` | the `tetragon` DaemonSet and the Pods it owns, in `tetragon` | Tetragon (network IDS phase 4b, `stacks/tetragon`) loads eBPF programs on every node: host network, `SYS_ADMIN` and related capabilities, and a privileged `mount-bpf-fs` init container that mounts bpffs on the host. The agent container itself is not privileged. Watch-only: no enforcement actions. The operator Deployment and anything else in the namespace stay enforced. |

**Namespace `island` is excluded from `deny-host-namespaces` only** (2026-12-21, ADR-0053). During a Maintenance window, `island-postgres`, `island-garage`, `island-redis`, `island-proxy` and the tunnel connectors run with `hostNetwork` on `dell-worker`. They listen on the node IP, or on `127.0.0.1` for the proxy, so their data path avoids Calico and kube-proxy while the API server is off. The policy takes the shared exclude list plus `island`. `deny-privileged-containers`, `restrict-sys-admin` and `require-trusted-registries` keep the shared list, so island pods stay under them. Terraform owns the namespace (`stacks/opportunistic-nodes/island.tf`); it is empty outside a window.

The trusted-registry list also allows `mirror.gcr.io/aquasec/*` for the Trivy Operator, Trivy server and scan-job images (scoped to the `aquasec` path, not all of `mirror.gcr.io`).

Cosign `verify-images` is **deferred** beyond wave 1 — needs image-signing infrastructure (Sigstore / cosign + KMS) before it can enforce meaningfully.

#### Node sysctl posture (`allowedUnsafeSysctls`)

Kubelet on the general worker nodes (node2–node5) allows exactly ONE unsafe
sysctl: **`net.ipv4.ip_forward`** (Viktor-approved 2026-07-25, infra#81). Nodes
otherwise allow zero unsafe sysctls. A pod opts in per-pod via
`securityContext.sysctls`; the sysctl is **network-namespaced**, so it affects
only that pod's own netns — never the host or other pods — and Kyverno still
blocks privileged / host-namespace pods (no Kyverno policy touches sysctls).
Needed by the `proxy` shared per-country NordVPN gateway + Headscale exit nodes,
which FORWARD foreign-origin traffic onto gluetun's `tun0` (impossible without
`ip_forward=1` in the pod netns; the runtime mounts `/proc/sys` read-only, so it
cannot be set at runtime even with `NET_ADMIN`). Declared in
`playbooks/k8s-node-tuning.yml` as `kubelet_allowed_unsafe_sysctls` on all six
nodes. The playbook is applied by hand; what runs hourly is
`scripts/k8s-node-drift-check`, which reports divergence and does not repair it
(corrected 2026-09-05, code-yypr — this paragraph previously said the playbook
itself was reconciled hourly, and nothing scheduled it). The one-shot
`modules/create-template-vm/k8s-node-post-join-tune.sh` that previously owned it
ran once per node with nothing re-applying it, so `kubeadm upgrade node` erased
the key cluster-wide in July 2026; that script is deleted as of 2026-09-03.

Verified live on 2026-09-03 via each kubelet's `/configz`: master, node1 and
node2 each report exactly `['net.ipv4.ip_forward']`, and
`scripts/check-node-kubelet-tune` reports all six nodes carrying the full
declared tune. Two properties of the reconciler are worth knowing before relying
on it as a control. This key is **unioned**, not pinned (`current + declared |
unique | sort`), so the playbook guarantees `net.ipv4.ip_forward` is present but
will not remove an unsafe sysctl added out of band. Detect that case with
`scripts/check-node-kubelet-tune`. The playbook also writes the
file without restarting kubelet, so a change to this list takes effect at the
node's next reboot rather than when the playbook runs.

#### Operational Policies

| Policy | Purpose | Mode |
|--------|---------|------|
| `inject-priority-class-from-restart-group` | Set pod priorityClass from the namespace restart-group label (ADR-0066) | Enforce (CREATE only) |
| `require-priority-class-of-restart-group` | Refuse a pod or template that names another class than its restart group's, except `system-*` | Enforce (CREATE only) |
| `inject-ndots` | Set DNS `ndots:2` for faster lookups | Enforce |
| `sync-tier-label` | Propagate tier label to child resources | Enforce |
| `goldilocks-vpa-auto-mode` | Disable VPA globally (VPA off) | Enforce |

### Anti-AI Scraping (3 Active Layers) (Updated 2026-04-17)

Enabled by default via `ingress_factory` module. Disable per-service with `anti_ai_scraping = false`.

Active middleware chain: `ai-bot-block` (ForwardAuth) + `anti-ai-headers` (X-Robots-Tag). The `strip-accept-encoding` and `anti-ai-trap-links` middlewares were removed in April 2026 due to Traefik v3.6.12 Yaegi plugin incompatibility with the rewrite-body plugin.

#### Layer 1: Bot Blocking (ForwardAuth)

- `ai-bot-block` middleware forward-auths to the `bot-block-proxy` openresty
  service (`stacks/traefik/modules/traefik/main.tf`) — the bot-check hop before
  the backend.
- **Currently a no-op (allow-all).** `poison-fountain` is intentionally scaled
  to 0, so `bot-block-proxy`
  short-circuits `/auth` to `return 200 "allowed"` instead of proxying to an
  absent upstream. Same effective behaviour as the previous `proxy_pass` +
  `error_page 5xx=200` fail-open, minus the ~51k/hr upstream-connect error logs
  and per-request connect latency it generated (cleaned up 2026-06-05, found via
  Loki). The Deployment carries `configmap.reloader.stakater.com/reload` so
  config changes actually reload openresty (it does not hot-reload on its own).
- **To re-enable real bot-blocking**: restore the `upstream poison_fountain` +
  `proxy_pass http://poison_fountain;` block in the `bot-block-proxy-config`
  ConfigMap (git history) and scale `poison-fountain` up. It then forward-auths
  bot checks (User-Agent / patterns) and tarpits known AI scrapers, fail-open if
  poison-fountain is down.

#### Layer 2: X-Robots-Tag Header

- HTTP response header: `X-Robots-Tag: noai, noindex, nofollow`
- Instructs compliant bots to skip content
- Lightweight, no performance impact

#### ~~Layer 3: Trap Links~~ (REMOVED)

Removed April 2026. The rewrite-body Traefik plugin used to inject hidden trap links broke on Traefik v3.6.12 due to Yaegi runtime bugs. The companion `strip-accept-encoding` middleware was also removed.

#### Layer 3 (formerly 4): Tarpit / Poison Content

- `poison-fountain` exists as a standalone service at `poison.viktorbarzin.me` but the serving Deployment is **scaled to 0** (replicas=0). Its 6-hourly content fetch is a Loop (task `fetcher`) in the same pod, so it is dormant too; the cache on NFS keeps the last documents for when it is re-enabled.
- When running: serves AI bots extremely slowly (~50 bytes / 0.5s tarpit drip)
- The Loop task `fetcher` caches new poison documents every 6 hours
- Trap links are no longer injected into real pages, but bots that discover `poison.viktorbarzin.me` directly would get tarpitted and poisoned

**Implementation**: See `stacks/poison-fountain/` and `stacks/traefik/modules/traefik/{middleware.tf,main.tf}` (traefik moved from the platform stack to its own `traefik` stack)

### Audit Logging & Anomaly Detection (Wave 1)

Beads epic: `code-8ywc`. **Status: partially live as of 2026-05-18.**

| Item | State |
|---|---|
| W1.2 Vault `file` audit device | **LIVE** — `vault_audit.file` in `stacks/vault/main.tf:287`, writing to `/vault/audit/vault-audit.log` on `proxmox-lvm-encrypted` PVC |
| W1.2 Vault `x_forwarded_for_authorized_addrs = 10.10.0.0/16` | **LIVE** — applied via `tg apply -target=helm_release.vault` on 2026-05-18; all 3 vault pods restarted cleanly |
| W1.2 Vault audit log shipping to Loki | **LIVE** — `audit-tail` sidecar in vault pods + Alloy DaemonSet ships to Loki with `container="audit-tail"`. Verified via `{namespace="vault",container="audit-tail"}` LogQL query. |
| W1.1 K8s API audit policy + shipping | **LIVE** — kube-apiserver audit policy configured at Metadata level, writing `/var/log/kubernetes/audit/audit.log`. Alloy DaemonSet tolerates the control-plane taint, tails that file, ships to Loki with `job=kubernetes-audit`. K2-K9 alert rules in Loki ruler. **Retention corrected 2026-09-01:** `--audit-log-maxage=30 --audit-log-maxbackup=10 --audit-log-maxsize=100`, and at ~415 MB/day the size cap rotates every 6-7 h, so on-node history is **~2.8 days**, not 7 and not 30. Loki holds 26 weeks (30 days until 2026-11-09). |
| W1.3 Source-IP anomaly rules (K9, V7, S1) | **LIVE** (K9, V7, S1). **S1 activated 2026-06-10** — the PVE host's log shipper (promtail, Alloy since 2027-01-01, `scripts/pve-alloy.alloy`) ships the journal to Loki; sshd auth lands as `job=sshd-pve` (the S1 data source). The same shipper carries snoopy `execve()` command audit as `{job="pve-journal", identifier="snoopy"}` (forensic, not alerting). Deployed because emo's agent was given root SSH to the host (shared key) — see `docs/architecture/monitoring.md` → "External host: pve". |
| W1.4 Kyverno security policies → Enforce | **LIVE** — 3 policies in Enforce mode with 35-namespace exclude list. |
| W1.5 Kyverno trusted-registries → Enforce | **LIVE** — explicit allowlist (15 registries + 6 DockerHub library bare names + 56 DockerHub user repos). Verified by admission dry-run: `evilcorp.example/malware:v1` BLOCKED, `alpine:3.20` and `docker.io/library/alpine:3.20` ALLOWED. |
| W1.6 Calico observe-phase (pilot: recruiter-responder) | **LOGGING STOPPED 2026-11-03** (the `Log` rule was removed from `wave1-egress-observe-tier34` to cut node-root disk writes on sdc; its `Allow` rule stays, so egress behaviour is unchanged). Was **LIVE** (2026-05-19) — GlobalNetworkPolicy `wave1-egress-observe-recruiter-responder` with rules `[action:Log, action:Allow]`. FelixConfiguration.flowLogsFileEnabled approach abandoned (Calico Enterprise-only field, rejected by OSS v3.26). Log action emits iptables LOG with prefix `calico-packet: ` → kernel → journald → Alloy → Loki. Verified: `{job="node-journal"} \|~ "calico-packet"` returns real packet metadata (SRC/DST/PROTO). Expand to more namespaces by adding to `namespaceSelector`. |
| W1.7 NetworkPolicy phased enforce | **ANALYSIS COMPLETE, RESCOPED, NOTHING ENFORCED** (2026-09-04) — full-window snapshot at `docs/architecture/wave1-egress-observation-2026-09-04.md`, read from 7.19M banked `calico-packet` lines by `scripts/egress-observation.py` (committed and re-runnable). Of the 101 tier 3+4 namespaces, 85 ran a pod in the week, 50 reached anything external, and 2 of those (`servarr`, `chrome-service`) account for 96% of the 9,822 external addresses. **Scope changed 2026-09-04:** Viktor declined default-deny egress across all 101 namespaces; W1.7 is now per-namespace and opt-in on a named handful. Recommended order: `learn` (2 GitHub SSH addresses), `ntfy` (zero external), `webhook-handler`, `kms`. `recruiter-responder` is no longer the pilot — it has run no pods for ~16 days and `stacks/recruiter-responder/main.tf:185` sets `replicas = 0`. Calico OSS v3.30.7 offers no `domains:` selector, so every allowlist is CIDR-based. `servarr` stays in Log+Allow indefinitely (BitTorrent P2P incompatible with static enforce). |

The block below documents the locked design.

Response model: **(I) Slack-only, daily skim.** All security alerts post to **`#alerts`** via Alertmanager (the `slack-security` receiver keeps its distinct `[SECURITY/<sev>]` title styling so security-lane alerts still stand out). The dedicated `#security` channel was abandoned (2026-06-25) — the shared `alertmanager_slack_api_url` incoming webhook's Slack app isn't a member of it, so a channel override there returns HTTP `404 channel_not_found`; everything consolidated to `#alerts`. No paging. Mean detection time accepted as ~12-24h; the design weight sits on prevention (Kyverno enforce, NetworkPolicy default-deny egress) rather than runtime detection.

#### Detection sources

| Source | Mechanism | Ships via | Loki job label |
|---|---|---|---|
| K8s API audit log | Custom audit policy on kube-apiserver, **corrected against live state 2026-09-01**: `get`/`list`/`watch` are dropped at `None` for **everything**, so there are no secret-read and no `exec`/`portforward` audit events; high-churn resources and probe URLs are dropped; every remaining create/update/patch/delete is logged at `Metadata` with `omitStages: [RequestReceived]`. Source of truth is the hand-deployed `scripts/k8s-apiserver-audit-policy.yaml` (**not** `stacks/infra` templating, which carries no audit config; the policy `stacks/rbac` writes is inert, see below). Measured volume: 74,060 events / 6 h, of which 0 reads, against 366,219 read requests served. | Alloy DaemonSet tails `/var/log/kubernetes/audit/audit.log` | `job=kubernetes-audit` |
| Vault audit log | `file` audit device on existing Vault PVC. Vault listener config sets `x_forwarded_for_authorized_addrs` trusting Traefik pod CIDR so `remote_addr` is the real client IP, not Traefik's. | Alloy tails audit log file | `job=vault-audit` |
| PVE sshd auth log | journald (`_SYSTEMD_UNIT=ssh.service`, `SYSLOG_IDENTIFIER=sshd-session`); Alloy relabels `identifier=~"sshd.*"` → `job=sshd-pve` | `alloy` systemd unit on Proxmox host (192.168.1.127), `scripts/pve-alloy.alloy` — **LIVE 2026-06-10** | `job=sshd-pve` |
| Calico flow log | `flowLogsFileEnabled: true` in Calico Felix config | Alloy (cluster-wide) | `job=calico-flow` (W1.6 only) |

#### Alert rules (16 total)

Routed via **Loki ruler → Alertmanager → the `slack-security` receiver, which posts to `#alerts`** (it keeps its `[SECURITY/<sev>]` title styling so security-lane alerts stand out there; the dedicated `#security` channel was abandoned 2026-06-25 — the shared webhook's Slack app isn't a member of it). Same handling path as existing infra alerts — silenceable in Alertmanager UI, history queryable, severity labels (critical/warning/info) carried in the alert.

**K8s API audit (K2-K9, 8 rules — K1 cluster-admin-grant intentionally skipped):**

| # | Event | Severity |
|---|---|---|
| K2 | ServiceAccount token used from outside cluster (sourceIPs not in pod CIDR or trusted LAN) | critical |
| K3 | Secret READ in `vault`, `sealed-secrets`, `external-secrets` namespaces by a non-allowlisted ServiceAccount | critical |
| K4 | Exec into a pod in `vault`, `kube-system`, `dbaas`, `cnpg-system` (excluding `me@viktorbarzin.me` + 1 break-glass SA) | warning |
| K5 | >5 deletes of `Pod`, `Secret`, or `ConfigMap` in 60s by any single actor (excludes legit bulk-deleters: kubelets, kube-system GC + namespace-controller, woodpecker CI — see runbook) | critical |
| K6 | `audit-log-path` flag or audit policy modified on kube-apiserver | critical |
| K7 | New ClusterRole created with `verbs: ["*"]` and `resources: ["*"]` | warning |
| K8 | Anonymous binding granted (any RoleBinding/CRB referencing `system:anonymous` or `system:unauthenticated`) | critical |
| K9 | Authenticated request where `user.username == "me@viktorbarzin.me"` AND `sourceIPs[0]` NOT in allowlist CIDRs | critical |

**Vault audit (V1-V7):**

| # | Event | Severity |
|---|---|---|
| V1 | Root token created | critical |
| V2 | Audit device disabled or modified | critical |
| V3 | Seal status changed (`sys/seal` write) | critical |
| V4 | Policy written or modified (allowlist Terraform-driven writes by source IP / token role) | warning |
| V5 | Authentication failure spike >10/min on any auth method | warning |
| V6 | Token created with policies different from parent (privilege escalation) | critical |
| V7 | Vault audit event where `auth.entity_id == <viktor-entity-id>` AND `remote_addr` NOT in allowlist CIDRs | critical |

**Host (S1):**

| # | Event | Severity |
|---|---|---|
| S1 | PVE sshd auth success from source IP NOT in allowlist | critical |

#### Allowlist — "expected source IPs" for K2, K9, V7, S1

| CIDR | Source |
|---|---|
| `10.0.20.0/22` | VLAN 20 (K8s cluster + main LAN) |
| `10.0.10.0/24` | VLAN 10 (devvm) — **K2/K9 only** (added 2026-07-06). The devvm legitimately uses ServiceAccount-token kubeconfigs against the apiserver (e.g. `chrome-service:emo-browser` doing `kubectl port-forward` for the shared headful Chrome). V7/S1 do **not** yet include it — add there too if devvm Vault-OIDC (`vault login`) or PVE-ssh from VLAN 10 becomes a normal workflow. |
| `192.168.1.0/24` | Proxmox host LAN + Sofia LAN (same RFC1918 block in both physical locations; cross-site traffic transits Headscale so the CIDR matches only on-LAN clients in either location) |
| K8s pod CIDR `10.10.0.0/16` | In-cluster pods talking to apiserver |
| K8s service CIDR `10.96.0.0/12` | Service-to-apiserver traffic |
| Headscale tailnet `100.64.0.0/10` | VPN-connected devices |

> **K2/K9 LogQL gotcha (fixed 2026-07-06).** `sourceIPs` in a K8s audit event is a JSON **array**. Loki's no-arg `| json` flattens nested *objects* but does **not** index arrays, so it never populated the `sourceIPs_0` label — it was always empty, and `sourceIPs_0 !~ <allowlist>` (empty ≠ allowlisted) matched **every** ServiceAccount event. K2 had been firing on all in-cluster controller traffic (~500–900 events/5min); it only surfaced when the same-day `loki.ruler → loki.rulerConfig` fix first let the ruler deliver alerts. Fix: explicit array extraction `| json sourceIPs_0="sourceIPs[0]"` + a `sourceIPs_0 != ""` guard. **V7 is unaffected** — it reads `request_remote_address`, a nested *scalar*, which auto-flatten handles. Any future rule matching an audit-log array element must use explicit extraction, never assume `<field>_0`.

**Policy: no public-IP access ever.** Vault, kube-apiserver, PVE sshd must transit a trusted LAN or Headscale. Anything else fires an alert.

**Former exception — break-glass SSH (2026-06-11 to 2026-12-23):** the public forward is closed since 2026-12-23; break-glass now goes over the Flint's WireGuard (next paragraph), and the Proxmox host's `:52222` sshd answers only on the LAN. The record of the exception: the Proxmox host's sshd listened on a WAN-exposed `:52222` (edge-router forward), **key-only**, trusting only a dedicated break-glass key (`Match LocalPort` → `authorized_keys.breakglass`), rate-limited (iptables hashlimit) + fail2ban. It is intentionally reachable from the public internet so it survives a cluster/tunnel outage with no dependency on the cluster — the one case the "must transit LAN/Headscale" rule cannot serve. Brute-force-proof (no password); the trade is Shodan-visibility. As-built: `docs/runbooks/breakglass-ssh.md`; rationale: `docs/plans/2026-06-11-breakglass-ssh-redesign-design.md`. (Replaced the 2026-05-30 port-knock variant, which was non-scannable but had a circular Vault dependency that caused a lockout.)

**Break-glass WireGuard (2026-12-15):** the Sofia Flint answers WireGuard on UDP 51830 itself (interface `bgwg`, `scripts/sofia-flint/provision.sh`). WireGuard sends nothing back to a packet without a valid peer key, so a scan sees a closed port. Peers get the Flint and its `lan` zone, which is the home LAN. The VLANs behind OPNsense are out of reach since ADR-0049 (2026-12-16): OPNsense's IPv4 WAN rules admit the home LAN `192.168.1.0/24`, not the tunnel's `172.31.254.0/24`, which the Flint does not masquerade. The phone's client config routes only 192.168.1.0/24 into the tunnel. It replaced the public `:52222` on 2026-12-23, step 7 of `docs/plans/2026-12-15-sofia-network-simplification.md`. A login over it arrives at PVE from `172.31.254.x` and fires `PVEsshLoginFromUnexpectedIP`, on purpose. Runbook: `docs/runbooks/breakglass-ssh.md`, "Break-glass WireGuard on the Flint".

**Two privileged footholds for the warm break-glass UI (2026-06-12):** the in-cluster `claude-breakglass` service (`breakglass.viktorbarzin.me`, warm case = devvm wedged, cluster healthy) holds one ed25519 key (Vault `secret/claude-breakglass/ssh_key`) authorising: (1) a `breakglass` user on the **devvm** with NOPASSWD sudo (`from="10.0.20.0/24"` — the Calico-SNAT node subnet); (2) a **PVE** `authorized_keys` entry pinned to `command="/usr/local/bin/breakglass-pve",restrict,from="10.0.20.0/24"` (the node subnet, from which pods arrive over the host's VLAN 20 leg since 2026-12-15; `192.168.1.2`, OPNsense's SNAT address until ADR-0049, left the list on 2026-12-23) that only runs the verbs `status|forensics|reset|stop|start|cycle` against VM 102. The key is reachable ONLY by the breakglass pod (own namespace, no Vault role, ESO-synced); the shared `claude-agent` pod's `terraform-state` Vault policy is explicitly DENIED `secret/claude-breakglass/*`. Reset is autonomous (the agent may fire it), forensics-first. Reachable via Authentik or the basic-auth fallback — LAN-routed, not WAN-exposed. Runbook: `docs/runbooks/breakglass-ui.md`; ADR: `claude-agent-service/docs/adr/0001-breakglass-security-architecture.md`.

**The boot watchdog's root key (2026-12-26, spec 008).** A third forced-command root key on PVE, beside `breakglass-pve`: the power watchdog's boot mode (`scripts/server_safe_poweroff`, on rpi-sofia) reaches the host as root with its own ed25519 key (comment `boot-watchdog@nas`, from where it was made; Vault `secret/boot-watchdog` `ssh_private_key` and `ssh_public_key`, on the Pi at `/etc/powercheck/boot-watchdog.key`, mode 600, owned by the `powercheck` user). Its `authorized_keys` line is `command="/usr/local/bin/boot-watchdog-pve",restrict,from="192.168.1.10,192.168.1.16"` (the Pi's wired and Wi-Fi addresses), declared in `playbooks/tasks/pve/boot-watchdog.yml` with `lineinfile`, so the task leaves every other line as it is. The wrapper allows the host's boot ID and uptime; the boot VMs and their status; `qm start`, `reset`, `resume` and an agent ping (ok, silent or unknown) of a boot VM (`onboot: 1`) only; read-only `kubectl get` of nodes, namespaces, Deployments, StatefulSets and pods (the ClusterRole `pve-boot-watchdog` in `stacks/proxmox-csi` gives the host's `pve-snapshot-admin` kubeconfig the nodes and namespaces); and the boot ID and errors of the current or previous boot's journal, without snoopy's command lines. It reads no pod logs, since its issues are public. It refuses anything else with exit 2 and logs every call to `/var/log/boot-watchdog-pve.log`, a refused command quoted on one line. Checked on 2026-12-26, from the NAS where it ran then: `qm list`, a command with `;`, `start 105` (not a boot VM) and a port forward are refused; the same key from the devvm gets `Permission denied`. Its Forgejo token (`secret/boot-watchdog` `forgejo_token`, user `viktor`, token name `boot-watchdog`) has the scope `write:issue` only; a repository write with it gets 403. Every journal excerpt it puts in an issue, and every Slack post, passes the promtail redaction and patterns for passwords in URLs, secrets in JSON, YAML and env form, bearer tokens, known token prefixes and private keys (`redact.go`; a test fails when a replace stage of `scripts/pve-promtail.yaml` is missing from it). Revoke: delete the line from root's `authorized_keys` and the token in Forgejo, then `vault kv delete secret/boot-watchdog`.

**Viktor's Mac key and the infra stack's key are separate (since 2026-12-06).** Until then Vault `secret/infra#ssh_private_key` was the Mac's own private key, so the stack state and the public repo history held a key that was root on PVE and OPNsense. Now:

| Key | Private half | Authorised on | How to change it |
|---|---|---|---|
| Viktor's Mac, `~/.ssh/id_ed25519` (`viktorbarzin@viktorbarzin-mbp-m4-2026-12-06`) | the Mac only, never Vault | OPNsense root (`playbooks/files/opnsense/authorized_keys.yml`), devvm wizard (Vault `secret/devvm-authorized-keys#wizard`, exclusive), GitHub; by hand: PVE root (`/root/.ssh/authorized_keys` and `/etc/pve/priv/authorized_keys`), wizard on k8s-master and k8s-node1 to node3, root on the registry VM, pi on rpi-sofia, Synology `Administrator`, the HA SSH add-on options on ha-sofia and ha-london, `/etc/dropbear/authorized_keys` on the London Flint and Valchedrym (the `:2222` OpenSSH reads it too) | the playbook or Vault path where one exists, otherwise edit the file on the host |
| infra stack automation (`infra-stack-automation@pve-2026-12-06`) | Vault `secret/infra#ssh_private_key`, public half in `ssh_public_key` | PVE root only, with `from="10.0.20.0/24,10.0.10.10"` (the nodes, where CI runs, over the host's VLAN 20 leg; the devvm, which reaches the host with its own address since ADR-0049; `192.168.1.2`, OPNsense's SNAT address before that, left the list on 2026-12-23), no forwarding; the line is declared in `playbooks/pve-host.yml` (tag `vlan-keys`) from the Vault field | `stacks/infra` reads it for the `create-template-vm` provisioners; replace the Vault field and run the playbook |

#### Why no canary tokens

Original plan included canary tokens (fake K8s Secret, Vault KV path, PVE file, sinkhole hostname). Rejected because Viktor routinely greps `secret/viktor` (135 keys) and lists `kubectl get secret -A` — any read-trigger canary self-fires. Use-based canaries (zero-RBAC SA tokens with audit alerts on use) were also considered but rejected in favor of cleaner source-IP anomaly detection (K9, V7) on REAL tokens — same threat model, no fake-token operational burden.

#### Why no K1 (cluster-admin grant detection)

Viktor opted out. Gap covered indirectly by K7 (new `*,*` ClusterRole created), K8 (anonymous binding), and K3 (secret read on Vault namespace) — most attacker progressions toward cluster-admin trigger one of these.

#### IOPS / disk-wear

Custom audit policy reduces volume ~80-90% vs default Metadata-everywhere. Loki tuned for fewer larger chunks: `chunk_target_size: 1.5MB`, `chunk_idle_period: 30m`, snappy compression. Retention: security streams get the cluster-wide 26 weeks (since 2026-11-09; there was never a separate 90d rule for them, despite what this line said until then). Net estimate: ~1-2 GB/day additional disk writes after tuning.

### Who reached the Kubernetes API (design step 4, 2026-09-01)

Terraform-owned and inert until a human performs the control-plane step. Runbook:
`docs/runbooks/apiserver-oidc-agent-identity.md`; design:
`docs/plans/2026-09-01-service-identity-and-request-attribution-design.md`.

Starting point, measured: the apiserver already carries
`--authentication-config=/etc/kubernetes/pki/auth-config.yaml` with two OIDC
issuers (`kubernetes` for kubelogin, `k8s-dashboard`), Terraform-managed in
`stacks/rbac/modules/rbac/apiserver-oidc.tf` and byte-identical to the node. In
24 hours there were **zero** OIDC-authenticated audit events, while the shared
kubeadm admin certificate produced 116 mutating events in a 1-hour sample. Every
human, agent session and cron job on the devvm shares that certificate, so all
of them record the same `credential-id X509SHA256=7a03b1f4…0616` and the audit
log cannot tell them apart.

What landed:

| Piece | Where | State |
| --- | --- | --- |
| `kubernetes-agent` Authentik app + public PKCE provider | `stacks/rbac/authentik-kubernetes.tf` | created on apply. No issuer list names it, so its tokens are rejected until the flag below is set |
| A third apiserver issuer mapping username and groups under the `agent:` prefix | `apiserver-oidc.tf`, `var.agent_oidc_enabled` | **default false.** With it off the rendered config is byte-identical to the live file (sha256 `bdefc260…97e16`), so the SSH provisioner's trigger does not move and an apply leaves the control plane alone |
| Group-keyed ClusterRoleBindings for `kubernetes-*` and `agent:kubernetes-*` | `oidc-group-bindings.tf` | created on apply; granted nobody anything new on the day they landed |
| The live `kubernetes` OIDC app, adopted into Terraform | `authentik-kubernetes.tf`, `var.manage_kubernetes_oidc_app` | **default true since 2026-12-21.** Adopted with a plan of `2 to import, 0 to change`; the same apply added `offline_access`, so kubelogin gets a 30-day rotating refresh token |

Why a separate issuer rather than a second client: the audit event records
`user.username` and `user.groups` and not the issuer, so two clients on one
issuer both mint the same email and stay indistinguishable. The per-issuer
prefix is what lands the distinction in the log, and it also means an agent
session matches only `agent:*` bindings, so it inherits no human's access. Agent
rows are bound read-only (`oidc-power-user-readonly`: cluster-wide
get/list/watch, no Secrets, no `pods/exec`).

The shared cluster-admin certificate stays as documented break-glass, since it
authenticates via `--client-ca-file` and so survives an Authentik outage.

### NetworkPolicy Default-Deny Egress (Wave 1 — observe-then-enforce, tier 3+4)

Beads: `code-8ywc` W1.6 + W1.7. **Status: planned.**

**Approach (γ): cluster-wide observe-then-enforce.**

1. **Week 0:** Enable Calico flow logs cluster-wide. Apply a GlobalNetworkPolicy with selector `tier in {tier-3, tier-4}`, `action: Log` (no Deny). Ship flow logs to Loki.
2. **Week 1:** Build per-namespace egress allowlist from observed traffic. Common allowlist module `tier3_egress_baseline` covers DNS, NTP, internal Vault/ESO/Authentik, Brevo SMTP, Cloudflare API, OAuth providers. Per-namespace add-ons for service-specific external destinations.
3. **Week 2-3:** Apply default-deny + allowlist per-namespace, starting `recruiter-responder` (smallest egress footprint — local llama-cpp). Watch 24-48h per namespace, iterate. Roll out 3-5 namespaces/day.

**Scope exclusions:** tier 0/1/2 namespaces (defer to wave 2), 31 critical infra namespaces (same exclude list as Kyverno).

**DNS handling:** Calico GlobalNetworkPolicy supports domain-based rules via the `domains:` selector which queries CoreDNS internally. Static IPs reserved for fixed-IP services (Brevo SMTP relay).

**Known risks:**
- Rare-event misses: a Sunday-only CronJob's egress won't appear in 7 days of flow logs. Mitigation: extend observation to 2 weeks for namespaces with weekly CronJobs.
- Mass-rollout cascade: the 26h March 2026 outage (memory id=390) was a mass-change cascade. Mitigation: phased per-namespace with health-check pauses, similar to the 2026-05-17 Keel phased rollout (memory id=1972).

#### Deriving the per-namespace egress allowlist from the edge trail (Wave 1 W1.7)

The durable **east-west flow trail** (below) is now the preferred data source for
the *internal* (namespace-to-namespace) half of each Wave-1 egress allowlist —
faster and identity-stamped vs the original iptables-`LOG`→journald→Loki path
(ADR-0014: "Enforcement gains a better data source"). The unique observed
namespace pairs live in CNPG DB `goldmane_edges`, table `edge` (which since
2026-09-01 also carries workload, endpoint type, destination Service and port). To
derive the
namespaces a source is observed talking to (the `allow` set that seeds its
NetworkPolicy):

```sql
SELECT DISTINCT dst_ns FROM edge WHERE src_ns='<ns>' AND action='allow' ORDER BY dst_ns;
```

The full SQL recipe (whole-cluster matrix, deny sanity-checks, the ≥7-day
observation caveat) is in
[runbooks/goldmane-flow-trail.md → Deriving the Wave-1 egress allowlist](../runbooks/goldmane-flow-trail.md#deriving-the-wave-1-egress-allowlist-from-the-edge-table-infra-62).
**External / public-internet egress is NOT in this table** (a destination with no
namespace is normalised to the sentinel `dst_ns = '-'`, which records that a
namespace egressed off-cluster but never to where) — for those destinations keep
using the Calico flow-log observation (the W1.6 snapshot,
`wave1-egress-observation-2026-09-04.md`, read by
`scripts/egress-observation.py`). This feeds the
existing observe-then-enforce effort (beads `code-8ywc`); **enforce-flips remain
out of scope** of the trail — it is observe-and-derive only.

### East-west flow observability (Goldmane / Whisker + edge trail) (ADR-0014)

The "who-talks-to-whom" data plane that succeeds raw iptables-`LOG` lines (which
carried no identity). **Service identity = the workload's namespace** (primary),
refined by a `service-identity` label in the few multi-Service namespaces
(`monitoring`, `kube-system`, `dbaas`). End-to-end trail, three layers:

1. **Calico Goldmane + Whisker** (`calico-system`) — Goldmane aggregates
   identity-stamped flows (ns/pod/workload/labels + allow-deny + policy-trace)
   streamed from Felix over gRPC into a **~60-min in-memory ring buffer** (no
   etcd/API writes — the etcd-cost constraint that drove the design). **Whisker**
   is its live web UI at `whisker.viktorbarzin.me` (Authentik-gated,
   `auth = "required"` — Whisker has no own login; the Calico policy
   `calico-system.allow-traefik-whisker` in the operator's `calico-system` tier
   lets Traefik past that tier's default deny). The ring buffer is
   **not** a trail (lost on Goldmane restart). Enabled via operator CRs in
   `stacks/calico/main.tf`; reversible toggle (Goldmane is OSS tech-preview).
2. **`goldmane-edge-aggregator`** (`stacks/goldmane-edge-aggregator`) — streams
   Goldmane's gRPC `Flows.Stream` over **mTLS** and upserts the per-workload edge
   set into CNPG DB `goldmane_edges`: source and destination workload, their
   namespaces and endpoint types, the destination Service and port, and the action
   (**widened 2026-09-01**; before that it was namespace pairs alone). Dropped, and
   counted by reason: flows where both ends are workloads in the **same namespace**,
   and flows where an end carries no identity at all. **Node, network-set and
   internet flows are kept** — the drop test is on endpoint type, not on string
   equality of the two namespaces, which also matched (and deleted) any flow with
   a non-workload end at BOTH ends, since Goldmane labels such an end `-`.
   Measured 2026-09-01: that deleted class is currently empty (0 of 2,168 live
   flows, because no HostEndpoints are defined), so the type test guards a class
   that appears once they are. The immediate gain is the other half — 1,116 of
   those 2,168 flows (51%) touch an external address and now carry a port, a
   workload and an endpoint type where they carried a bare namespace pair. Aggregation is per workload, not per
   pod: pod names churn on every restart, and Whisker serves live per-pod detail.
   Since 2026-11-10 that includes bare pods: a verify runner pod is named by its
   `verify/stack` label and pool or one-off pods lose their generated ids
   (`chrome-worker-042a1115` → `chrome-worker`), so a recurring job is one edge. The mTLS
   client cert **reuses the operator's Tigera-CA-signed `whisker-backend-key-pair`**
   (Goldmane verifies CA-chain only, not identity) rather than copying the CA
   private key into TF state. An ExternalSecret on a Kubernetes-provider
   SecretStore copies it, so an operator rotation reaches the aggregator within
   an hour, with no apply.
3. **`goldmane-edges-digest`** CronJob — posts first-seen edges daily to
   **`#alerts`** (reuses the alert-digest webhook). All Slack now consolidates to
   `#alerts`; the `#security` channel was abandoned 2026-06-25 because that
   webhook's Slack app isn't a member of it (a `#security` override 404s). See
   runbook.
4. **Service dependency graph** (ADR-0065) — the same aggregator serves the
   trail merged with two more edge kinds: **Declared Edges** from each stack's
   plan or state JSON and **Live Edges** from the cluster's PVs, ExternalSecrets
   and Ingresses (NFS, Vault, database and Authentik dependencies). CI writes
   both through the token-gated `PUT /v1/config-edges` after each master apply
   and each nightly drift-detection run; nothing polls. `GET /v1/graph` is served
   on `service-graph.viktorbarzin.me`, an internal-only host
   (`dns_type = "internal"` plus `traefik-home-lans-only`, no Authentik): the
   document is read-only topology with no credentials. A Declared Edge with no
   Live Edge, or the reverse, is Edge drift in the nightly drift report. Readers:
   `homelab edges --dependents`, the alert-fixer prompt, and a PreToolUse hook
   that ships switched off until its eval passes. Details:
   [runbooks/goldmane-flow-trail.md → Service dependency graph](../runbooks/goldmane-flow-trail.md#service-dependency-graph-adr-0064).

The trail is **attribution-grade, not cryptographic** (reconstructs events in a
trusted cluster; cannot prove identity against a spoofing pod — accepted trust-model
limit; east-west stays plaintext, no mTLS between app pods). Health is covered by
the **`AggregatorDown`** + **`DigestFailing`** alerts and cluster-health check #48
(see monitoring.md). Full as-built, query recipes, and troubleshooting:
[runbooks/goldmane-flow-trail.md](../runbooks/goldmane-flow-trail.md). Decision:
[ADR-0014](../adr/0014-service-identity-and-east-west-observability.md); glossary
`CONTEXT.md` → **Service identity**, **Goldmane / Whisker**.

### TLS & HTTP/3

**Traefik** handles TLS termination:
- HTTP/3 (QUIC) enabled for performance
- Automatic HTTP → HTTPS redirect
- cert-manager/certbot manages certificate lifecycle
- Let's Encrypt integration for automatic renewal

### Alias header names stripped on websecure (since 2026-10-09)

The `websecure` entrypoint sets `aliasHeadersStrategy = "delete"`
(`stacks/traefik/modules/traefik/main.tf`). Traefik removes any request header
whose name contains a character other than a letter, a digit or a dash, before
routing. That covers `_` and `.` as well as `! # $ % & ' * + ^ ` | ~`.
Hyphenated names such as `X-Forwarded-For` or `X-Authentik-Username` pass
through unchanged.

It closes CVE-2026-88879, where a header like `X_Authentik_Username` aliases
`X-Authentik-Username` and can get past header-based checks. The fix needs both
Traefik v3.7.12 or later and this setting: the fixed versions still default to
`keep`, which leaves the alias path open. It shipped with the chart 41.7.0
(v3.7.14) upgrade.

If a client or integration reports that a header with an underscore or a dot in
its name never reaches the backend, this setting is the reason. Rename the
header to use dashes rather than relaxing the strategy.

### Rate Limiting

Read from `stacks/traefik/modules/traefik/middleware.tf` on 2026-09-09. The
earlier text here described a `rate_limit` variable in requests per minute that
`ingress_factory` has never had, and per-service overrides for Immich and
Nextcloud that are not how either is configured.

**The shared `rate-limit` middleware**, auto-attached by `ingress_factory` to
about 115 ingresses:
- 10 requests/second average, burst 50. Traefik's `period` defaults to one
  second, so `average` is a per-second figure, not per-minute.
- Returns **429 Too Many Requests**.
- Keyed on `X-Real-Ip` since 2026-09-09, which makes it a genuine per-client
  limit. Before that it set no `sourceCriterion`, so Traefik keyed on the
  request's remote address; behind the cloudflared tunnel that is the
  cloudflared pod, and every external viewer of every proxied host shared one
  bucket.
- `rate-limit` is now a **chain**: the `real-ip` plugin runs first, then the
  limiter (`rate-limit-per-client`). The order matters. Reached before
  `real-ip`, the header extractor reads an empty value for every request and
  they all share one bucket again, with no error logged.
- Limits are per Traefik **pod**, and there are 3 replicas, so the effective
  ceiling is about 3x nominal. Traefik 3.7 can share buckets through Redis
  (`rateLimit.redis`); not adopted, because it puts Redis on the request path.

**Per-service limits** are separate Middleware resources or opt-outs, not a
variable on the shared one:
- `skip_default_rate_limit = true` detaches the shared limiter entirely.
  Immich, Nextcloud's ingresses, Authentik, tripit, health, actualbudget,
  dawarich, android-emulator, prometheus and tv use it, mostly because
  parallel asset loads or sync clients exceed 10/s legitimately.
- `f1-rate-limit` (200/2000, also keyed on `X-Real-Ip`) fronts tv, where
  HLS makes one request per video segment.

**What a per-client limit cannot do**: catch a crawl that sends one request
from each of many addresses. 1,993 distinct addresses making a single request
each never fill any per-client bucket. That shape is handled by
`viktor/distributed-crawl-range` in CrowdSec (see below).

**Retry Middleware**:
- 2 attempts max
- 100ms delay between retries
- Applied after rate limiting
- Handles transient backend errors

### Fallback Proxies

**Authentik Fallback**:
- If Authentik down, falls back to basicAuth
- Prevents total service outage during IdP maintenance
- Temporary credentials stored in Vault

**Poison-Fountain Fallback**:
- If anti-AI service down, allows all traffic
- Fail-open prevents blocking legitimate users
- Monitors for service health, auto-recovers

### Workstation lobby identity boundary (2026-09-11)

The terminal lobby's backends run on the devvm, not in the cluster, so the
controls above do not reach them: Traefik's middleware chain, the CrowdSec
plugin and the per-node nftables bouncer all sit on the k8s nodes.

Each lobby service takes its user from an identity header (`TL_AUTH_HEADER`,
`X-Authentik-Username` here) and binds every interface, because the proxy that
sets that header is on another host. Measured 2026-09-11, with `TL_PROXY_SECRET`
unset and no packet filter on the box, a request to any of those ports was
treated as whichever user it named. Reaching them needed the LAN, one of the
WireGuard tunnels, Headscale, or another account on the box. The firewall,
pfSense then and OPNsense since 2026-11-10, default-denies inbound IPv6 and passes only 80, 443, 25, 465, 587, 993 and 51821
to the tunnel endpoint, so the internet was never a path.

Two controls now stand between the ports and an identity, split because the
services differ in what they can check:

| port | service | control |
|---|---|---|
| 7683, 7684, 7685, 7686, 7688 | clipboard-upload, tmux-api, session-events, file-api, skills-api | require `X-TL-Proxy-Secret`, which only Traefik sends |
| 7681 | ttyd | `table inet devvm_lobby` in nftables: from other hosts, the Traefik node addresses only; from the box itself, only sockets owned by `wizard`, `breakglass` or `root` |

ttyd reads one identity header and has nowhere to check a second, which is why
it gets the filter rather than the secret. The address check alone let every
account on the box through, since loopback and the box's own address are
admitted: on 2026-11-15 another account got a 200 from ttyd with a forged
header. The `output` chain now matches the calling socket's owner (`meta
skuid`). The same chain closes the iOS rig on 127.0.0.1:8102, which checks
nothing, to all but the admins, and each user's T3 server to all but its owner,
the admins and `t3-dispatch`. ttyd also admits root: terminal-lobby's
postinst runs as root and probes ttyd on loopback to verify each release, and
with root reset the package could not finish configuring (infra#195). Only the
admins are in the docker group since 2026-11-15, and root can remove the table
anyway, so leaving root out protected nothing. The T3 servers admit root for
the same reason: t3-watchdog probes them as root on
loopback, and with root reset the watchdog took every serve for dead and
restarted it every ~20 min. The rig still refuses root.

The same chain logs, since 2026-11-15, each new connection from an account other
than the admins to a private address outside a short list (Traefik, Forgejo SSH,
Postgres, beads, adb, DNS, the API server, the registry caches): chain
`nonadmin_egress`, prefix `devvm-egress-nonadmin`, read with `journalctl -k`.
It drops nothing yet; the plan is to drop the same set after 7 days of logs. Both halves of the secret read Vault
`secret/terminal-lobby` → `proxy_secret`: Traefik through the `tl-proxy-secret`
middleware in `stacks/terminal`, the box through `playbooks/devvm.yml`. Rotating
it means writing that key and re-running both, and the stack has to go first, or
the box will demand a header the proxy has not started sending.

Two notes for anyone editing the nftables side. The table is deliberately its
own, and nothing there may call `flush ruleset`: iptables on the devvm is
iptables-nft, so docker's live filter and nat rules share the same ruleset and a
global flush takes container networking with it. And the devvm runs no CrowdSec
firewall-bouncer, so `table inet devvm_lobby` is the only nftables table on the
box that anything here owns.

This is a boundary around who can become a user, not around what that user may
then do. The lobby and SSH share one tmux server on the devvm, so a session
arriving either way lands in the same pane with the same privileges by design.
Runbook: `docs/runbooks/breakglass-ssh.md`.

## Configuration

### Key Config Files

| Path | Purpose |
|------|---------|
| `stacks/crowdsec/` | CrowdSec LAPI, agent config + `whitelist.yaml` |
| `stacks/crowdsec/modules/crowdsec/firewall_bouncer.tf` | cs-firewall-bouncer DaemonSet (in-kernel nftables drop, direct hosts) |
| `stacks/rybbit/crowdsec_edge.tf` + `lapi_kv_sync.py` | Cloudflare IP-List + WAF block rule + LAPI→CF sync CronJob (proxied hosts) |
| `stacks/kyverno/` | Kyverno deployment + policies |
| `stacks/poison-fountain/` | Anti-AI service + CronJob |
| `stacks/traefik/modules/traefik/middleware.tf` | Security middleware definitions (no longer includes a CrowdSec bouncer) |
| `stacks/platform/modules/ingress_factory/` | Per-service security toggles |

### Vault Paths

- **CrowdSec API key**: `secret/crowdsec/api-key` - LAPI authentication
- **BasicAuth fallback**: `secret/authentik/fallback-creds` - Emergency auth
- **TLS certificates**: `secret/tls/` - Certificate private keys
- **infra stack SSH key**: `secret/infra#ssh_private_key` - root on PVE for the template provisioners; a key of its own, not Viktor's

### Terraform Stacks

- `stacks/crowdsec/` - CrowdSec infrastructure
- `stacks/kyverno/` - Policy engine
- `stacks/poison-fountain/` - Anti-AI defense
- `stacks/platform/` - Traefik + middleware

### Per-Service Security Config

```hcl
module "myapp_ingress" {
  source = "./modules/ingress_factory"

  name      = "myapp"
  host      = "myapp.viktorbarzin.me"

  # Security toggles
  protected               = true   # Enable ForwardAuth
  anti_ai_scraping        = false  # Disable anti-AI (e.g., for public API)
  skip_default_rate_limit = true   # Detach the shared 10/s limiter
}
```

There is no `rate_limit` variable. The shared limiter is either attached (the
default) or detached with `skip_default_rate_limit`; a service needing a
different ceiling gets its own Middleware, as tv does.

### Kyverno Policy Example

The policies use the CEL types from `policies.kyverno.io/v1` (Kyverno 1.20 removes the `kyverno.io/v1` ClusterPolicy). Each one lives in `stacks/kyverno/modules/kyverno/policies/`. A trimmed version of `inject-ndots.yaml`:

```yaml
apiVersion: policies.kyverno.io/v1
kind: MutatingPolicy
metadata:
  name: inject-ndots
spec:
  failurePolicy: Ignore
  autogen:
    podControllers:
      controllers: []
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: [v1]
        operations: [CREATE]
        resources: [pods]
  matchConditions:
    - name: no-ndots-option
      expression: "!object.spec.?dnsConfig.?options.orValue([]).exists(o, o.name == 'ndots')"
  mutations:
    - patchType: JSONPatch
      jsonPatch:
        expression: >-
          !has(object.spec.dnsConfig) ?
            [JSONPatch{op: 'add', path: '/spec/dnsConfig', value: Object.spec.dnsConfig{options: [Object.spec.dnsConfig.options{name: 'ndots', value: '2'}]}}] : ...
```

`controllers: []` matters for JSONPatch mutations: MutatingPolicy generates pod-controller variants by default, and those variants keep the `/spec/...` paths, so they would patch the Deployment itself.

## Decisions & Rationale

### Why CrowdSec over ModSecurity?

- **Community threat intelligence**: Shared ban lists, crowdsourced attack detection
- **Easier management**: YAML scenarios vs complex ModSecurity rules
- **Better performance**: Lightweight Go agent vs resource-heavy Apache module
- **Active development**: More frequent updates, responsive community

### Why Audit-Only Security Policies?

- **Gradual rollout**: Identify violations without breaking existing workloads
- **Risk reduction**: Prevents policy bugs from blocking critical deployments
- **Better observability**: Collect violation metrics before enforcing
- **Selective enforcement**: Move to enforce mode per-policy after validation

### Why Multi-Layer Anti-AI Defense? (Updated 2026-04-17)

- **Defense in depth**: Each layer catches different bot types
- **Compliant bots**: Layer 2 (X-Robots-Tag) handles respectful crawlers
- **Persistent bots**: Tarpit makes scraping uneconomical
- **Poison content**: Degrades training data for bots that reach poison-fountain
- Layer 3 (trap links via rewrite-body) was removed due to Traefik v3 plugin incompatibility

### Why Fail-Open Mode?

- **Availability over security**: Homelab prioritizes uptime
- **Graceful degradation**: Single component failure doesn't cascade
- **Manual intervention**: Security incidents are rare, can handle manually
- **Layer redundancy**: If one layer fails, others still protect

### Why Pin CrowdSec/Kyverno Versions?

- **Breaking changes**: Both projects had breaking config changes in past
- **Controlled upgrades**: Test in staging before upgrading production
- **Stability**: Prevents auto-upgrade during outages
- **Rollback**: Easy to revert if upgrade causes issues

### Why HTTP/3 (QUIC)?

- **Performance**: Lower latency, better mobile performance
- **Connection migration**: Survives IP changes (mobile networks)
- **0-RTT**: Faster TLS handshake for repeat visitors
- **Future-proof**: Industry moving to HTTP/3

## Troubleshooting

### CrowdSec Blocking Legitimate IP

**Problem**: Legitimate user IP on ban list.

**Fix**:
1. Check LAPI decisions: `kubectl -n crowdsec exec deploy/crowdsec-lapi -- cscli decisions list --ip <IP>`
2. Remove ban: `kubectl -n crowdsec exec deploy/crowdsec-lapi -- cscli decisions delete --ip <IP>`
   — HTTP recovers within one 30s poll of the Traefik bouncer (measured at 33s on
   2026-08-18), and the in-kernel drop clears as soon as `cs-firewall-bouncer`
   reconciles. No Cloudflare step is involved any more; up to 2026-08-18 this was
   the slow part, bounded by a ~72h floor on Lists writes.
3. Whitelist if needed: the `crowdsec-whitelist` configmap in
   `stacks/crowdsec/modules/crowdsec/main.tf` (RFC1918 + tailnet + internal CIDRs
   are already there, so scenarios never *generate* a decision for an internal
   client). Note what that does not cover: it is a parser-stage whitelist, so a ban
   added by hand with `cscli decisions add` **is** enforced against an internal
   address, in-kernel on every node. Editing the configmap also needs the
   `crowdsec-agent-logs` Deployment restarted (subPath mount); Terraform does it through the checksum annotation.

### Kyverno Policy Blocking Deployment

**Problem**: Pod creation fails with policy violation.

**Fix**:
1. Check policy reports: `kubectl get policyreport -A`
2. Verify the policy has `failurePolicy: Ignore` (every policy except `crowdsec-agent-idempotent-register`). A refusal that names a `kyverno.svc-fail-finegrained-*` webhook while Kyverno is down is that Fail policy working as designed.
3. If blocking, switch the policy to audit: set `validationActions: [Audit]` in `stacks/kyverno/modules/kyverno/policies/<policy>.yaml` and apply the stack
4. Investigate root cause, fix workload or update policy

### Anti-AI Service Down, Traffic Blocked

**Problem**: anti-AI ForwardAuth (`ai-bot-block`) blocks traffic. With `bot-block-proxy` as a no-op allow-all (poison-fountain scaled to 0) this should not happen; if it does, `bot-block-proxy` itself is unreachable (Traefik ForwardAuth fails **closed** when the auth server is down).

**Fix**:
1. Check `bot-block-proxy` pods are Ready: `kubectl get pods -n traefik -l app=bot-block-proxy` (2 replicas; critical-path forward-auth target).
2. Inspect/restart: `kubectl rollout restart deployment/bot-block-proxy -n traefik`. Config lives in the `bot-block-proxy-config` ConfigMap (`stacks/traefik/modules/traefik/main.tf`); changes auto-reload via the `configmap.reloader.stakater.com/reload` annotation.
3. Temporary disable: Set `anti_ai_scraping = false` in `ingress_factory` for affected services.
4. **Only conditional writes fail with 412** (Nextcloud desktop "Precondition Failed" on an existing file, CalDAV edits): the Traefik access log shows `DownstreamStatus 412` with `OriginStatus 0`, and `bot-block-proxy` logs `GET /auth ... 412`. forwardAuth copies the client's `If-Match` / `If-Unmodified-Since` onto the auth request and nginx judges them against its own 200. The `/auth` location clears those headers in `access_by_lua_block`, which only runs if the response comes from a content handler; a `return` directive skips it. Check: `printf 'GET /auth HTTP/1.0\r\nIf-Match: "x"\r\n\r\n' | nc 127.0.0.1 8080` inside a `bot-block-proxy` pod must answer 200.

### Rate Limit Too Aggressive

**Problem**: Legitimate users getting 429 errors.

**Fix**:
1. Check Traefik logs for rate limit hits: `kubectl logs -n traefik -l app=traefik | grep 429`
2. Confirm the router's chain includes `traefik-real-ip` ahead of
   `traefik-rate-limit`: `kubectl get ingress <name> -n <ns> -o jsonpath='{.metadata.annotations.traefik\.ingress\.kubernetes\.io/router\.middlewares}'`.
   `real-ip` is inside the `rate-limit` chain, so it is there by default; a
   hand-rolled ingress referencing `rate-limit-per-client` directly would key
   every request on an empty value and share one bucket.
3. Detach the shared limiter for that service:
   `skip_default_rate_limit = true` in `ingress_factory`, or give it its own
   Middleware with a higher `average`/`burst` (the `f1-rate-limit` pattern).
   There is no `rate_limit` variable to raise.
4. Apply: `scripts/tg apply` from the stack directory, or push and let CI apply.

### HTTP/3 Not Working

**Problem**: Browser shows HTTP/2, not HTTP/3.

**Fix**:
1. Verify Traefik HTTP/3 enabled: `kubectl get cm traefik-config -o yaml | grep http3`
2. Check UDP port 443 accessible: `nc -u <public-ip> 443`
3. Browser support: Use Chrome/Firefox dev tools, check Protocol column

### TLS Certificate Expired

**Problem**: Browser shows certificate expired.

**Fix**:
1. Check cert-manager: `kubectl get certificate -A`
2. Force renewal: `kubectl delete secret <tls-secret> -n <namespace>`
3. cert-manager will auto-renew within 5 minutes
4. If fails, check Let's Encrypt rate limits

### Traefik Retry Loop

**Problem**: Backend logs show duplicate requests.

**Fix**:
1. Check retry middleware config: Should be 2 attempts max
2. Verify backend isn't returning transient errors: Check for 5xx responses
3. Disable retry for specific service: Remove retry middleware from `ingress_factory`

### Poison Content Not Serving (Updated 2026-04-17)

**Problem**: Bots not receiving poisoned content on `poison.viktorbarzin.me`.

**Note**: Poison content is no longer injected into real pages (rewrite-body removed). It is only served directly via the `poison.viktorbarzin.me` subdomain.

**Fix**:
1. Verify CronJob running: `kubectl get cronjob -n poison-fountain`
2. Check logs: `kubectl logs -n poison-fountain -l app=poison-fountain`
3. Manually trigger: `kubectl create job --from=cronjob/poison-content manual-poison`

## Related

- [Authentication & Authorization](./authentication.md) - Authentik, OIDC, ForwardAuth
- [Networking](./networking.md) - Ingress, DNS, load balancing
- [Monitoring](./monitoring.md) - Prometheus, Grafana, alerting
- [CrowdSec Runbook](../runbooks/crowdsec.md) - CrowdSec operations
- [Kyverno Policy Management](../runbooks/kyverno.md) - Policy authoring and troubleshooting
