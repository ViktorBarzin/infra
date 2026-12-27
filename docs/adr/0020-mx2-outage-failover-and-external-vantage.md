# mx2 becomes the external vantage: status page, outage error UX via a Cloudflare Worker, and edge-unreachable alerting

**Status: Accepted (2026-07-08)** — implementation in flight the same day: VM
tenants in `stacks/backup-mx/cloud-init.yaml.tftpl`, Worker + DNS records in
`stacks/cloudflared/`, in-cluster probe/alert in `stacks/monitoring/`; the live
VM was hand-converged 2026-07-08 with every change mirrored into cloud-init.
Runbook: [`backup-mx.md`](../runbooks/backup-mx.md) § "Status page / failover
tenants".

When the homelab is down, visitors get the worst possible story. The ~100
Cloudflare-proxied hosts serve Cloudflare's raw **530 / error 1033** (tunnel
unreachable) — a page that looks like Cloudflare broke, with no hint the outage
is known or temporary — and the ~35 grey-cloud hosts just time out. The
in-cluster error-pages middleware (tarampampam,
`stacks/traefik/modules/traefik/error-pages.tf`) owns themed 5xx/404s but sits
BEHIND Traefik, so in exactly this failure class — requests never reach
Traefik — it serves nothing. There is no status page to point anyone at:
`status.viktorbarzin.me` has been dormant since the Uptime-Kuma→GitHub-Pages
pusher was disabled (2026-05-26). And nothing external notices: ALL monitoring
probes run in-cluster, inside the failure domain they watch — the 2026-06-27
pfSense egress outage alerted on nothing, and the egress probes added after it
still die with the cluster they run in. Meanwhile ADR-0019 left an approved,
reusable external asset idle outside mail outages: **mx2** (OCI Always-Free
`E2.1.Micro`, reserved IP `92.5.132.215`, Frankfurt) — a box whose whole point
is being up when the homelab is not. `architecture/dns.md` has carried the
aspiration that genuine edge-path fidelity "is the job of a true external
vantage (ha-london)"; mx2 realizes it. Five moves, all decided 2026-07-08:

1. **`status.viktorbarzin.me` is revived, served FROM mx2.** gatus — YAML
   config codified in the `stacks/backup-mx` cloud-init, extending ADR-0019's
   disposability invariant to every tenant — behind nginx TLS (one certbot
   cert, **webroot mode**, SANs `mx2` + `status`). The DNS record moves
   proxied-CNAME → **grey-cloud A `92.5.132.215`**, so the page resolves and
   serves through a homelab + tunnel outage — the one moment it exists for.
   gatus probes **public hostnames only**: the page discloses nothing that is
   not already in public DNS.

2. **Proxied hosts get an outage page instead of raw 530s** — a free-plan
   Cloudflare Worker on `*.viktorbarzin.me/*` + the apex
   (`stacks/cloudflared/modules/cloudflared/worker_failover.js`). It is a
   passthrough `fetch` that intercepts ONLY fetch-error / 530 / 521–523
   responses, and only for GET/HEAD + `Accept: text/html` + non-WebSocket
   requests; everything else (APIs, uploads, websockets, non-HTML clients)
   passes untouched. On intercept it serves mx2's self-contained
   `/error.html` (edge-cached 60 s) as **HTTP 503 + `Retry-After`**, with an
   inline-HTML last resort if mx2 is unreachable too. It explicitly does
   **NOT** intercept 502/504 — those mean Traefik answered, and the
   in-cluster error-pages middleware owns app-level errors. Quota math
   (measured 2026-07-01..07 via CF GraphQL): the zone runs ≈20k requests/day
   (26k peak) against the free Workers cap of 100k/day, and the per-route
   request-limit failure mode is set to **FAIL OPEN** (bypass Worker →
   origin) — the quota cliff degrades to today's behaviour, never to a new
   outage.

3. **Edge-unreachable Slack alerting from mx2.** A gatus sentinel group
   watches the three edge paths — the Cloudflare-tunnel path (a proxied
   hostname healthy ⇔ cloudflared CONNECTED), the direct path (TCP to
   `mail.viktorbarzin.me:993`), and one direct HTTPS host — with
   **failure-threshold 3** before alerting. Per-service alerting stays with
   in-cluster Alertmanager (no double-paging); mx2 pages only for "the
   homelab is unreachable from the internet", the one alert the cluster
   cannot deliver about itself. The Slack webhook is **baked into the gatus
   config at provision time from Vault `secret/platform`** — mx2 cannot
   reach Vault mid-outage, so a runtime lookup is exactly the wrong
   dependency.

