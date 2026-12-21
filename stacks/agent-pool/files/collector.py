"""Copy the Pool's usage records into ClickHouse (spec 003: usage.table, usage.no-secret).

CLIProxyAPI keeps each usage record in memory for at most an hour. This loop
pops them from GET /v8/management/observability/usage/queue on the same pod and
inserts them into claude.pool_requests. A failed insert keeps the rows and
retries; past the cap the oldest rows are dropped and counted in the log.

The record carries the caller's Client key, and for a config-held upstream
key its source is that key. Only the name inside the Client key
(pool-<name>-<40 hex>) and a hash of a key source are stored.
"""

import hashlib
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request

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


def to_row(rec):
    tokens = rec.get("tokens") or {}
    return {
        "ts": rec.get("timestamp", ""),
        "request_id": rec.get("request_id", ""),
        "client": client_name(rec.get("api_key", "")),
        "subscription": str(rec.get("auth_index", "")),
        "account": account_label(rec.get("source", "")),
        "auth_type": rec.get("auth_type", ""),
        "provider": rec.get("provider", ""),
        "model": rec.get("model", ""),
        "alias": rec.get("alias", ""),
        "endpoint": rec.get("endpoint", ""),
        "input_tokens": int(tokens.get("input_tokens", 0)),
        "output_tokens": int(tokens.get("output_tokens", 0)),
        "reasoning_tokens": int(tokens.get("reasoning_tokens", 0)),
        "cached_tokens": int(tokens.get("cached_tokens", 0)),
        "total_tokens": int(tokens.get("total_tokens", 0)),
        "latency_ms": int(rec.get("latency_ms", 0)),
        "failed": bool(rec.get("failed", False)),
    }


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
    reported_drops = 0
    log("collector started")
    while True:
        try:
            while True:
                recs = pop(pool_url, mgmt_key, 500)
                buf.add([to_row(r) for r in recs])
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
