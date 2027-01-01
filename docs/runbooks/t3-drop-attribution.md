# t3 drop attribution — "is it infra or my network?"

When a t3 user reports "disconnects, then self-recovers after a few seconds",
that is the t3 **client watchdog**: the browser heartbeats every 10s and force-
reconnects after >20s without a response. Any stall or break anywhere on
browser → Cloudflare → tunnel → Traefik → t3-dispatch → `t3 serve` produces
the identical symptom. This runbook attributes a drop to a segment in minutes.

Since 2026-11-01 (terminal-lobby ADR-0046) each user's T3 host is served by
`t3-dispatch` and that user's own `t3 serve` again: `t3.viktorbarzin.me` for
wizard (`:3773`), `t3-<user>.viktorbarzin.me` for everyone else. From October
2026 until that date `t3.viktorbarzin.me` was served by the lobby sidecar
`tl-t3-view` (devvm `:7690`, ADR-0045), which is now retired; the lobby lists
T3 threads over each user's T3 MCP endpoint instead. The probe's `t3serve` leg
times wizard's `t3 serve`, so it describes the server wizard's browser is
connected to; for another user's server, read that user's `t3-dispatch` lines
in the devvm journal and their server log, `{job="devvm-t3", user="<user>"}`.

## 1. Check the probe (first stop)

The in-cluster `t3-probe` (stacks/t3code, scrape job `t3-probe`) holds three
permanent legs that differ only in path segment:

| leg | path under test | drop means |
|---|---|---|
| `cloudflare` | WAN → CF edge → tunnel → cloudflared → Traefik → dispatch | Cloudflare/WAN segment |
| `internal` | Traefik LB (10.0.20.203) → dispatch (no Cloudflare) | Traefik / dispatch / devvm network |
| `t3serve` | HTTP straight to devvm:3773 (`t3 serve` process) | the serve process itself (event-loop stall) |

Prometheus queries:

```promql
increase(t3probe_disconnects_total[1h])          # drops per leg+reason
t3probe_connected                                # current state per leg
histogram_quantile(0.99, rate(t3probe_rtt_seconds_bucket{leg="t3serve"}[15m]))
```

Attribution table:

- `cloudflare` drops, `internal` clean → Cloudflare edge / QUIC tunnel / WAN.
- both WS legs drop together → Traefik, dispatch, or devvm reachability.
- `t3serve` RTT spikes / timeouts → the user's `t3 serve` stalled (see §3).
- **all legs clean while the user dropped → their last mile / device. Infra
  is exonerated, with data.**

Alerts `T3ProbeLegDown` / `T3ProbeDropBurst` fire on sustained breakage.

## 1a. The lobby's T3 pane does not open

The lobby's T3 mode (terminal-lobby spec `002-t3-mode`) shows T3 inside the
lobby pane, in an iframe, and opens a thread at `/<environmentId>/<threadId>`.
Two things in each T3 release must hold for that, and `t3-probe` checks both
against wizard's `t3 serve` (`:3773`) every 5 minutes:

| gauge | 1 means | 0 means |
|---|---|---|
| `t3probe_framing_contract_ok` | T3's own CSP is exactly `frame-ancestors 'none'` | the release changed its CSP; the ingress replaces that header, so new directives are lost, or framing is blocked another way |
| `t3probe_deep_link_route_ok` | T3's main client chunk still has the route `/$environmentId/$threadId` | the release moved or renamed the thread route; lobby deep links open T3's home page |

`t3probe_t3_build_info{server_version}` names the T3 build checked, and
`t3probe_contract_check_errors_total{check}` counts checks that could not run.
An HTTP check on a deep link cannot replace the route gauge: T3 answers every
unknown path with `index.html` and status 200.

Both gauges are NaN until the probe's first check completes, and keep their
last value while `t3 serve` does not answer, so a 0 is a measured change.
`T3PaneContractChanged` fires when either gauge stays at 0 for 15 minutes.

`T3PaneOpensFailing` fires when one user's pane fails to open 3 times for one
cause in 30 minutes (`tl_t3_open_failures_total{user,cause}`). A series exists
only from its first failure, so the rule counts a series born in the window by
its value, not by `increase()`. The lobby frontend sets the cause; the first
row that matches wins:

