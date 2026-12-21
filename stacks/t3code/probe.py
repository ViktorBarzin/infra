"""t3-probe: differential path-health probe behind the t3 drop attribution.

Holds long-lived WebSockets to t3-dispatch's /probe/ws echo endpoint via two
routes that differ ONLY in the Cloudflare segment, plus an HTTP heartbeat
against the t3-serve process itself:

  leg=cloudflare  wss://T3_HOST/probe/ws connected to the address PUBLIC DNS
                  returns (DoH @1.1.1.1) -> WAN -> CF edge -> tunnel ->
                  cloudflared -> Traefik -> t3-dispatch
  leg=internal    same URL pinned to the internal Traefik LB -> Traefik ->
                  t3-dispatch (no Cloudflare)
  leg=t3serve     GET http://DEVVM:3773/api/auth/session every 10s; an
                  event-loop stall in the user's `t3 serve` delays/times-out
                  this regardless of auth

Attribution: cloudflare drops alone -> Cloudflare/WAN segment; cloudflare +
internal together -> Traefik/dispatch/devvm network; t3serve latency spikes ->
the serve process (memory/IO stalls); all legs clean while a human drops ->
their last mile, infra exonerated. Mirrors the real t3 client's resilience
protocol (10s heartbeat, ~20s watchdog) so probe drops mean a real client
would have dropped too.

A slower loop checks the two things the lobby's T3 mode (terminal-lobby spec
002-t3-mode) assumes about each T3 release, against the same t3 serve:

  t3probe_framing_contract_ok  T3's own CSP is exactly frame-ancestors 'none'.
                               The ingress replaces that header with one that
                               admits the lobby; a release that adds other
                               directives would lose them silently.
  t3probe_deep_link_route_ok   T3's client still has the route
                               /$environmentId/$threadId the lobby opens.
                               An HTTP 200 on a deep link proves nothing: T3
                               answers every unknown path with index.html.
                               So the probe reads the route table in the
                               client's main chunk, and only when the entry
                               chunk's hashed name changes.
"""

import asyncio
import logging
import re
import time

import aiohttp
from aiohttp.abc import AbstractResolver
from prometheus_client import Counter, Gauge, Histogram, start_http_server

T3_HOST = "t3.viktorbarzin.me"
TRAEFIK_LB = "10.0.20.203"
DEVVM = "10.0.10.10"
T3_SERVE_PORT = 3773
DOH_URL = "https://1.1.1.1/dns-query"
CONTRACT_CHECK_SECONDS = 300
HEARTBEAT_SECONDS = 10
RTT_TIMEOUT_SECONDS = 20  # mirror the t3 client watchdog
METRICS_PORT = 9108

log = logging.getLogger("t3probe")

CONNECTED = Gauge("t3probe_connected", "1 while the leg's connection is up", ["leg"])
DISCONNECTS = Counter(
    "t3probe_disconnects_total", "Connection deaths by leg and reason", ["leg", "reason"]
)
RTT = Histogram(
    "t3probe_rtt_seconds",
    "Heartbeat round-trip (WS echo / HTTP GET) per leg",
    ["leg"],
    buckets=[0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 20],
)
CONNECTION_AGE = Histogram(
    "t3probe_connection_age_seconds",
    "Age of a WS connection when it died",
    ["leg"],
    buckets=[10, 30, 60, 300, 900, 3600, 14400, 86400],
)
LAST_DISCONNECT = Gauge(
    "t3probe_last_disconnect_timestamp", "Unix time of the leg's last death", ["leg"]
)


FRAMING_OK = Gauge(
    "t3probe_framing_contract_ok",
    "1 while t3 serve's own CSP is exactly frame-ancestors 'none'",
)
DEEP_LINK_ROUTE_OK = Gauge(
    "t3probe_deep_link_route_ok",
    "1 while T3's client bundle has the /$environmentId/$threadId route",
)
# NaN until the first check completes: a probe that cannot reach T3 must not
# read as a changed contract (the T3PaneContractChanged alert fires on 0).
FRAMING_OK.set(float("nan"))
DEEP_LINK_ROUTE_OK.set(float("nan"))
T3_BUILD = Gauge("t3probe_t3_build_info", "The t3 serve version the probe checks", ["server_version"])
CONTRACT_ERRORS = Counter(
    "t3probe_contract_check_errors_total", "Contract checks that could not run", ["check"]
)

EXPECTED_CSP = "frame-ancestors 'none'"
DEEP_LINK_ROUTE = b"path:`/$environmentId/$threadId`"
ENTRY_RE = re.compile(r'src="(/assets/index-[A-Za-z0-9_-]+\.js)"')
MAIN_RE = re.compile(r'"assets/(main-[A-Za-z0-9_-]+\.js)"')


