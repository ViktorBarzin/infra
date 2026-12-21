"""Copy the Pool's usage records into ClickHouse (spec 003: usage.table, usage.no-secret).

CLIProxyAPI keeps each usage record in memory for at most an hour. This loop
pops them from GET /v8/management/observability/usage/queue on the same pod and
inserts them into claude.pool_requests. A failed insert keeps the rows and
retries; past the cap the oldest rows are dropped and counted in the log.

The record carries the caller's Client key, and for a config-held upstream
key its source is that key. Only the name inside the Client key
(pool-<name>-<40 hex>) and a hash of a key source are stored.

It also prices each request at Anthropic's list price and serves Prometheus
counters on METRICS_PORT, with the plan limits from PLANS_JSON and each
client's plan from CLIENT_PLANS_JSON, so Prometheus can compare a client's
rolling 5h and 7d spend with a plan (spec 003: limits.*).
"""

import hashlib
import json
import os
import re
import sys
import threading
import time
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KEY_RE = re.compile(r"^pool-(.+)-[0-9a-f]{40}$")


def client_name(key):
    m = KEY_RE.match(key or "")
    return m.group(1) if m else "unknown"


def account_label(source):
    """The sign-in's email, or a short hash when the source is a key: CLIProxyAPI
    reports a config-held key (a setup-token) as its own source."""
    source = source or ""
    if "@" in source and " " not in source and len(source) < 120:
        return source
    if not source:
        return ""
    return "key-" + hashlib.sha256(source.encode()).hexdigest()[:12]


# List price in USD per million tokens: input, output, cache read, 5m cache
# write, 1h cache write. Ordered: the first prefix that matches wins, so a
# point release comes before its family. Source: the Anthropic model table of
# 2026-11-03 (claude-api skill), checked 2026-12-21; the 5.6 rows from
# platform.claude.com/docs/en/about-claude/pricing on 2026-12-21.
PRICES = [
    ("claude-fable-5-2", (8.0, 40.0, 0.20, 10.0, 16.0)),
    ("claude-mythos-5-2", (8.0, 40.0, 0.20, 10.0, 16.0)),
    ("claude-fable-5-1", (10.0, 50.0, 0.25, 12.5, 20.0)),
    ("claude-mythos-5-1", (10.0, 50.0, 0.25, 12.5, 20.0)),
    ("claude-fable-5", (10.0, 50.0, 1.00, 12.5, 20.0)),
    ("claude-mythos-5", (10.0, 50.0, 1.00, 12.5, 20.0)),
    ("claude-opus-5-6", (4.0, 20.0, 0.20, 5.0, 8.0)),
    ("claude-opus-5-5", (4.0, 20.0, 0.20, 5.0, 8.0)),
    ("claude-opus-", (5.0, 25.0, 0.50, 6.25, 10.0)),
    ("claude-sonnet-5-6", (2.0, 10.0, 0.10, 2.5, 4.0)),
    ("claude-sonnet-5-5", (2.0, 10.0, 0.10, 2.5, 4.0)),
    ("claude-sonnet-5", (2.0, 10.0, 0.20, 2.5, 4.0)),
    ("claude-sonnet-4", (3.0, 15.0, 0.30, 3.75, 6.0)),
    ("claude-haiku-5-5", (0.10, 0.50, 0.01, 0.125, 0.20)),
    ("claude-haiku-4", (1.0, 5.0, 0.10, 1.25, 2.0)),
]
# Haiku 5.5 bills a prompt over 100k tokens at 5x ($0.50 / $2.50).
LONG_PROMPT = {"claude-haiku-5-5": (100_000, 5.0)}
RATELIMIT_PREFIXES = ("anthropic-ratelimit-unified-", "x-codex-")
UTILIZATION_RE = re.compile(r"^anthropic-ratelimit-unified-(.+)-utilization$")


T3_WORKTREE_RE = re.compile(r"-t3-worktrees-(.+?)-t3-[0-9a-f]+(?:-[0-9a-f]+)?$")
HOME_RE = re.compile(r"^-home-[a-z0-9_]+(?:-code)?(?:-(.*))?$")
# A worktree inside the repo: <repo>/.worktrees/<topic> or <repo>/.claude/worktrees/<topic>.
REPO_WORKTREE_RE = re.compile(r"--(?:claude-)?worktrees-.*$")