| cause | set when | check |
|---|---|---|
| `error` | the owner's row has no `t3.url` (tmux-api and the frontend from different installs), or the frame fired `error`, which browsers rarely do for a cross-origin frame | `dpkg -s terminal-lobby`, the browser console in the lobby |
| `timeout` | the frame did not fire `load` within 10 s: the request hung | the user's `t3code.service`, `t3-dispatch`, `T3ProbeLegDown`, then the user's network |

A row whose tmux-api MCP poll failed (`t3.stale`) counts nothing here: the pane
shows a note with Retry above a frame that still works, and
`T3LobbyCallsFailing` covers the failed polls.

A cross-origin frame fires `load` for any page that arrives, so
the browser's own DNS or TLS error page, a 502, Authentik's denial and a
CrowdSec 403 count nothing. A frame that T3's headers block, or that shows
T3's home page after a moved route, also fires `load`. Only the probe gauges
and `T3PaneContractChanged` show those.

When `T3PaneContractChanged` fires after a T3 release:

1. Open T3 in the lobby pane and check what fails.
2. Stop further T3 releases: `sudo systemctl stop t3-update.timer`
   (`t3-user-service.md`).
3. Move users back to the previous release (as the user,
   `~/.local/bin/t3 update --allow-downgrade <version>`) or adapt the ingress (`stacks/t3code`, the `t3-frame-headers`
   middleware) or the lobby's deep link to the new release.

## 1b. Connection logs in Loki (passive, always-on — catch a real drop)

Three layers of the real path log every t3 `/ws` connection to Loki, so a drop
the user actually experienced is attributable after the fact without a repro. A
drop is **a short-lived `/ws` connection** (a healthy session holds one socket
for hours); the client's 20s heartbeat watchdog reconnects on any break.

| Layer | Loki stream | What it tells you |
|---|---|---|
| Traefik | `{job="traefik"}` ⟶ filter `t3code-t3` + `GET /ws` | per-connection **duration** (trailing `…ms`) + edge (cloudflared pod) IP |
| cloudflared | `{job="cloudflared"}` ⟶ filter `t3.viktorbarzin.me/ws` | CF-tunnel-side close (`ended abruptly: context canceled` = browser/CF side hung up) |
| t3-dispatch | `{job="devvm-journal",unit="t3-dispatch.service"} \|= "ws close"` | **`dur_ms` + `cause`** — the discriminator below |

`cause` on the dispatch `ws close` line:
- **`downstream_closed`** — client / Cloudflare / Traefik tore the socket down
  (`context canceled`). Short `dur_ms` = client watchdog firing → a **last-mile /
  network-quality** drop (or CF/tunnel blip); the T3 server was fine.
- **`upstream_closed`** — the user's `t3 serve` closed/reset (reset by peer / EOF
  / refused) → T3 server stall/restart/OOM.
- **`graceful`** — clean close from either side (e.g. the client watchdog's
  `disconnect()` after a >20s heartbeat gap). Cross-check `dur_ms`: a ~20s+
  graceful close with no devvm pressure spike (§3) is a heartbeat-timeout whose
  stall was NOT on devvm → last-mile.

Triage query (Grafana Explore → Loki) — every short t3 socket in a window:

```logql
{job="devvm-journal", unit="t3-dispatch.service"} |= "ws close"
  | regexp `dur_ms=(?P<dur>[0-9]+) cause=(?P<cause>\S+)` | dur < 120000
```

Line the timestamp up against `{job="traefik"}` (duration + edge IP) and
`{job="cloudflared"}` (CF-side close) for the same second to localise the layer.
devvm journald ships via `scripts/devvm-alloy.alloy`, and each user's T3
server log (`~/.t3/userdata/logs/boot-service.log`) as `{job="devvm-t3"}`.

## 2. Server-side log recipe (per-event forensics)

On devvm (timestamps in UTC):

