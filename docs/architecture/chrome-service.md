# chrome-service — In-cluster headed Chromium with persistent profile

## Overview

`chrome-service` is a single-replica, persistent-profile, headed
Chromium browser exposed over the Chrome DevTools Protocol (CDP). It
serves two distinct populations:

1. **In-cluster automation callers** — connect via
   `chromium.connect_over_cdp("http://chrome-service.chrome-service.svc:9222")`
   to drive a real browser when upstream anti-bot trips a headless one
   (`disable-devtool.js` redirect-to-google trap, `navigator.webdriver`
   checks, console-clear timing tricks). Currently-active in-cluster
   callers: the `chrome-service-snapshot-harvester` CronJob, and
   **tripit's `PlaywrightFareProvider`** (since 2026-06-11, tripit issue
   #18 / ADR-0007) — the flight-fare scrape connects per quote, opens a
   fresh incognito context, scrapes Google Flights, and closes the
   context; rate-limited to one attempt per 30s with a 6h fare cache, so
   browser load is negligible. **`chesscom-streak`** (since 2026-08-08)
   is the third caller and the only one that deliberately attaches to the
   MASTER PERSISTENT PROFILE (`browser.contexts[0]`) rather than opening a
   fresh context: it needs the chess.com session Viktor logged in by hand
   via the live view, and attaching to the master profile lets session-cookie
   rotation persist instead of being discarded with a pool pod. It holds
   the browser for ~20s once a day. **wealth's worker** (`stacks/wealth`
   `jobs.tf`) is a caller too: its Fidelity connector opens a fresh context
   per run (the 3rd and 17th), and its Schwab connector (since 2026-11-28,
   the 20th at 07:50 UK) attaches to the master persistent profile like
   `chesscom-streak`. Schwab keeps "trust this device" in that profile, not
   in portable cookies (a fresh context with Schwab's cookies still got the
   two-step picker), so the connector opens its own tab there and closes
   only that tab: never the context, the cookies or the session. The `playback_verifier.py` +
   `chrome_browser.py` tree that once sat under
   `stacks/f1-stream/files/backend/` was a vestigial design — the deployed
   tv image (built from `github.com/ViktorBarzin/tv`) does not use this
   code path. **basket's worker** (`stacks/basket` `worker.tf`) drives it
   for one grocery Source, Ocado, whose prices need a real browser: a
   fresh context per run with `playwright-core` `connectOverCDP`, once a
   day.
2. **External dev-box Claude Code sessions** — pull an hourly snapshot
   of cookies + localStorage from `chrome.viktorbarzin.me/api/snapshot`
   (bearer-gated) and seed local `@playwright/mcp` instances in
   `--isolated --storage-state=…` mode. This is how concurrent Claude
   Code sessions get their own isolated browser contexts without losing
   shared cookies for logged-in sites.

## Why a separate stack

In-process Chromium inside `tv`:

- Runs **headless** by default (no `Xvfb`/`DISPLAY`).
- Has the `HeadlessChromium/...` UA suffix and `navigator.webdriver === true`.
- Trips `disable-devtool.js`'s **Performance** detector — Playwright's CDP
  adds latency to `console.log(largeArray)` vs `console.table(largeArray)`,
  which the lib reads as "DevTools is open" and redirects to
  `https://www.google.com/`.

`chrome-service` solves this by:

1. Running **headed** under a real X server (neko's Xorg; `Xvfb :99` before
   2026-08-11) rather than `--headless`.
2. Living in a long-lived pod so JIT browser launch latency disappears.
3. Allowing a per-context init script
   (`stacks/chrome-service/files/stealth.js` ~ 40 lines, vendored from
   `puppeteer-extra-plugin-stealth`) to spoof `webdriver`, `chrome.runtime`,
   `plugins`, `languages`, `Permissions.query`, WebGL renderer strings, and
   to hide the `disable-devtool-auto` script-tag attribute so the lib's
   IIFE exits early.

## Wire protocol — CDP (current, since 2026-06-04)

```text
                  http://chrome-service.chrome-service.svc.cluster.local:9222
                                            │
            ┌───────────────────────────────┼───────────────────────────────┐
            │ caller pod                    │                  chrome-service pod
            │  (e.g. tv)                    │                  (single replica)
            │                               │
            │  CHROME_CDP_URL ──────────────┘
            │
            │  await chromium.connect_over_cdp(cdp_url)
            │  context = await browser.new_context()   ← incognito (no cookies)
            │      OR: context = browser.contexts[0]   ← persistent (shared cookies)
            │  await context.add_init_script(STEALTH_JS)
            │  page.goto("https://upstream.com/embed/...")
            │
            └─── ←── pages render headed under neko's Xorg ─────────────────┘
```

### Wire protocol — WS (legacy, removed 2026-06-04)

The previous design used `playwright launch-server --browser chromium`
with a path-token (`ws://...:3000/<TOKEN>`). Callers used
`chromium.connect(ws_url)`. **Problem**: `launch-server` creates
ephemeral browser contexts per `connect()` call, so cookies never
persisted to the PVC despite the `/profile` mount. We migrated to
direct chromium launch with `--user-data-dir` + CDP exposed on :9222
so cookies actually live across pod restarts.

## Cookie warming + snapshot pipeline

```text
┌─────────── chrome-service pod ──────────────────────────────────────────┐
│                                                                          │
│  neko container (google-chrome --user-data-dir=/profile/chromium-data     
│                  --remote-debugging-port=9223 → cdp-bridge :9222)        │
│  ▲                                                                       │
│  │ user logs in via the neko view ← chrome.viktorbarzin.me (Authentik)   │
│  │                                                                       │
│  Cookies + localStorage land in /profile/chromium-data/Default/          │
│                                                                          │
│  snapshot-server sidecar (python stdlib HTTP server, :8088)              │
│  ↑ serves /profile/snapshots/storage-state.json (bearer-gated)           │
└──────────────────────────────────────────────────────────────────────────┘
       ▲
       │ hourly (cron 23 * * * *)
       │
┌──────┴── chrome-service-snapshot-harvester CronJob ─────────────────────┐
│  podAffinity → same node as chrome-service (RWO PVC)                    │
│  python stdlib: raw-CDP Storage.getCookies (files/broker/cdp_cookies.py)│
│  writes /profile/snapshots/storage-state.json (atomic rename)           │
└──────────────────────────────────────────────────────────────────────────┘

External caller (dev box):
  systemd timer (hourly) → curl -H "Authorization: Bearer $TOKEN"
                              https://chrome.viktorbarzin.me/api/snapshot
                              -o ~/.cache/playwright-shared-storage-state.json
  @playwright/mcp --isolated --storage-state ~/.cache/...storage-state.json
```