def harness(user_agent):
    """The client program, from its User-Agent."""
    ua = (user_agent or "").strip()
    if not ua:
        return "unknown"
    if ua.startswith("claude-cli/"):
        if "t3-code" in ua:
            return "t3"
        return "claude-sdk" if "sdk" in ua else "claude-code"
    if ua.startswith("pi"):
        return "pi"
    if "codex" in ua.lower():
        return "codex"
    return ua.split("/")[0].split(" ")[0] or "unknown"


def project_from_slug(slug):
    """A project name from Claude Code's transcript folder (the cwd with / as -):
    a worktree counts as its repo, ~/code/<repo> as <repo>, the home dir as ~."""
    if not slug:
        return "unknown"
    m = T3_WORKTREE_RE.search(slug)
    if m:
        return m.group(1)
    m = HOME_RE.match(REPO_WORKTREE_RE.sub("", slug))
    if m:
        return m.group(1) or "~"
    return slug.lstrip("-") or "unknown"


def price_for(model):
    for prefix, price in PRICES:
        if (model or "").startswith(prefix):
            return price
    return None


def list_usd(model, tokens, cache_read, write_5m, write_1h, fast):
    price = price_for(model)
    if price is None:
        return 0.0
    p_in, p_out, p_read, p_5m, p_1h = price
    inp = int(tokens.get("input_tokens", 0))
    out = int(tokens.get("output_tokens", 0))
    usd = (inp * p_in + out * p_out + cache_read * p_read + write_5m * p_5m + write_1h * p_1h) / 1e6
    for prefix, (threshold, factor) in LONG_PROMPT.items():
        if model.startswith(prefix) and inp + cache_read + write_5m + write_1h > threshold:
            usd *= factor
    return usd * (2 if fast else 1)


def ratelimit_headers(headers):
    out = {}
    for name, values in (headers or {}).items():
        key = name.lower()
        if key.startswith(RATELIMIT_PREFIXES) and values:
            out[key] = str(values[0] if isinstance(values, list) else values)
    return out


def to_row(rec):
    tokens = rec.get("tokens") or {}
    model = rec.get("model", "")
    cache_read = int(tokens.get("cache_read_tokens", 0))
    writes = int(tokens.get("cache_creation_tokens", 0))
    write_1h = int(tokens.get("cache_creation_1h_tokens") or 0)
    write_5m = max(writes - write_1h, 0)
    fast = rec.get("speed") == "fast" or rec.get("response_service_tier") == "fast"
    return {
        "ts": rec.get("timestamp", ""),
        "request_id": rec.get("request_id", ""),
        "client": client_name(rec.get("api_key", "")),
        "subscription": str(rec.get("auth_index", "")),
        "account": account_label(rec.get("source", "")),
        "auth_type": rec.get("auth_type", ""),
        "provider": rec.get("provider", ""),
        "model": model,
        "alias": rec.get("alias", ""),
        "endpoint": rec.get("endpoint", ""),
        "input_tokens": int(tokens.get("input_tokens", 0)),
        "output_tokens": int(tokens.get("output_tokens", 0)),
        "reasoning_tokens": int(tokens.get("reasoning_tokens", 0)),
        "cached_tokens": int(tokens.get("cached_tokens", 0)),
        "total_tokens": int(tokens.get("total_tokens", 0)),
        "cache_read_tokens": cache_read,
        "cache_write_5m_tokens": write_5m,
        "cache_write_1h_tokens": write_1h,
        "speed": "fast" if fast else "standard",
        "list_usd": list_usd(model, tokens, cache_read, write_5m, write_1h, fast),
        "ratelimit": ratelimit_headers(rec.get("response_headers")),
        "session_id": rec.get("session_id", ""),
        "user_agent": (rec.get("user_agent") or "")[:200],
        "harness": harness(rec.get("user_agent")),
        "latency_ms": int(rec.get("latency_ms", 0)),
        "failed": bool(rec.get("failed", False)),
    }


def _labels(pairs):
    def esc(v):
        return str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")
    return "{" + ",".join(f'{k}="{esc(v)}"' for k, v in pairs) + "}"


def _num(v):
    return format(v, ".10g")