def framing_ok(headers):
    """True when the response carries exactly one CSP, frame-ancestors 'none'.

    headers: a mapping or a list of (name, value) pairs; names in any case.
    """
    pairs = headers.items() if hasattr(headers, "items") else headers
    csp = [v.strip().rstrip(";").strip() for k, v in pairs if k.lower() == "content-security-policy"]
    return csp == [EXPECTED_CSP]


def deep_link_route_present(js_text):
    return DEEP_LINK_ROUTE.decode() in js_text


def route_scanner():
    """deep_link_route_present over a byte stream, fed one chunk at a time.

    Holds only the last len(route)-1 bytes between chunks, so the main chunk
    (1.4 MB in v0.1.17) never sits in memory whole.
    """
    keep = len(DEEP_LINK_ROUTE) - 1
    tail = b""

    def feed(chunk):
        nonlocal tail
        buf = tail + chunk
        if DEEP_LINK_ROUTE in buf:
            return True
        tail = buf[-keep:]
        return False

    return feed


def route_in_chunks(chunks):
    feed = route_scanner()
    return any(feed(c) for c in chunks)


def entry_chunk(index_html):
    m = ENTRY_RE.search(index_html)
    return m.group(1) if m else None


def main_chunk(entry_js):
    """The first main-*.js in the entry chunk's __vite__mapDeps list."""
    start = entry_js.find("__vite__mapDeps")
    if start < 0:
        return None
    m = MAIN_RE.search(entry_js, start)
    return "/assets/" + m.group(1) if m else None


class PinnedResolver(AbstractResolver):
    """Resolve T3_HOST to one fixed address; Host/SNI/cert stay hostname-true."""

    def __init__(self, address):
        self.address = address

    async def resolve(self, host, port=0, family=0):
        return [
            {
                "hostname": host,
                "host": self.address,
                "port": port,
                "family": 2,  # AF_INET
                "proto": 0,
                "flags": 0,
            }
        ]

    async def close(self):
        pass


class DoHResolver(AbstractResolver):
    """Resolve via Cloudflare DoH so the answer is the PUBLIC (proxied) one.

    The cluster's own DNS is split-horizon since 2026-06-10 (pods get internal
    answers for *.viktorbarzin.me), which would silently collapse this leg
    onto the internal route — public resolution must bypass it.
    """

    async def resolve(self, host, port=0, family=0):
        async with aiohttp.ClientSession() as s:
            async with s.get(
                DOH_URL,
                params={"name": host, "type": "A"},
                headers={"accept": "application/dns-json"},
                timeout=aiohttp.ClientTimeout(total=10),
            ) as resp:
                answers = (await resp.json(content_type=None)).get("Answer", [])
        addrs = [a["data"] for a in answers if a.get("type") == 1]
        if not addrs:
            raise OSError(f"DoH returned no A records for {host}")
        return [
            {
                "hostname": host,
                "host": addrs[0],
                "port": port,
                "family": 2,
                "proto": 0,
                "flags": 0,
            }
        ]

    async def close(self):
        pass


async def ws_leg(leg, resolver):
    url = f"wss://{T3_HOST}/probe/ws"
    attempts = 0
    while True:
        CONNECTED.labels(leg).set(0)
        established = None
        reason = "connect_failed"
        try:
            connector = aiohttp.TCPConnector(resolver=resolver, force_close=True)
            # total=None: a session-level total timeout would kill the
            # long-lived WS; only connection establishment is bounded.
            async with aiohttp.ClientSession(
                connector=connector,
                timeout=aiohttp.ClientTimeout(total=None, connect=15, sock_connect=15),
            ) as session:
                async with session.ws_connect(url, heartbeat=None) as ws:
                    established = time.monotonic()
                    attempts = 0
                    CONNECTED.labels(leg).set(1)
                    log.info("%s: connected", leg)
                    while True:
                        sent = time.monotonic()
                        await ws.send_str(f"ping {time.time_ns()}")
                        msg = await ws.receive(timeout=RTT_TIMEOUT_SECONDS)
                        if msg.type != aiohttp.WSMsgType.TEXT:
                            reason = f"closed_{msg.type.name.lower()}"
                            break
                        RTT.labels(leg).observe(time.monotonic() - sent)
                        await asyncio.sleep(HEARTBEAT_SECONDS)
        except asyncio.TimeoutError:
            reason = "rtt_timeout" if established else "connect_timeout"
        except (aiohttp.ClientError, OSError) as e:
            reason = "connect_failed" if not established else "io_error"
            log.warning("%s: %s: %s", leg, reason, e)
        CONNECTED.labels(leg).set(0)
        DISCONNECTS.labels(leg, reason).inc()
        LAST_DISCONNECT.labels(leg).set(time.time())
        if established is not None:
            CONNECTION_AGE.labels(leg).observe(time.monotonic() - established)
            log.info("%s: died after %.0fs (%s)", leg, time.monotonic() - established, reason)
        attempts += 1
        await asyncio.sleep(min(3 * attempts, 30))