## Why the seed path does not use `connect_over_cdp`

`playwright.chromium.connect_over_cdp()` attaches at the BROWSER level: it
enumerates every existing target and asserts that each one carries a
`browserContextId`. A service worker that outlives the context which registered
it has none, so the assert kills the node driver and the caller gets nothing
back, whatever it was actually asking for.

On 2026-09-18 one orphaned target on the master,

```
Error: targetInfo: { "type": "service_worker",
                     "targetId": "B5E87D875D63402AA259A3349AEFD7D8", ... }
```

broke every `GET /seed` on the broker (343 errors, five
`ChromePoolSeedExportFailing` episodes) and all ten hourly snapshot-harvester
runs between 13:23 and 23:23. The master pod stayed Ready throughout, because
its readiness probe is a TCP check on the cdp-bridge's own port and cannot see
what the browser is doing. It cleared when the pod was recreated at 01:38.

Both callers now go through `files/broker/cdp_cookies.py`, which issues ONE
browser-level command, `Storage.getCookies`, over a stdlib websocket. It never
lists targets and never attaches to one, so an orphan cannot take it down.
Measured against the live master on 2026-09-19: byte-identical output to
`storage_state()` for all 225 cookies, in 0.11s instead of 1.0-1.3s.

`origins` (localStorage) is always `[]` and is not a regression. Playwright
collects localStorage per origin by evaluating in a page, and a freshly
connected CDP client only knows the origins of pages open at that moment
(`chrome://newtab`), so `storage_state()` returned an empty list here too.

`files/broker/screenshot.py`, the FleetView thumbnail, moved to raw CDP on
2026-09-23. It had the same exposure against POOL workers, which is where
orphaned service workers were first documented (the tv repo's `tv/cdp.py`, then f1-stream's
`backend/cdp.py`).
It lists targets, skips any without a `browserContextId`, attaches to one page
and calls `Page.captureScreenshot`, which needs no domain enabled on the
caller's page. It prefers a page in a context the caller created over the
worker's `about:blank` launch tab, which the patchright version often captured
instead, and it reuses the websocket client in `cdp_cookies.py`, so the broker
no longer pip-installs anything at startup.

## Browser binary — real Google Chrome (for proprietary codecs)

Both the master and the pool workers run **real Google Chrome**, not the bundled
Chromium — via different images since 2026-08-11:

- **Master:** the stock upstream `ghcr.io/m1k1o/neko/google-chrome` image (see
  "Display — neko WebRTC" below). Chrome at `/usr/bin/google-chrome`.
- **Pool workers:** the infra-owned `ghcr.io/viktorbarzin/chrome-service-browser`
  (`files/chrome/Dockerfile` = `mcr.microsoft.com/playwright:v1.64.0-noble` +
  `google-chrome-stable`, built by
  `.github/workflows/build-chrome-service-browser.yml`). Its launcher resolves
  `CHROMIUM=/opt/google/chrome/chrome`. That image and its workflow stay — the
  neko swap was master-only. Since 2026-10-19 the image drops the base's npm,
  npx and `/root/.npm` cache: no worker process runs npm, and they carried
  Trivy HIGH findings plus an expired Azure SAS URL flagged as a secret. Node
  itself stays. Since 2026-12-10 the build runs `apt-get upgrade`, so Ubuntu
  security fixes released after the pinned Playwright base reach the image on
  its next rebuild.

**Why:** the Playwright-bundled Chromium has proprietary codecs **compiled out**,
so H.264/AAC video (Instagram Reels, X, most `.mp4`) fails in the live view with
`MEDIA_ERR_SRC_NOT_SUPPORTED` (the bytes download `200 video/mp4` but there's no
decoder — NOT a GPU issue). Royalty-free codecs (VP9/VP8/AV1 → YouTube) always
worked. Swapping `libffmpeg.so` does NOT help (codecs are compiled out, not just
the lib stripped) and Chrome-for-Testing is also codec-less — only
`google-chrome-stable` carries them.

## Image pin

The Playwright base + the Python client (`playwright==1.48.0` in callers'
`requirements.txt`) and the snapshot sidecars
(`mcr.microsoft.com/playwright/python:v1.48.0-noble`) historically had to match
minor-versions. The chrome-service browser is now real Google Chrome (a newer
milestone than the 1.48 Chromium), but the `connect_over_cdp` callers (tripit
fare scrape, `homelab browser`, snapshot-harvester) attach over raw CDP, which is
version-tolerant — verified working against this Chrome. If a future Chrome
milestone breaks a caller, pin Chrome in the Dockerfile or bump the clients.

Since 2026-08-11 the master's Chrome milestone comes from the digest-pinned neko
image (`local.neko_image`) rather than from a Dockerfile we control, so a neko
bump also moves Chrome. That is one more reason the pin is a deliberate,
reviewed bump: since the Keel to Renovate cutover (2026-10-10, batch B07) Renovate
proposes neko and Playwright bumps as commits that the CI rails apply and verify.
Since 2026-12-08 Renovate also pins the FROM line of `files/chrome/Dockerfile`
by digest and lands its digest and patch bumps; a Playwright minor or major
there is a pull request. A landed bump rebuilds the image but rolls nothing:
the pool and the broker's workers move only with a commit that sets the new
build's SHA in `pool.tf` and `files/broker/worker_pod.json` (which
`stacks/chrome-emo` reads too).

Callers do not have to sit on 1.48, but a client far older than the browser
can break. On Chrome/155 (2026-12-06) `playwright==1.58.0` crashed on connect:
its driver asserts on the `service_worker` targets of Chrome's built-in
extensions, which are always present. `chesscom-streak` now pins
`playwright==1.65.3`, the version of this stack's Playwright images. Because a
`connect_over_cdp` caller never launches a browser itself, it also needs no
browser download. That caller runs on a plain `python:3.12-slim` with
`PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1` rather than the Playwright base image;
Playwright 1.65's bundled node needs `libatomic1` installed on that base.