class Metrics:
    """Prometheus counters over every record the collector reads."""

    TOKEN_KINDS = ("input", "output", "cache_read", "cache_write_5m", "cache_write_1h")

    def __init__(self, plans, client_plans):
        self.plans = plans
        self.client_plans = client_plans
        self.usd = {}
        self.tokens = {}
        self.requests = {}
        self.utilization = {}
        self.harness_usd = {}
        self.projects = {}
        self.lock = threading.Lock()

    def observe(self, row):
        c, m = row["client"], row["model"]
        with self.lock:
            self.usd[(c, m)] = self.usd.get((c, m), 0.0) + row["list_usd"]
            for kind in self.TOKEN_KINDS:
                key = (c, m, kind)
                self.tokens[key] = self.tokens.get(key, 0) + row[f"{kind}_tokens"]
            hk = (c, row["harness"])
            self.harness_usd[hk] = self.harness_usd.get(hk, 0.0) + row["list_usd"]
            key = (c, m, "true" if row["failed"] else "false")
            self.requests[key] = self.requests.get(key, 0) + 1
            for name, value in row["ratelimit"].items():
                match = UTILIZATION_RE.match(name)
                if match:
                    try:
                        self.utilization[(row["subscription"], match.group(1))] = float(value)
                    except ValueError:
                        pass

    def set_projects(self, rows):
        """Replace the per-project rolling spend with a fresh ClickHouse answer."""
        projects = {}
        for r in rows:
            name = project_from_slug(r.get("slug", ""))
            for window in ("5h", "7d"):
                key = (r["client"], name, window)
                projects[key] = projects.get(key, 0.0) + float(r.get(f"usd_{window}", 0))
        with self.lock:
            self.projects = projects

    def render(self):
        out = []

        def family(name, kind, help_text, series):
            out.append(f"# HELP {name} {help_text}")
            out.append(f"# TYPE {name} {kind}")
            for labels, value in series:
                out.append(f"{name}{_labels(labels)} {_num(value)}")

        with self.lock:
            family("agent_pool_list_usd_total", "counter", "Requests priced at Anthropic list price, USD.",
                   [((("client", c), ("model", m)), v) for (c, m), v in sorted(self.usd.items())])
            family("agent_pool_tokens_total", "counter", "Tokens by kind.",
                   [((("client", c), ("model", m), ("kind", k)), v) for (c, m, k), v in sorted(self.tokens.items())])
            family("agent_pool_requests_total", "counter", "Requests through the Pool.",
                   [((("client", c), ("model", m), ("failed", f)), v) for (c, m, f), v in sorted(self.requests.items())])
            family("agent_pool_harness_usd_total", "counter", "List-price USD by client program.",
                   [((("client", c), ("harness", h)), v) for (c, h), v in sorted(self.harness_usd.items())])
            family("agent_pool_project_usd", "gauge",
                   "Rolling list-price USD per project, from claude.files (lags transcript ingest by up to an hour).",
                   [((("client", c), ("project", p), ("window", w)), v) for (c, p, w), v in sorted(self.projects.items())])
            family("agent_pool_ratelimit_utilization", "gauge",
                   "Last anthropic-ratelimit-unified-<window>-utilization an upstream sent, 0 to 1.",
                   [((("subscription", s), ("window", w)), v) for (s, w), v in sorted(self.utilization.items())])
        family("agent_pool_plan_limit_usd", "gauge", "Simulated plan limit per window, list-price USD.",
               [((("plan", p), ("window", w)), v)
                for p, windows in sorted(self.plans.items()) for w, v in sorted(windows.items())])
        family("agent_pool_client_plan", "gauge", "The plan a client is compared against (always 1).",
               [((("client", c), ("plan", p)), 1) for c, p in sorted(self.client_plans.items())])
        return "\n".join(out) + "\n"


def serve_metrics(metrics, port):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path != "/metrics":
                self.send_error(404)
                return
            body = metrics.render().encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    server = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()


class Buffer:
    def __init__(self, cap):
        self.cap = cap
        self.rows = []
        self.dropped = 0

    def add(self, rows):
        self.rows.extend(rows)
        over = len(self.rows) - self.cap
        if over > 0:
            del self.rows[:over]
            self.dropped += over

    def flush(self, send):
        if not self.rows:
            return True
        body = "".join(json.dumps(r) + "\n" for r in self.rows)
        try:
            send(body)
        except Exception as e:  # any failure keeps the rows for the next try
            log(f"insert failed, keeping {len(self.rows)} rows: {e}")
            return False
        self.rows = []
        return True