4. **WireGuard rider:** mx2's WG endpoint moves from the hardcoded
   `176.12.22.76` to **`vpn.viktorbarzin.me` + a re-resolve timer**.
   WireGuard resolves `Endpoint=` once; after a homelab WAN renumber the
   drain (and the box's management path) would dial a dead IP forever. The
   record itself is kept fresh from the homelab side (bead `code-dvla`,
   Consequences) — the Cloudflare API token stays in in-cluster Vault, never
   on mx2.

5. **A permanent synthetic test host, `test-failover.viktorbarzin.me`:**
   proxied CNAME → an all-zeros tunnel UUID, so the edge answers 530 for it
   ALWAYS. One `curl` verifies the whole Worker path end-to-end, any day,
   without touching production (drill in the runbook).

## Considered options

All verified as-of 2026-07-08:

- **Cloudflare Snippets** — the natural "small edge logic" product, but
  available on paid plans only. The Workers free tier covers this use.
- **Cloudflare Custom Error Pages for origin 5xx** — Enterprise-only AND
  they exclude 521/522, the exact origin-down codes this design exists to
  catch. Double disqualification.
- **Cloudflare Load Balancing failover pools** (origin pool falling over to
  mx2) — paid add-on; the account is hard-$0 (ADR-0019).
- **Automatic DNS flip of the ~35 grey-cloud records to mx2 during
  outages** — requires a Cloudflare API token on an internet-facing VM, plus
  hysteresis/flap logic whose success case is sending LIVE traffic (IMAP,
  WireGuard, …) to an error page. Rejected: the grey-cloud services'
  failover story is MX priority 20 for mail (ADR-0019) plus status-page
  visibility for the rest.
- **Second cloudflared tunnel replica on mx2** — replicas of a
  remotely-managed tunnel share config and are load-balanced, not
  prioritized: it would hairpin a share of live traffic through Frankfurt
  every normal day, and buy nothing during an outage (the origin behind the
  tunnel is down either way).
- **Uptime-Kuma on mx2** (familiar from the old status page) —
  UI-configured state violates the cattle/cloud-init invariant that keeps
  mx2 rebuildable, and it weighs ~200 MB against gatus' ~50 MB on a 1 GB box
  where mail has priority.

## Consequences

- **The Worker sits on the hot path of proxied traffic.** Contained by
  design: pure pass-through outside the narrow intercept set, FAIL OPEN on
  quota, inline-HTML last resort — the engineered worst case equals the
  status quo (raw 530s), never a new outage class.
- **UPDATE 2026-07-17 — coverage gap RESOLVED + quota fix (consolidation done).**
  The out-of-band `rybbit-analytics` Worker + its ~25 dashboard routes were
  retired, and this TF-managed `outage-failover` Worker took over their routes.
  So the apex + former rybbit hosts now DO get the outage page (gap closed).
  (The Rybbit head-injection was briefly folded into `worker_failover.js` then
  STRIPPED the same day — see the analytics note below.)
  **Trigger:** a plain `*.viktorbarzin.me/*` wildcard billed a Worker invocation
  on ROUTE MATCH for every proxied host — `terminal.viktorbarzin.me` (ttyd/WS)
  alone was ≈55% of zone traffic — driving the free 100k/day quota to 94.5% on
  2026-07-16. **Coverage model chosen (Viktor):** *wildcard minus carve-outs* —
  the Worker runs on the wildcard + apex EXCEPT "no-worker" carve-out routes for
  the quota hogs / non-browsable hosts (terminal, terminal-ro, matrix, vault, t3,
  t3-afk, xray-grpc, xray-ws, rybbit). Result ≈30k/day (~3x headroom); every
  browsable host keeps outage coverage; the carve-outs show the raw CF error
  (accepted — WS/API/transport). **Not self-limiting** (a future high-traffic
  host re-burns until carved out) — accepted because fail-open makes it degrade to
  passthrough, and the quota email/analytics catch it.
  - **fail-open correction:** `request_limit_fail_open` IS exposed by the CF
    routes API (the original "dashboard-only" note above was wrong), but is NOT in
    the cloudflare v4 provider — so it is set OUT-OF-BAND via API (drift the
    provider won't manage) and MUST be re-asserted `true` on the wildcard + apex
    routes after any recreate. It was found `false` (fail-CLOSED) on 2026-07-17 and
    set `true`.
- **UPDATE 2026-08-16 — coverage model changed to an explicit ALLOW-LIST.**
  The "not self-limiting" caveat recorded above is what happened. Two
  things the carve-out list could not cover drove **121,128 invocations on
  2026-08-15 (121% of the 100k/day quota)**:
  1. **A new host is billed the moment it exists.** `terminal-dev.viktorbarzin.me`
     (a second ttyd terminal, added 2026-07-21 — four days after the July fix)
     reached 70,899 requests on 2026-08-15, ~89% of it two endpoints the v2
     lobby polled every ~5s per open tab. It was never considered for a
     carve-out — under a wildcard route there is no point at which a new host
     has to declare itself, so nothing surfaced it until the quota alert.
     (The `terminal-dev` tier was retired later the same day, 2026-08-16.)
  2. **Hostnames that do not exist are billed too.** Every invented subdomain
     resolves through the `*` wildcard CNAME (ADR-0021), so a subdomain scan on
     2026-08-15 hit 34 non-existent hosts for 37,304 requests. Baseline scan
     traffic is ~11k/day across ~57 such names — a cost paid daily.
  Plus nextcloud (67,384/day, mostly DAV sync, including a 40,885-request 503
  retry storm during a Nextcloud outage window) and a linkwarden client
  retry-looping on 401 (16,656/day).
  **Model now (Viktor's call):** the Worker runs ONLY on the hosts named in
  `local.worker_covered_hosts` (116 entries: 115 browsable hosts + the
  `test-failover` canary) plus the apex. A host that is new, or that does not
  exist at all, defaults to **no route** — so it costs nothing and cannot
  regress the quota. This inverts both failure modes above;
  the trade-off is that outage coverage is now opt-in, and a host left off the
  list shows Cloudflare's raw error during an outage. That is the intended
  direction: the quota is a hard daily cliff, while a missing styled page on a
  rarely-browsed host is cosmetic. Replaying 2026-08-15 traffic against the list
  gives ~29k invocations instead of 121k, with the scan contributing zero.
  Fail-open again held: past 100k the requests passed through rather than 1027ing,
  so nothing went down.
  - **VERIFIED 2026-08-17 — the change works, and beat its own projection.**
    Hourly invocations (`workersInvocationsAdaptive` by `datetimeHour`) fell from
    ~4,700/h to ~320/h in the hour the allow-list was applied (2026-08-16 11:25
    UTC) and have held there: **~324 req/h ≈ 7,800/day, 7.8% of the 100k quota**
    (~13x headroom), against the ~29k/day projected just above. The projection
    replayed per-host REQUEST counts; for the excluded hosts those run higher than
    what the invocation dataset bills, so treat the measured figure as the real
    one. Live state audited the same day: **117 routes** (the 116
    `worker_covered_hosts` entries + apex) matching `worker.tf` with zero drift,
    and `request_limit_fail_open=true` on all 117.
    - When checking this later, read the **per-hour** series rather than daily
      totals. The day a route change lands is a mixed day and understates the
      effect: 2026-08-16 totalled 41,613, which is neither the pre- nor the
      post-change rate.
    - Cloudflare's own alert percentages lag the counter, and cluster around the
      midnight-UTC reset. The 2026-08-15 breach sent alerts at 20:59 UTC (75%),
      23:34 UTC (91%) and 00:03 UTC on 08-16 (93%) — all three reporting the same
      08-15 day, on a day that finished at 121%. The last one is date-stamped
      08-16 and so reads in a mailbox as a post-fix alert, although it predates
      this change by 11h22m. Compare an alert's UTC timestamp against the deploy
      time before concluding a quota fix regressed.
  - fail-open is now scripted rather than a manual PUT: `scripts/cf-worker-routes-fail-open`
    reconciles `request_limit_fail_open=true` across every worker-bearing route
    (`--check` reports drift without changing anything). Run it after any change
    to the route list — 117 routes make a manual re-assert impractical.
  - The same-zone grey-cloud `fetch()` failure still holds, so the page stays
    BAKED INTO the script (unchanged).
  - **Analytics injection REMOVED (same day).** Investigation found Rybbit is
    completely unconfigured — Postgres `sites`/`users` = 0 rows, ClickHouse
    `events` has only 119 rows (all 2026-04-12..13, none since), and `site_id` is a
    numeric serial while the worker injected HEX IDs (da853…) matching neither the
    schema nor any site. So injection has been dead since ~2026-04-13 (when the
    Traefik rewrite-body plugin that used to inject broke on v3.6); the CF worker
    created 2026-04-17 to replace it never actually injected. The `SITE_IDS` map +
    HTMLRewriter were stripped → `outage-failover` is now pure failover. To restore
    analytics: create Rybbit sites (dashboard) → numeric IDs → re-add injection +
    fix the HTMLRewriter no-op. `compatibility_date=2024-01-01` kept as hygiene.
- **UPDATE 2026-12-21: saved pages and generated coverage (spec 004, ADR-0053).**
  The Worker now keeps a **Saved page** of each HTML page load and serves it
  when the origin fails. Requirements: `specs/004-saved-pages/spec.md`; build
  stages: `specs/004-saved-pages/plan.md`.
  - **Routes are generated from live ingresses.** The hand-kept allow-list is
    gone. At plan time the `cloudflared` module reads every Ingress and
    IngressRoute whose host ends in `viktorbarzin.me`, plus the apex. It leaves
    out non-proxied and internal hosts and the Cloud-owned `p-*` namespaces.
    `worker_opt_out_hosts` leaves out `wrongmove` (its launch traffic would
    spend the shared quota) and `xray-grpc` and `xray-ws` (VPN transports, not
    pages). It adds the `test-failover` canary, a DNS record with no ingress.
    The `failover-canary` host in `stacks/echo`, a fixed nginx page, gets its
    route like any other host. A made-up scan name
    still has no route and costs nothing, so the 2026-08-16 lesson holds.
    CI re-applies `cloudflared` when a push changes host or ingress lines in
    another stack, so a new host gets its route in the same pipeline.
  - **Heavy paths get bypass routes with no script.** `_t/*` on every covered
    host, plus per-host sync, API and asset paths (tv, terminal, nextcloud,
    authentik, vault, grafana and others; the map is in `worker.tf`). A route
    with no Worker overrides the less specific `host/*` route, so these paths
    are never billed.
  - **Replay figures.** 30 days of `httpRequestsAdaptiveGroups` by host,
    2026-11-21 to 2026-12-21. Replaying the old allow-list matched the measured
    invocations within 0.90 to 1.05 on every day. Measured worst day before the
    change: 62,540 on 2026-12-06, mostly `tv`. Every public host without bypass
    routes: 171,950. With bypass routes: 25,450 on 2026-12-18, 25.5% of the
    quota. The ~7,800/day figure from 2026-08-17 was stale by December.
  - **Fail-open runs on every apply.** Provider 5.30.0 still has no
    `request_limit_fail_open`. A Terragrunt `after_hook` in
    `stacks/cloudflared/terragrunt.hcl` runs `scripts/cf-worker-routes-fail-open`
    after every apply of the stack, in CI and locally. A failing hook turns the
    apply red. A manual run is no longer needed after a route change.
  - **502-504 are covered now.** The Worker serves a **Saved page** on a failed
    fetch, 530, 521-523 and 502-504. With no copy, 530 and 521-523 get the
    outage page. A 502-504 with no copy passes through unchanged, so the
    in-cluster error pages still own app errors, except during a
    **Maintenance window**, when it gets the outage page. The Worker reads the
    window marker (Workers KV namespace `maintenance-marker`, key `active`) only
    on that path.
  - **A 502-504 must come from the cluster to pass through** (2026-12-27).
    During an OPNsense restart the cluster lost its internet link while
    Cloudflare still held the tunnel's connections, so Cloudflare answered
    502 itself and visitors saw its page. Traefik's `websecure` entrypoint now
    adds `X-Homelab-Origin` to every answer (middleware `origin-stamp`), and
    a 502-504 without it counts as unreachable (spec 004
    serve.edge-5xx-unreachable). Cloudflare replaces an origin's 502 and 504
    before the Worker sees them, so app 502s and 504s get the outage page
    too; a cluster 503 still passes through.
  - **The mx2 page is no longer fetched.** The `/error.html` subrequest to
    `status.viktorbarzin.me` is gone. The outage page is `error_page.html`,
    inlined into the script and filled per site from the ingress's
    `gethomepage.dev/name` and `gethomepage.dev/description` annotations. A
    host without them gets the shared wording. mx2 still serves its own copy
    for its status site, and tearing mx2 down no longer affects the Worker.
    The `x-failover` header is `saved` or `outage`. A machine request whose
    origin cannot be reached gets a plain 530 with `x-failover: none`.
- **UPDATE 2026-12-27: one Error page design (spec 009).** Requirements:
  `specs/009-error-pages/spec.md`; build stages: `specs/009-error-pages/plan.md`.
  - **One template.** `modules/error_page` holds the page, the words for each
    cause and the **Saved page** notice. The Worker's Outage page and mx2's
    `/error.html` are rendered from it, and the plugin below takes the same
    template and causes, so they share one design. `error_page.html` is no
    longer in `stacks/cloudflared`. The words say which site failed and never
    claim the homelab is down, because the Worker cannot tell one broken app
    from a cluster outage.
  - **The Worker adds the Saved page notice.** A served **Saved page** gets
    a closable card in the bottom corner saying when the copy was stored
    (from `x-saved-at`) and that the site can't be reached. It floats over
    the page, so the page's own layout is unchanged. A bar fixed at the top
    was tried first and dropped: it cut its own text on phones and hid the
    bottom of app-style pages.
  - **The cluster's pages move to a Traefik plugin, in stages.** The local
    plugin `error-page` runs on the `websecure` entrypoint. It swaps 500-504,
    and the 403 of a home-only host, on browser page loads only, so `fetch()`
    and API answers keep their status, body and CORS headers. Its Middleware
    is owned by `stacks/cloudflared`, which builds one site list from the
    live ingresses for both the Worker and the plugin, so a site has the same
    name on every page. For now the plugin swaps only on
    `failover-canary.viktorbarzin.me` and `echo.viktorbarzin.me`
    (`includeHosts`). Every other host still gets tarampampam/error-pages
    through the `error-pages` and `error-pages-403` Middlewares, the
    `skip_error_pages` opt-outs still apply, and the catch-all route still
    serves tarampampam's 404. Plan stages 4 and 6 widen the plugin to every
    host, move the catch-all to the plugin's unknown-host mode, and then
    delete tarampampam, the two Middlewares and `skip_error_pages`.
- **mx2 gains ~140 MB of tenants** (gatus under `MemoryMax=128M` + nginx)
  under the ADR-0019 mail-priority rule: the mail queue always wins.
- **Port 443 opens to the world** on mx2 — OCI security list + OS iptables —
  joining 25 and 80; the 9100/metrics scrape stays allowlisted to the
  homelab WAN /32.
- **The status page is public recon-lite by design**: it lists public
  hostnames and their health — only names already in public DNS. Accepted.
- **mx2 still cannot be REBUILT during a homelab outage** (the stack's
  Terraform state lives in the cluster's Postgres — ADR-0019 known caveat).
  The live VM keeps serving through the outage; only recreation waits for
  the cluster.
- **Oracle idle-reclamation defense improves for free**: real probe and
  network activity legitimately raises the 7-day utilization profile
  alongside `keepalive-cpu` (ADR-0019's load-bearing mitigation).
- **Live-converge debt is codified, not accrued**: the 2026-07-08 bring-up
  converged the live VM by hand and mirrored every change into cloud-init
  the same day; the runbook's LIVE-CONVERGE vs REBUILD rule makes that the
  standing discipline.
- **Follow-up (bead `code-dvla`)**: a homelab-side WAN-IP-change updater
  keeps `vpn.viktorbarzin.me` fresh (Cloudflare token stays in in-cluster
  Vault, never on mx2). Until it lands, a WAN renumber needs a manual record
  update — the re-resolve timer then heals mx2 unattended.
- **Docs**: `architecture/dns.md`'s external-vantage aspiration updated (mx2
  IS the vantage) and the `status`/`test-failover` records inventoried
  there; the backup-mx runbook gains the tenants section + verification
  drill. `architecture/incident-response.md` still describes the retired
  GitHub-Pages status page (`stacks/status-page`, pusher disabled
  2026-05-26) — stale, needs its own rewrite.