## Storage

- **`chrome-service-profile-encrypted`** (PVC, 2Gi → 10Gi autoresize,
  `proxmox-lvm-encrypted`) — Chromium user-data dir at
  `/profile/chromium-data` + snapshot at `/profile/snapshots/storage-state.json`.
  Encrypted because cookies/localStorage may include third-party auth tokens
  for sites callers drive.
- **`chrome-service-backup-host`** (NFS, RWX) — destination for the
  `chrome-service-backup` CronJob, daily at 12:47 UTC. Each run writes a
  generation directory `/backup/<YYYY_MM_DD_HH>/` with
  `rsync -aH --link-dest=<previous generation>`, so files that did not change
  are hard links and a generation costs only its changed files (~39 files,
  ~20 MB a day against a ~3,030-file, ~273 MB profile). Browser caches and
  re-downloadable component stores are excluded. The newest 14 generations
  are kept. nfs-mirror copies the directory to sda, and from there it goes to the
  Synology, with its hard links (`docs/architecture/backup-dr.md`).

## Auth + secrets

- Vault KV `secret/chrome-service`: `api_bearer_token` (hub read token: snapshot
  and broker) and `api_write_token` (hub write-back, `POST /api/cookies`), both
  32-byte URL-safe random, rotated by hand (runbook "Token rotation"). emo's hub
  has its own pair at `secret/chrome-emo`.
- ESO syncs into namespace-local Secret `chrome-service-secrets`. The
  `snapshot-server` sidecar and the broker read it via `secret_key_ref`.
- tv still imports the secret (via `chrome-service-client-secrets`)
  for parity, but the CDP endpoint no longer requires it for connection —
  NetworkPolicy is the gate.
- Reloader (`reloader.stakater.com/auto = "true"`) cascades token rotation
  to the snapshot-server sidecar.
- **Dev-box copy**: each person with a hub has `~/.config/chrome-hub/hub.json`
  (0600), staged from Vault and installed by the provisioner. See "One hub per
  person".

## Network controls