async def t3serve_leg():
    leg = "t3serve"
    url = f"http://{DEVVM}:{T3_SERVE_PORT}/api/auth/session"
    timeout = aiohttp.ClientTimeout(total=RTT_TIMEOUT_SECONDS)
    async with aiohttp.ClientSession(timeout=timeout) as session:
        while True:
            sent = time.monotonic()
            try:
                async with session.get(url) as resp:
                    await resp.read()
                    RTT.labels(leg).observe(time.monotonic() - sent)
                    CONNECTED.labels(leg).set(1 if resp.status == 200 else 0)
                    if resp.status != 200:
                        DISCONNECTS.labels(leg, f"http_{resp.status}").inc()
                        LAST_DISCONNECT.labels(leg).set(time.time())
            except asyncio.TimeoutError:
                CONNECTED.labels(leg).set(0)
                DISCONNECTS.labels(leg, "rtt_timeout").inc()
                LAST_DISCONNECT.labels(leg).set(time.time())
            except (aiohttp.ClientError, OSError) as e:
                CONNECTED.labels(leg).set(0)
                DISCONNECTS.labels(leg, "connect_failed").inc()
                LAST_DISCONNECT.labels(leg).set(time.time())
                log.warning("%s: %s", leg, e)
            await asyncio.sleep(HEARTBEAT_SECONDS)


async def route_in_stream(resp):
    feed = route_scanner()
    async for chunk in resp.content.iter_chunked(64 * 1024):
        if feed(chunk):
            return True
    return False


async def check_contract(session, base, checked_entry):
    """One run of the contract check. Returns the entry chunk now checked.

    A response other than 200 raises, so a T3 that is restarting or failing
    leaves both gauges at their last measured value instead of reading as a
    changed contract, and the route is checked again on the next run.
    """
    async with session.get(f"{base}/") as resp:
        resp.raise_for_status()
        FRAMING_OK.set(1 if framing_ok(resp.headers) else 0)
        index_html = await resp.text()
    entry = entry_chunk(index_html)
    if entry is None:
        DEEP_LINK_ROUTE_OK.set(0)
        return None
    if entry == checked_entry:
        return entry
    async with session.get(base + entry) as resp:
        resp.raise_for_status()
        main = main_chunk(await resp.text())
    found = False
    if main is not None:
        async with session.get(base + main) as resp:
            resp.raise_for_status()
            found = await route_in_stream(resp)
    DEEP_LINK_ROUTE_OK.set(1 if found else 0)
    log.info("contract: entry=%s main=%s deep_link_route=%s", entry, main, found)
    return entry


async def contract_leg():
    base = f"http://{DEVVM}:{T3_SERVE_PORT}"
    checked_entry = None
    timeout = aiohttp.ClientTimeout(total=120)
    async with aiohttp.ClientSession(timeout=timeout) as session:
        while True:
            try:
                async with session.get(f"{base}/.well-known/t3/environment") as resp:
                    resp.raise_for_status()
                    env = await resp.json(content_type=None)
                T3_BUILD.clear()
                T3_BUILD.labels(str(env.get("serverVersion", "unknown"))).set(1)
            except (aiohttp.ClientError, OSError, asyncio.TimeoutError, ValueError) as e:
                CONTRACT_ERRORS.labels("environment").inc()
                log.warning("contract: environment: %s", e)
            try:
                checked_entry = await check_contract(session, base, checked_entry)
            except (aiohttp.ClientError, OSError, asyncio.TimeoutError) as e:
                CONTRACT_ERRORS.labels("bundle").inc()
                log.warning("contract: bundle: %s", e)
            await asyncio.sleep(CONTRACT_CHECK_SECONDS)


async def main():
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s")
    start_http_server(METRICS_PORT)
    await asyncio.gather(
        ws_leg("cloudflare", DoHResolver()),
        ws_leg("internal", PinnedResolver(TRAEFIK_LB)),
        t3serve_leg(),
        contract_leg(),
    )


if __name__ == "__main__":
    asyncio.run(main())