def log(msg):
    print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), msg, file=sys.stderr, flush=True)


def pop(pool_url, mgmt_key, count):
    req = urllib.request.Request(
        f"{pool_url}/v8/management/observability/usage/queue?count={count}",
        headers={"Authorization": f"Bearer {mgmt_key}"},
    )
    with urllib.request.urlopen(req, timeout=30) as r:
        data = json.load(r)
    return data if isinstance(data, list) else []


PROJECT_QUERY = """
SELECT p.client AS client, f.project AS slug,
       sumIf(p.list_usd, p.ts > now() - INTERVAL 5 HOUR) AS usd_5h,
       sum(p.list_usd) AS usd_7d
FROM claude.pool_requests AS p
LEFT JOIN (SELECT session_id, any(project) AS project FROM claude.files
           WHERE session_id != '' GROUP BY session_id) AS f ON p.session_id = f.session_id
WHERE p.ts > now() - INTERVAL 7 DAY
GROUP BY client, slug
FORMAT JSONEachRow
"""


def clickhouse_query(ch_url, user, password, sql):
    req = urllib.request.Request(
        f"{ch_url}/?{urllib.parse.urlencode({'join_use_nulls': '0'})}",
        data=sql.encode(),
        headers={"X-ClickHouse-User": user, "X-ClickHouse-Key": password},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=60) as r:
        return [json.loads(line) for line in r.read().decode().splitlines() if line]


def project_loop(metrics, ch_url, user, password, interval):
    while True:
        try:
            metrics.set_projects(clickhouse_query(ch_url, user, password, PROJECT_QUERY))
        except Exception as e:  # keep the last answer; try again next round
            log(f"project query failed: {e}")
        time.sleep(interval)


def clickhouse_sender(ch_url, user, password):
    query = urllib.parse.urlencode({
        "query": "INSERT INTO claude.pool_requests FORMAT JSONEachRow",
        "date_time_input_format": "best_effort",
        "input_format_skip_unknown_fields": "1",
    })

    def send(body):
        req = urllib.request.Request(
            f"{ch_url}/?{query}",
            data=body.encode(),
            headers={"X-ClickHouse-User": user, "X-ClickHouse-Key": password},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=30) as r:
            r.read()

    return send


def main():
    pool_url = os.environ.get("POOL_URL", "http://127.0.0.1:8317")
    mgmt_key = os.environ["MANAGEMENT_KEY"]
    send = clickhouse_sender(os.environ["CH_URL"], os.environ["CH_USER"], os.environ["CH_PASSWORD"])
    interval = float(os.environ.get("INTERVAL_SECONDS", "15"))
    buf = Buffer(cap=int(os.environ.get("BUFFER_CAP", "200000")))
    metrics = Metrics(
        plans=json.loads(os.environ.get("PLANS_JSON", "{}")),
        client_plans=json.loads(os.environ.get("CLIENT_PLANS_JSON", "{}")),
    )
    serve_metrics(metrics, int(os.environ.get("METRICS_PORT", "9108")))
    threading.Thread(
        target=project_loop,
        args=(metrics, os.environ["CH_URL"], os.environ["CH_USER"], os.environ["CH_PASSWORD"],
              float(os.environ.get("PROJECT_INTERVAL_SECONDS", "300"))),
        daemon=True,
    ).start()
    reported_drops = 0
    log("collector started")
    while True:
        try:
            while True:
                recs = pop(pool_url, mgmt_key, 500)
                rows = [to_row(r) for r in recs]
                for row in rows:
                    metrics.observe(row)
                buf.add(rows)
                if len(recs) < 500:
                    break
        except Exception as e:
            log(f"queue read failed: {e}")
        n = len(buf.rows)
        if buf.flush(send) and n:
            log(f"inserted {n} rows")
        if buf.dropped != reported_drops:
            log(f"dropped {buf.dropped - reported_drops} rows over the buffer cap")
            reported_drops = buf.dropped
        time.sleep(interval)


if __name__ == "__main__":
    main()