- **`kubernetes_network_policy_v1.ws_ingress`** — three ingress rules:
  - **TCP/9222** (Chromium CDP): only namespaces labelled
    `chrome-service.viktorbarzin.me/client = "true"` (plus an explicit
    fallback for `tv`, and `f1-stream` until that namespace is removed,
    by `kubernetes.io/metadata.name`, plus
    `chrome-service`'s own namespace for the harvester CronJob). `wealth`
    and `basket` carry no label and are admitted by name for pods labelled
    `app=wealth-worker` and `app=basket-worker` only; the label rule
    excludes both, so a label added there later does not open CDP to their
    other pods.
  - **TCP/8080** (neko UI + WS signaling): only the `traefik` namespace.
  - **TCP/8090** (the phone layer's input helper, `/_input/`): only the
    `traefik` namespace.
  - **TCP/8088** (snapshot-server): only the `traefik` namespace
    (bearer-token check happens in `snapshot_server.py`).
- **`kubernetes_network_policy_v1.worker_ingress`** (`pool.tf`, since
  2026-12-27, infra#225) selects every pool worker (`app=chrome-worker`: the
  warm pod and the broker's bare burst pods). It admits TCP/9222 from the
  `chrome-broker` pod and the `tv` namespace only, the two callers in the
  Goldmane trail, and closes every other port, Xvfb's unauthenticated TCP
  display (6099) included. Before it, any pod in the cluster could drive a
  pooled Chrome. A new in-cluster pool caller needs a rule here as well as the
  broker's `chrome-broker-ingress`. The devvm CLI's port-forward is not
  subject to it.
- **CDP port 9222** is internal-only (no ingress, no Cloudflare DNS).
- **WebRTC media needs no ingress rule.** It relays through coturn over the
  allocation neko opens outbound, which is stateful return traffic.

## Display — neko WebRTC (since 2026-08-11)

The live view at `chrome.viktorbarzin.me` is [neko](https://neko.m1k1o.net) v3:
hardware-free software **x264 H.264 at 1920x1080@30** plus **Opus audio**, with a
window manager and live resolution changes from the UI. It replaced the previous
noVNC (`x11vnc` + `websockify`) view — design and rationale in
`docs/plans/2026-08-11-chrome-service-neko-display-design.md`.

**neko owns the browser.** The pod runs the stock upstream
`ghcr.io/m1k1o/neko/google-chrome` image (digest-pinned in `local.neko_image`),
which brings its own Xorg, openbox, PulseAudio and capture pipeline and launches
real Google Chrome as its single app. The `google-chrome` variant — not
`chromium` — because the proprietary H.264/AAC codecs are the reason this stack
moved off bundled Chromium in the first place (see "Browser binary" above).

**One neko setup with the proxy browsers.** Since 2026-12-26 this browser uses
`modules/kubernetes/neko_web` (`neko.tf`), the same module as `stacks/proxy`:
the shared neko settings, a capture pipeline that leaves the pointer out of the
video (a computer shows neko's local cursor, a phone draws its own), the phone
layer patched into neko's web client by the `neko-client` initContainer, the
`input-helper` sidecar at `/_input/` (its own Ingress, same Authentik gate,
token = neko's admin password, reads Chrome's DevTools on `127.0.0.1:9223`),
and `Cache-Control: no-cache` on the page. On a phone the remote screen takes
the phone's shape at 1.5 remote pixels per point, so an agent job running
while Viktor watches on his phone sees a phone-sized window; the next computer
that opens the page restores 1920x1080. The pipeline stays software x264 at
30 fps (about 1.2 cores while someone watches). What each piece does:
`modules/kubernetes/neko_web/README.md`.

**Chrome's flags are ours, not upstream's.** neko launches the browser from a
plain supervisord program file, so a ConfigMap mounted (subPath) over
`/etc/neko/supervisord/google-chrome.conf` keeps chrome-service's own launch
line inside an unmodified image — no fork, no custom build. Source of truth:
`files/neko/google-chrome.conf`, which documents every flag delta. Notably it
keeps `--user-data-dir=/profile/chromium-data`, so the warmed profile did not
move and needed no migration (both neko's `neko` user and the previous container
run as uid 1000, and the PVC is owned `1000:1000`).

**CDP is republished by a sidecar.** Chrome binds CDP to loopback on `:9223`
(stock builds ignore `--remote-debugging-address`), and the neko image ships no
python3, so `cdp_bridge.py` moved from inside the browser container to its own
`cdp-bridge` sidecar in the same netns. Callers keep hitting `:9222` unchanged.

**Media path — DIRECT on a dedicated LB IP.** The UI and signaling ride the
Traefik ingress, but WebRTC media is UDP and cannot. The `chrome-media` Service
publishes the mux port on **10.0.20.206** (`ETP=Local`, so the viewer's real
address survives; a dedicated IP because `ETP=Local` can't share the
`ETP=Cluster` .200), and `NEKO_WEBRTC_NAT1TO1` advertises that address as neko's
ICE host candidate. Anything routing `10.0.0.0/8` reaches it: the LANs, the London
WireGuard tunnel (clients arrive as `192.168.8.x`), Headscale. The NetworkPolicy
admits UDP/59000 from exactly those ranges.

coturn remains configured as a **fallback** — a `turn-cred` initContainer mints an
ephemeral TURN-REST credential at every pod start (`files/turn_cred.py`,
unit-tested in `files/turn_cred_test.py`) and writes the ICE-server JSON to a
shared `emptyDir`, which the neko container exports before exec'ing supervisord,
because neko reads ICE servers from env and env can't be computed at pod start.
Nothing long-lived needs rotating by hand.

> [!NOTE]
> The relay reaches **off-LAN** viewers since 2026-12-15, when the Sofia Flint
> started forwarding coturn's whole `49152-49252/udp` relay range to OPNsense
> (before that it forwarded one port, and the AX6000 before it none). Checked
> from mx2: six allocations, each got a packet sent from outside to its public
> relay port. Related: coturn moved to its own `10.0.20.205` with `ETP=Local` on
> 2026-08-11, because on the shared IP kube-proxy's SNAT hid every client from it.

**Two gates.** Authentik forward-auth on the ingress (a users-only host since
2026-11-08: Viktor and `svc-agent`; was `Chrome Users`, ADR-0023)
plus neko's own admin password from Vault
(`secret/chrome-service.neko_admin_password`). A bookmark with `?pwd=<value>`
keeps it one click. The phone layer remembers the password from that link or
the sign-in form on each device, so a tab reopened after a pod restart signs
in again instead of showing neko's form. The user-role password is a fresh random value generated per
pod start, which makes the view-only role unusable by design — the admin
password is the only way in. Two gates rather than one because this browser holds
every cookie logged in by hand.

**Fallback.** `capture.screencast` is enabled (JPEG over HTTP, 10 fps, quality
60) for a client that cannot establish WebRTC at all. Upstream is explicit that
it is high-latency and not a primary stream; it fills the role noVNC used to.

**Probes.** One liveness probe on the neko container covers two failure modes:
`/health` (neko server) and CDP `/json/version` (the wedged-Chrome class a TCP
probe misses, since a wedged Chrome keeps its port open). Restarting that
container takes supervisord down with it, so Chrome comes back. The bridge
sidecar's readiness gates the `chrome-service` Service so no CDP caller is routed
before Chrome is reachable.

### Retired with noVNC

The two x11vnc gotchas that used to live here are gone along with the sidecar,
its `chrome-service-novnc` image and the `build-chrome-service-novnc.yml`
workflow. Kept as a short record in case an old pod spec resurfaces:

- **fd-sweep (stuck "Connecting")** — containerd grants pods
  `RLIMIT_NOFILE = 2^31` and x11vnc `fcntl`-swept the entire fd table on every
  client connect, so the RFB handshake never completed. Fixed by capping
  `ulimit -n 65536` before x11vnc started.
- **Black view after a browser restart** — x11vnc attached to the browser
  container's Xvfb over `localhost:6099`; when that container restarted, x11vnc
  exited and was never relaunched. Fixed by supervising x11vnc and websockify so
  either one dying restarted the sidecar.

Neither applies to neko, which owns its own X server inside the same container as
the capture pipeline.

- **snapshot-server sidecar** (`mcr.microsoft.com/playwright/python:v1.48.0-noble`)
  serves `GET /api/snapshot` from `/profile/snapshots/storage-state.json`,
  bearer-gated by `PW_TOKEN`. Service `chrome-snapshot` maps :8088 → :8088
  and is exposed at `chrome.viktorbarzin.me/api/snapshot` via a second
  `ingress_factory` call with `auth = "none"` (the bearer check is in
  the sidecar, not at the ingress layer).

## Adding a new in-cluster caller

See `stacks/chrome-service/README.md` for the recipe (label namespace,
inject `CHROME_CDP_URL`, vendor `stealth.js`).

## Driving from OUTSIDE the cluster (`homelab browser`)

Agents on the devvm reach this browser through the **`homelab browser`** CLI
(`cli/`, ADR-0013) — the packaged, discoverable form of the ad-hoc
`connect_over_cdp` recipe. It is the **escalation path, not the default**:
agents default to the Playwright MCP / headless browser for all routine
automation, and reach for `homelab browser` ONLY when headless is blocked — a
site loads but a gated action (submit/login) silently fails or hangs, the
signature of headless / anti-bot detection. (Same tiered rule lives in
`~/code/CLAUDE.md` and `homelab browser --help`.)

```text
devvm:  homelab browser run flow.js
          │  kubectl port-forward svc/chrome-service :9222  (random local port)
          ▼
   http://127.0.0.1:<port>  ──►  chrome-service pod :9222 (CDP)
          │  assert /json/version Browser is "Chrome/…", not "HeadlessChrome"
          │  node + playwright-core@1.48.2 → connectOverCDP
          │  context.addInitScript(stealth.js)   ← same vendored file as in-cluster
          │  watch every page for a Cloudflare Turnstile frame (see below)
          │  run the user's Playwright script with page/context/browser in scope
          └─ port-forward always torn down (success or error)
```

Key facts:

- **port-forward bypasses the `:9222` NetworkPolicy.** It tunnels
  API-server→pod, so the devvm needs no `chrome-service.viktorbarzin.me/client`
  label — unlike in-cluster callers.
- **Client pinned to the image minor.** The node client is
  `playwright-core@1.48.2` (matches `v1.48.0-noble` / Chromium 130), installed
  lazily into `~/.cache/homelab/browser-client/`. Bump it in lockstep when the
  server image bumps (same rule as the in-cluster Python clients — see "Image
  pin" above).
- **Default context is a fresh incognito one** (closed on exit), safe for the
  shared browser; `--shared-context` reuses the warmed persistent profile.
- **Cloudflare Turnstile is passed by the runner (2026-11-15).** The runner
  watches each page for a `challenges.cloudflare.com` frame. When the
  checkbox shows, it focuses the checkbox and presses Space, then waits up to
  15 s for a `cf-turnstile-response` token or for the frame to go away (the
  full-page "Just a moment..." check reloads into the site). A CDP mouse click
  on the same checkbox fails with error 600010, and headless Chrome fails even
  with the key press, so this only works in the headed pool and hub browsers.
  Scripts can `await solveCloudflare()` to wait for the result; `open` waits
  for it before reading the page. Measured on `turnstile-lab.viktorbarzin.me`
  (7 of 7 passes confirmed by siteverify) and on
  `scrapingcourse.com/cloudflare-challenge`, where the runner without the
  solver was still on "Just a moment..." after 25 s. Code:
  `cli/browser_runner.js` (`watchTurnstile`). The terminal-lobby Playwright
  MCP browser (`tl-browser`) does the same since terminal-lobby ADR-0049, but
  it runs plain Playwright and still fails the full-page check, so that page
  stays a reason to come here. FlareSolverr
  (`servarr`) also solves Turnstile but runs its own Chrome with no CDP, so
  it cannot share a session with this browser.
- **`stealth.js` is vendored** into the CLI (`cli/browser_stealth.js`) as a
  byte-identical copy of `files/stealth.js`, guarded by a drift test — so the
  CLI's stealth never diverges from the in-cluster callers'.
- **Per-user hubs (2026-11-08).** A user with `~/.config/chrome-hub/hub.json`
  reaches the pool broker over its LAN-only HTTPS route (`broker_url`, today
  `https://chrome-fleet-api.viktorbarzin.me`) with `Authorization: Bearer
  <read_token>`, so the broker is no longer port-forwarded for them. CDP still
  goes over `kubectl port-forward`: to `pod/<worker>` in the namespace the
  `/acquire` response names, and for `--shared-context` to the caller's own hub
  (`svc/chrome-service` in `chrome-service` for Viktor, `svc/chrome-hub` in
  `chrome-emo` for emo). Users without hub.json keep the port-forward to
  `svc/chrome-fleet` with no bearer. See "Browser pool" below for the flow.

## One hub per person (since 2026-11-08)

Each person signs in to a site once, and every browser their agents use is signed
in too. The browser that holds a person's logins is their **hub**:

| person | hub | namespace | LAN-only API host | live view |
|---|---|---|---|---|
| Viktor (`wizard`) | this master (neko) | `chrome-service` | `chrome-hub.viktorbarzin.me` | chrome.viktorbarzin.me |
| emo | headless Chrome on its own encrypted PVC (`stacks/chrome-emo`) | `chrome-emo` | `chrome-hub-emo.viktorbarzin.me` | none |

```mermaid
flowchart LR
  HV["Viktor's hub (chrome-service)"] -- "hourly pull + after each push" --> SNAP["~/.cache/playwright-shared-storage-state.json"]
  SNAP -- seed --> TL["lobby session browsers (tl-browser)"]
  SNAP -- "inject while idle" --> T3["T3 browser profile"]
  TL -- "POST /api/cookies" --> HV
  T3 -- "POST /api/cookies" --> HV
  BR["chrome-broker"] -- "seed by caller's token" --> HV
  BR -. "emo's jobs, in chrome-emo" .-> HE["emo's hub (chrome-emo)"]
  TV[tv] -- "CDP + seed, no bearer" --> HV
```

**Hub API** (`files/snapshot_server.py`, a sidecar beside the hub's Chrome):

- `GET /api/snapshot`, read token: the storageState devvm browsers seed from.
- `POST /api/cookies`, write token, LAN-only host only: cookies a person's other
  browsers picked up. `hub_store.HubStore.push` applies `cookie_merge`'s rules,
  sets the accepted cookies in Chrome over local CDP (one per `Storage.setCookies`
  call, because one bad cookie fails a whole batch), and rewrites the snapshot
  before answering.

**Merge rules** (`files/broker/cookie_merge.py`, tests beside it). They exist so
the sync can never sign anyone out:

- A pushed cookie replaces the hub's copy only if it expires later. Re-logins and
  rotations move expiry forward; a stale copy cannot overwrite a newer login, and
  two browsers cannot flap.
- A cookie that left the hub before expiring (a sign-out there) becomes a
  tombstone (`snapshots/tombstones.json`); only a cookie expiring after the
  tombstone may recreate it. The harvester and every push record tombstones the
  same way (`hub_store.refresh`).
- A push may replace a site's cookies only when it carries every cookie the hub
  holds live for that site (`site_of`, registrable domain). Measured 2026-11-08:
  Amazon and chess.com sign T3's headless browser out, deleting the login
  cookies and issuing anonymous ones that expire later; such a push can fill
  gaps but replaces nothing (`site_incomplete`). Clients therefore send their
  whole cookie set when anything changed.
- Protected domains (Google, YouTube, Fidelity, chess.com, TripIt; env
  `PROTECTED_DOMAINS`) take missing cookies but never replace one, so a test login
  or a prompt-injected page cannot swap the hub's session.
- Session cookies, expired cookies and our own hosts (`viktorbarzin.me`, `.lan`,
  IPs, localhost) are never taken. Nothing is ever deleted.
- New domains need an httpOnly or secure cookie; a hub stops taking new keys at
  3,000 cookies (`HUB_LIMIT`).

**Clients on the devvm**, all driven by `~/.config/chrome-hub/hub.json` (0600),
which `t3-provision-users` installs from `/etc/t3-serve/chrome-hub-<user>.json`,
staged from Vault by `scripts/workstation/stage-chrome-hubs.sh` using
`scripts/workstation/chrome-hubs.json` (user → Vault path, host, namespace). A
person without a staged file has no hub, and every client does nothing for them.

- `playwright-snapshot-refresh@<user>.timer`, hourly: GET the snapshot, write it
  under `flock` on `…storage-state.json.lock`.
- terminal-lobby `tl-browser`: seeds each session browser from the snapshot, and
  pushes what the session picked up before the browser freezes and every 5
  minutes while active, then refreshes the snapshot under the same lock
  (terminal-lobby ADR on cookie write-back).
- `t3-browser-cookies@<user>.timer`, every 10 minutes (devvm playbook): if the
  snapshot or T3's cookie store changed and T3's browser has no tab open (no
  renderer process), stop that idle browser, open a copy of its cookie store with
  Playwright and T3's own `chrome-headless-shell`, push what changed since the last
  run, add hub cookies it lacks or holds with an earlier expiry, and rename the
  copy into place unless T3 started its browser meanwhile. Only T3's `default`
  profile carries these logins: an agent's `preview_open` without
  `profileId: "default"` gets an isolated throwaway context (T3 0.1.7,
  `isolatedContext` when an automation owner names no profile), which looks
  signed out everywhere.
- `homelab browser`: reaches the broker at `chrome-fleet-api.viktorbarzin.me`
  (LAN-only) with the hub read token; the token picks whose seed the worker gets
  and the namespace it runs in.

**Broker** (`files/broker/broker.py`, `Hub`, `resolve_hub`): a bearer names its
hub. Without one, a request routed through FleetView (Authentik, Viktor only) or
arriving in-cluster without passing Traefik (tv, by Viktor's decision; the
`chrome-broker-ingress` NetworkPolicy admits only traefik, tv and monitoring) acts
on Viktor's hub; anything else gets 401. Each person sees, releases and
heartbeats only their own workers. Only Viktor's hub keeps a warm pod, so a
worker one person used is never handed to another.

**Access, per person.**

- Viktor: chrome.viktorbarzin.me and chrome-fleet are users-only Authentik hosts
  (`stacks/authentik/forward-auth-apps.json`: `vbarzin@gmail.com` and his agents'
  `svc-agent`), so Home Server Admins membership no longer reaches them.
- emo: the `emo-browser` ServiceAccount (still in `chrome-service`, where the
  provisioner finds it) has cluster read-only, admin in his namespace `emo`
  (`stacks/emo`), and `pods/portforward` only in `chrome-emo`. His hub's CDP admits only the broker and his own namespace.

**Known limits.**

- tv keeps CDP and unauthenticated seed access to Viktor's hub, and emo deploys
  tv. Viktor accepted this on 2026-11-08.
- emo is in the devvm `docker` group, which can read any file on the box,
  Viktor's hub config included. His agents use Docker for LibreOffice document
  conversions (242 runs in the 90 days to 2026-11-08). Viktor chose on
  2026-11-08 to keep that membership for now.
- The profile backups on NFS hold cookies under Chrome's fixed Linux key and the
  export is mountable from the LAN. emo's hub has no NFS backup; its hourly
  snapshot is the restore source.
- localStorage logins are not synced; the harvester has never captured
  localStorage (`cdp_cookies.py`).

**Add a person:** a Vault path with `api_bearer_token` and `api_write_token`, a
hub stack modelled on `stacks/chrome-emo`, an entry in the broker's `HUBS`
(`broker.tf`) plus their read token via ExternalSecret, an entry in
`scripts/workstation/chrome-hubs.json`, then `stage-chrome-hubs.sh` and the
provisioner.

## Browser pool (broker + FleetView) — since 2026-07-14

The single master pod above is the **identity browser**; concurrent agent load is
served by an autoscaled **pool** of ephemeral, isolated worker pods. Design +
plan: `docs/plans/2026-07-13-chrome-service-pool-{design,plan}.md`
(published on plans.viktorbarzin.me); spec: GitHub issue ViktorBarzin/infra#79.

```text
  homelab browser run flow.js                 devvm (outside cluster)
        │  1. kubectl port-forward svc/chrome-fleet :8080
        ▼
  chrome-broker (broker.tf) ── POST /acquire {owner,purpose} ─┐
        │  SA chrome-broker: pods create/delete/patch          │
        │  2. create labelled worker Pod (or reuse warm)       │
        │  3. seed = on-demand storage_state() from MASTER ────┼──► chrome-service (master)
        ▼                                                      │
  chrome-worker-<sid>  (bare Pod, activeDeadlineSeconds=3600)  │
        │  app=chrome-worker · CPU 4 / mem 4Gi limit           │
        ▲  4. caller port-forwards pod/<name> :9222 (CDP)      │
        │  5. runs patchright-core script (viewport 1920x1080) │
        └─ 6. POST /release → Pod deleted ─────────────────────┘
```

**Roles.** The master (`chrome-service` Deployment) stays 1 replica: interactive
hand login in the view, the persistent profile PVC, the hourly `storage_state()` snapshot,
tripit's fare scrape, and any `--shared-context` write-back work. The **pool** is
separate stateless workers.

**Worker profile in memory (since 2026-12-29).** A worker's `/profile` (the
throwaway `--user-data-dir`) is an emptyDir with `medium: Memory` and
`sizeLimit: 1Gi`, in both `pool.tf` and `files/broker/worker_pod.json`. On the
node disk, Chrome's `BrowserMetrics-*.pma` and cache writes cost 0.7-1.4
writes/s on the HDD-backed worker disk (`docs/research/2026-12-29-r730-host-io/nodes.md`).
A warm worker's profile is about 120 MiB. The tmpfs counts against the 4Gi
container limit, which is also the namespace LimitRange maximum; the 3-day peak
working set of a worker was 1.6 GiB, so 1Gi of profile plus the 512Mi `/dev/shm`
still fit.

**Broker** (`stacks/chrome-service/broker.tf`, `files/broker/broker.py`): a
stdlib-Python service on the stock `playwright/python` image (broker.py +
`worker_pod.json` + `cdp_cookies.py` + `screenshot.py` + FleetView `index.html`
via ConfigMap, no custom image, the `gate.py` pattern). Nothing is
pip-installed: the seed reads the master over raw CDP, in-process, in about
0.1s, and the thumbnail **subprocess** uses the same stdlib client against the
worker. Stateless: session
state is reconstructed from pod labels each request (no Redis). k8s via the in-pod
SA token/CA. API: `POST /acquire` {owner,purpose} → {pod,cdpPort,podIP,session};
`POST /release` {session}; `GET /sessions`; `GET /seed` (fresh cached
storage_state); `GET /metrics`; `GET /healthz`. `podIP` is for **in-cluster**
callers, which dial the worker's CDP directly because no Service selects
`app=chrome-worker` (the devvm CLI keeps port-forwarding to `pod/<name>`);
`/sessions` still redacts the IP, since FleetView is browser-facing. SA `chrome-broker` = pods
create/delete/get/list/patch (namespace-scoped; `rbac.tf`).

**Workers.** One session per pod. **Bare burst pods** (broker-created from
`worker_pod.json`): `activeDeadlineSeconds=3600` hard cap, deleted on release/idle
(20m). If an `/acquire` fails after the broker created its pod (the create timed
out, or the pod was not Ready within `wait_ready`'s 45 s), the broker deletes that
pod at once (`discard_worker`): the caller never learned the session, so nothing
would release it, and it would hold 2Gi of requests until the 1h cap (four such
orphans on 2026-12-11 tipped `WorkerPoolMemoryRequestsHigh`). When the apiserver
*answered* the create with an error, there is no pod and no DELETE is sent
(`create_failure`); a refusal for an exceeded namespace ResourceQuota (a hub's
namespace full, e.g. `chrome-emo`) returns **503, retry shortly**, like "pool at
capacity". Sending a DELETE on every refused retry once fired `K8sMassDelete`
(2026-12-18). Every request gets an answer: when the Kubernetes API does not
answer (an apiserver restart), any call answers **503** with the reason, and a
broker fault answers 500 (`handler_failure`). Before 2026-12-27 the handler's
exception closed the socket with no answer, which tv logged as `ECONNRESET`
(infra#317). The namespace is in restart group 2-user-facing, so the broker
and the workers run at class `user-facing` (ADR-0066). The broker is the one
pod every tv lease goes through; at `tier-4-aux`, before 2026-12-27, the
scheduler preempted it whenever memory got tight, leaving tv with refused
connections until a replacement found room. The broker's deletes of its own `chrome-worker-*` pods are excluded
from that rule (K5 in `docs/runbooks/security-incident.md`). Neither worker kind
sets a priority class: Kyverno fills it from the restart group. Its injection
fails open and `post-boot-reconcile` never recycles bare pods, so a bare worker
created while Kyverno is down runs at priority 0 for its life. **Warm pod** (`pool.tf`, `chrome-worker-warm` Deployment, replicas=1):
always-ready standby, claimed by a session-label patch and returned to standby on
release; no activeDeadlineSeconds — a stuck/wedged warm claim is deleted by the
broker reaper (Deployment recreates it). **Selector gotcha:** the warm Deployment
selects on `chrome-pool/role=warm` (NOT `app=chrome-worker`, which the bare burst
pods also carry — else it would adopt+delete them). Both carry `app=chrome-worker`
so the broker's `list_workers` finds warm + bare alike.

**Blast radius (D11).** Each worker has a **CPU limit of 4 cores** — a deliberate
exception to the cluster "no CPU limits" norm, because a single-session ephemeral
browser pegging cores is always a bug (the 6.5h-swiftshader class). Plus the mem
limit + hard deadline + `ChromeWorkerWedged` alert.

**Quota.** The Kyverno tier-4-aux `tier-quota` caps `requests.memory` at 3Gi —
far too small for burst-6. The ns is labelled `resource-governance/custom-quota=true`
(Kyverno then deletes its generated quota) and `broker.tf` defines `chrome-pool`
(requests.memory 16Gi / limits.memory 40Gi / requests.cpu 4 / pods 14) — the
burst ceiling + runaway-create backstop (broker also self-limits to MAX_WORKERS=6).

**Seed model.** Pool sessions derive the master's login **read-only**: the broker
exports cookies+localStorage on-demand via `storage_state()` over CDP (cached
~10s), and `browser_runner.js` injects it into a fresh context. Never written
back. IndexedDB/sessionStorage are not captured — those sites use `--shared-context`
(master). `connect_over_cdp().close()` only disconnects; it never kills the master.

**FleetView** (`chrome-fleet.viktorbarzin.me`, Authentik-gated): a static
dashboard served by the broker — live session table (owner, purpose, current URL
from CDP `/json/list`, age) + best-effort screenshot thumbnails + kill. Prometheus:
`browser_active_sessions{owner}`, `browser_pool_workers{state}`,
`browser_seed_export_seconds/_errors_total`. Alerts (group "Chrome Pool"):
`ChromePoolBrokerDown`, `ChromeWorkerWedged`, `ChromePoolSeedExportFailing`,
`ChromePoolQuotaExhausted`. The broker's service (`chrome-fleet`) is excluded
from `IngressTTFBHigh`/`IngressTTFBCritical`: a cold `/acquire` holds its
response for the worker pod's start (5-10s), which is not latency.

**CLI.** `homelab browser` uses the pool by default (acquire → port-forward the
named worker pod → run → release; falls back to the caller's hub browser if the
pool is unavailable). How it reaches the broker depends on the caller:

| caller | broker transport | auth | worker CDP | `--shared-context` / fallback |
|---|---|---|---|---|
| has `~/.config/chrome-hub/hub.json` | HTTPS to `broker_url` (LAN-only) | `Bearer <read_token>`; the token picks the seeding hub and the worker namespace | port-forward `pod/<worker>` in the `/acquire` response's `namespace` (hub.json's if absent) | `svc/chrome-service` in `chrome-service` if hub.json's namespace is `chrome-service`, else `svc/chrome-hub` in that namespace |
| no hub.json | port-forward `svc/chrome-fleet` in `chrome-service` | none | port-forward `pod/<worker>` in `chrome-service` | `svc/chrome-service` in `chrome-service` |

A 401 from the broker stops the run with a message to re-run the chrome-hub
provisioning (the token is wrong or was rotated) rather than falling back; an
unreachable host or a 403 is reported as the broker being LAN-only.
`--shared-context` → the caller's hub; `--no-seed` → clean context; `--viewport WxH`/`--tall`
→ context viewport (default 1920×1080 DPR1); `homelab browser ls` lists sessions.
CDP client is **patchright-core** (playwright-core drop-in that closes the
`Runtime.enable` anti-bot leak).

## Limits + risks

- **Anti-bot vs stealth arms race** — when an upstream beats us (DRM
  license check, device-fingerprint mismatch, hotlink protection that
  whitelists specific parent domains), the verifier returns
  `is_playable=False` and the extractor moves on. No user-visible
  breakage, just empty stream lists for that source.
- **JWPlayer DRM error 102630** — observed with several hmembeds embeds
  even from the headed chrome-service. The license check bails because
  the request origin isn't on the embed's allowlist; this is upstream
  policy, not an infra defect.
- **Single replica + RWO PVC** — the deployment uses `Recreate` strategy.
  Brief outage on rollout, ~30s for browser warmup.
- **Orphaned CDP targets can poison a shared worker** — a target that
  outlives its browser context reports no `browserContextId`, and
  patchright's attach handler asserts that field is present, so
  `connectOverCDP` throws before the caller's script runs. The assert
  surfaces through an EventEmitter rather than a promise, so the
  runner's own error handling does not catch it. Since 2026-09-19
  `browser_runner.js` sweeps the target list before connecting and
  closes every non-browser target with no `browserContextId`, which is
  the assert's own condition; targets that carry a context id are left
  alone, so the worker's extension service workers keep running. Seen
  on infra #98, where an `embed.st` service worker left by an F1
  extraction made `homelab browser run` fail for every user for 4d20h.
- **Warm workers are cleaned on release** (since 2026-09-19) — a burst
  pod is deleted when its session ends, so its browser goes with it; a
  warm pod is relabelled and reused, so `release_worker` now closes
  what the session left (`plan_browser_reset` picks the targets,
  `reset_browser` makes the CDP calls). Extension targets are kept by
  URL scheme, pages close before their service workers, and because
  `/json/close` answers "Target is closing" and returns early, release
  re-lists for up to `RESET_CONFIRM_SECONDS` (3s) rather than trusting
  the 200. A Playwright client that is still attached will restart its
  own service worker faster than the reset closes it, which is why this
  runs at release and not while a session is live.
- **A worker whose browser will not clean is RECYCLED, not handed on**
  (since 2026-09-19, and this corrects what shipped earlier the same
  day) — the first version said "best effort: a worker that will not
  clean still returns to standby", which was wrong about the case that
  matters. Measured against the real `embed.st` orphan:
  `Target.closeTarget` returns success, the target stays in
  `/json/list` through the release, and the next caller's
  `connectOverCDP` dies on that same target **after its own sweep has
  logged `cleared`**. So neither the client sweep nor the release reset
  removes this class, and the `cleared` line is not evidence. tv (then
  f1-stream) had documented exactly this on 2026-09-06 in `backend/cdp.py`,
  now `tv/cdp.py` (`Target.closeTarget`, `ServiceWorker.unregister` and
  `Storage.clearDataForOrigin` all return success while the target
  stays), twelve days before infra #98 was filed against it.
  `reset_browser` now returns `(closed, stuck)` and a non-zero `stuck`
  makes `release_worker` DELETE the pod so the Deployment builds a
  clean one. That is the only remedy observed to work, and it is what a
  human does by hand. The cost is a ~30s cold start for the next
  caller, against a poisoned worker breaking every caller until someone
  notices.
- **A failed release PATCH recycles the pod rather than escaping**
  (since 2026-09-22) — clearing `chrome-pool/session` is the last step
  between a finished session and a worker the next caller can pick, so
  `release_worker` handles its failure instead of letting it leave
  `do_POST`. Measured once in 30 days of Loki history, on
  2026-09-20T04:09:06Z: the API server answered the label-clearing
  PATCH with a 500, the traceback surfaced in the broker log, and the
  pod kept its session label, which makes `pick_free_worker` skip it
  until the heartbeat goes stale. One retry covers a transient 500;
  past that the pod is deleted, on the same reasoning as the stuck
  path above. A replacement costs the next caller a ~30s cold start,
  a stranded worker costs the pool a whole slot.
- **A caller killed without releasing strands its worker, and how long
  for depends on whether it heartbeats** (since 2026-09-19) — the pod
  keeps its `chrome-pool/session` label and `pick_free_worker` skips
  any pod carrying one. `homelab browser` now posts `/heartbeat` every
  30s (`sessionHeartbeatInterval`, first beat sent immediately so a run
  killed in its first 30s still counts), and the reaper reclaims a
  session that has gone quiet for `HEARTBEAT_TIMEOUT_SECONDS` (120s) by
  calling `release_worker`, which resets the browser and clears the
  label in place, so the pod returns to the pool warm. **Reclaim is
  opt-in by construction**: only a session that has sent at least one
  heartbeat is eligible (`should_reclaim_session`), so callers that
  speak to the broker directly and never heartbeat, such as tv's
  `tv/chrome_fleet.py` lease, keep the previous behaviour, where
  the reaper deletes the pod at the 60m `SESSION_DEADLINE_SECONDS` and
  the Deployment recreates a clean standby. That deadline stays as the
  backstop for those callers and for a pod too broken to reset.
  `release_worker` clears the heartbeat annotation as well as the
  label, since a warm pod is reused and a leftover heartbeat would make
  the next session look reclaimable as soon as it was claimed.
  Originally observed 2026-09-19 on
  `chrome-worker-warm-774955dff-zvl62`, still labelled with session
  `235f7f1d` after its caller was killed.
- **No `/metrics` endpoint** — the cluster's generic
  `KubePodCrashLooping` rule covers basic alerting. A Prometheus scrape
  exporter is day-2 work.
- **Snapshot covers cookies + localStorage only** — Playwright's
  `storage_state()` API doesn't capture IndexedDB or sessionStorage.
  Sites that rely on those for auth won't warm via the snapshot.
- **Snapshot freshness up to 1h stale** — if a site rotates session
  cookies more often than that, an on-demand refresh CLI is needed
  (deferred to follow-on).