```bash
# dispatch view — error class identifies which side died:
#   "context canceled"                      = front/client side tore down
#   "connection reset by peer 127.0.0.1:PORT" = that user's serve closed
#   "connection refused"                    = that user's serve was down
journalctl -u t3-dispatch --since "1 hour ago" | grep "proxy error"

# mass-cancel bursts (many same-second cancels = shared-segment break):
journalctl -u t3-dispatch --since "6 hours ago" \
  | grep -oE '^.* [0-9:]+ http: proxy error: context canceled' \
  | awk '{print $6}' | sort | uniq -c | awk '$1>=5'

# serve-side starvation markers (git taking >5s = devvm frozen); the T3
# server logs to a file, not the journal:
grep "timed out" ~<user>/.t3/userdata/logs/boot-service.log

# tunnel-side: cloudflared pod restarts + per-connection events
kubectl -n cloudflared get pods
kubectl -n cloudflared logs <pod> --since=6h | grep -E "ERR|reconnect"
```

## 3. devvm pressure correlation

devvm node_exporter is scraped as job `devvm` (since 2026-06-10). The known
high-frequency drop mechanism is **memory+IO pressure on devvm**: agent
processes live inside the user's `t3code.service` cgroup; a runaway agent swap-thrashes
the spinning root disk and freezes the box in multi-10s windows — every
connected client's watchdog fires at once (2026-06-10: a 10.8G agent → global
OOM → 8.5min hard outage).

```promql
rate(node_pressure_io_stalled_seconds_total{instance="devvm"}[5m])
rate(node_pressure_memory_stalled_seconds_total{instance="devvm"}[5m])
node_memory_SwapFree_bytes{instance="devvm"}
```

Guardrails in place (2026-06-10, hardened 2026-07-02; today in
`playbooks/files/devvm/t3code-devvm.conf.j2`): per-unit `MemoryMax` (16G then,
20G since 2026-12-27), `MemorySwapMax=0`, `OOMPolicy=continue`, and
`MemoryHigh=infinity` — deliberately NO soft throttle band. With swap=0, a hog
plateauing between high and max never OOMs and the kernel high-throttle stalls
the whole unit: a 12.3G agent `ugrep` livelocked wizard's T3 server for ~50min on
2026-07-02 (signature: probe `t3serve` leg `Connection reset by peer`, dispatch
`proxy error: context canceled`, server D-state in `mem_cgroup_handle_over_high`,
`ss` backlog on the serve port; fix: SIGKILL the hog — the D-state is killable).
A runaway agent now OOMs alone at the cap inside the cgroup instead of throttling
the WS server with it. Post-mortem addendum:
`docs/post-mortems/2026-06-22-devvm-mem-io-overload-containment.md`.

## 4. Known root causes (2026-06-10 investigation)

1. **devvm memory/IO storms** (high-frequency mechanism) — §3.
2. **cloudflared in-place autoupdate** — fixed: `--no-autoupdate`
   (stacks/cloudflared). Before the fix every CF release exited all 3 pods
   (code 11), severing all tunnel WebSockets.
3. **QUIC tunnel churn** (~1–2/day, "no recent network activity") — inherent;
   visible as `cloudflare`-leg-only blips.
4. **t3 nightly autoupdate** — pinned after the 2026-06-09 outage, see
   `docs/post-mortems/2026-06-09-t3-nightly-autoupdate-auth-outage.md`.
5. **Slow or lossy client link (seen from mainland China, 2026-11-07).**
   Traefik logs `504` after exactly 60s on `/assets/*` requests, yet the same
   log line shows `OriginStatus` 200 and `OriginDuration` 0. That combination
   means `t3 serve` answered at once and the stall was on the way back to the
   client, not upstream. In that case 98 of ~230 requests in one app open
   stalled, both on a direct China Mobile connection and through the
   VLESS-REALITY endpoint on the Oracle box. Since then `t3-dispatch` marks
   content-hashed build files (`/assets/<name>-<8-char hash>.<ext>`) as
   `public, max-age=31536000, immutable` (`scripts/t3-dispatch/cache.go`), so
   after one good load a browser stops revalidating them. Since 2026-12-21
   every `/assets/*` request goes past `t3-dispatch` on the `<host>-guest`
   IngressRoute (`stacks/t3code`), whose `t3-immutable-assets` middleware sets
   the same header on those file names. `t3 serve` v0.1.17 sends it itself
   too; earlier versions sent `no-cache`. For a client in China, the home REALITY endpoint
   (176.12.22.76:8080) avoids Cloudflare for `t3.viktorbarzin.me`: the xray
   pod resolves the name through cluster DNS to the internal Traefik LB
   10.0.20.203.
