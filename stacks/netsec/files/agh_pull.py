#!/usr/bin/env python3
"""netsec-agh: copies the Sofia Flint's AdGuard Home query log into netsec.

AdGuard Home (AGH) answers the Sofia household's DNS on the Flint and keeps its
query log in memory only: a ring of querylog size_memory entries, lost when
AGH restarts. Every 5 minutes this process opens one SSH session to the Flint.
The router key runs only files/sofia_agh_querylog.sh, which reads request
lines on stdin and answers each with one /control/querylog page through the
router's own reader, /usr/bin/sofia-agh-querylog. This side decides which
pages to ask for.

Each run asks for the entries since the newest row it already stored,
less OVERLAP, and inserts the ones not yet stored into netsec.technitium with
instance 'agh', in the same columns as the Technitium rows, so every query on
that table and its technitium_hourly rollup covers the household too. AGH
records a lookup when it ends but stamps it with its start time, and pages
are cut in the order lookups ended, so BLOCK_WINDOW pads every page boundary.

When the ring holds nothing as old as the threshold, entries were lost:
the ring was too small for one interval's traffic, or this process was down.
Gaps after this process started are counted in netsec_agh_gaps_total
(alert NetsecAghEntriesLost); gaps while the cluster was down are accepted.

Env: CH_URL, NETSEC_WRITER_PASSWORD, PUSHGATEWAY, ROUTER, SSH_KEY,
KNOWN_HOSTS. Tests: python3 agh_pull_test.py.
"""
import datetime as dt
import ipaddress
import json
import os
import re
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request

# One insert, so one new part in technitium and one in technitium_hourly, per
# run: every minute made about 120 parts an hour on the R730's SAS disks
# (2026-12-29, Viktor approved rows up to 5 minutes late).
INTERVAL = 300
OVERLAP = dt.timedelta(seconds=60)
# Longest lookup AGH can be busy with: its upstream timeout is 10 s.
BLOCK_WINDOW = dt.timedelta(seconds=30)
MIN_LIMIT, MAX_LIMIT, FIRST_RUN_LIMIT = 200, 2000, 1000
MAX_PAGES = 50
SESSION_TIMEOUT = 45

BLOCKING_REASONS = frozenset({
    "FilteredBlackList", "FilteredSafeBrowsing", "FilteredParental", "FilteredBlockedService", "FilteredInvalid",
})
COLUMNS = ("ts", "dlid", "instance", "server", "client_ip", "protocol", "response", "blocked",
           "rcode", "qname", "qtype", "response_rtt", "answer", "reason")
_TIME_RE = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?(Z|[+-]\d\d:\d\d)$")
_LOOPBACK = frozenset({"127.0.0.1", "::1"})
UTC = dt.timezone.utc


# --- pure seams -------------------------------------------------------------

def parse_time(text):
    """AGH's RFC 3339 time with up to nanoseconds, any offset -> aware UTC datetime (microseconds)."""
    m = _TIME_RE.match(text)
    if not m:
        raise ValueError("bad AGH time %r" % text)
    base, frac, zone = m.groups()
    t = dt.datetime.fromisoformat(base + ("+00:00" if zone == "Z" else zone))
    micro = int(((frac or "") + "000000")[:6])
    return t.replace(microsecond=micro).astimezone(UTC)


def ch_time(t):
    """The text ClickHouse's toString() gives for a DateTime64(6, 'UTC')."""
    return "%s.%06d" % (t.strftime("%Y-%m-%d %H:%M:%S"), t.microsecond)


def ch_ip(addr):
    """The text IPv6NumToString() gives for the address once stored in an IPv6 column."""
    ip = ipaddress.ip_address(addr)
    return "::ffff:%s" % ip if ip.version == 4 else ip.compressed


def client_of(entry):
    """The device: dnsmasq forwards with an ECS /32 (or /128), so a loopback client is the router itself only without one."""
    client = entry.get("client") or ""
    ecs = entry.get("ecs") or ""
    if client in _LOOPBACK and "/" in ecs:
        net, bits = ecs.split("/", 1)
        if bits in ("32", "128"):
            return net
    return client


def entry_row(entry):
    """One /control/querylog entry -> a netsec.technitium row (dict), or None for an entry without a name."""
    q = entry.get("question") or {}
    name = (q.get("name") or "").rstrip(".")
    client = client_of(entry)
    if not name or not client:
        return None
    reason = entry.get("reason") or ""
    blocked = reason in BLOCKING_REASONS
    detail = entry.get("service_name") or ""
    if not detail:
        rules = entry.get("rules") or []
        detail = (rules[0].get("text") or "") if rules else ""
    if blocked:
        response = "blocked"
    elif reason.startswith("Rewrite") or reason == "FilteredSafeSearch":
        response = "rewritten"
    elif entry.get("cached"):
        response = "cached"
    else:
        response = "recursive"
    return {
        "ts": ch_time(parse_time(entry["time"])),
        "dlid": 0,
        "instance": "agh",
        "server": "flint",
        "client_ip": ch_ip(client),
        "protocol": entry.get("client_proto") or "dns",
        "response": response,
        "blocked": blocked,
        "rcode": entry.get("status") or "",
        "qname": name,
        "qtype": q.get("type") or "",
        "response_rtt": float(entry.get("elapsedMs") or 0),
        "answer": ", ".join("%s %s" % (a.get("type", ""), a.get("value", "")) for a in entry.get("answer") or []),
        "reason": ("%s %s" % (reason, detail)) if detail else reason,
    }


def request_line(limit, older_than):
    """A request for files/sofia_agh_querylog.sh: AGH query-string parameters, only [0-9A-Za-z=&:._-]."""
    line = "limit=%d" % limit
    if older_than is not None:
        line += "&older_than=" + older_than.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
    return line


def page_done(times, threshold, limit):
    """True once a page needs no older page after it.

    A page shorter than its limit holds the rest of the ring. Otherwise it is
    enough once its oldest entry is BLOCK_WINDOW older than the threshold: an
    entry that ended before every entry on the page started at most
    BLOCK_WINDOW after the page's oldest start. Without a threshold (the first
    run) the whole ring is read.
    """
    if len(times) < limit:
        return True
    if threshold is None:
        return False
    return min(times) + BLOCK_WINDOW < threshold


def rows_to_insert(rows, seen, threshold):
    """Rows at or after the threshold whose (ts, client_ip, qname, qtype) is neither stored nor repeated."""
    floor = ch_time(threshold) if threshold is not None else ""
    out, keys = [], set(seen)
    for r in rows:
        key = (r["ts"], r["client_ip"], r["qname"], r["qtype"])
        if r["ts"] < floor or key in keys:
            continue
        keys.add(key)
        out.append(r)
    return out


def next_limit(inserted):
    """Page size for the next run: about three runs of the last run's traffic."""
    return max(MIN_LIMIT, min(MAX_LIMIT, 3 * inserted + MIN_LIMIT))


# --- I/O --------------------------------------------------------------------

CH_URL = os.environ.get("CH_URL", "http://clickhouse.claude-sessions.svc.cluster.local:8123").rstrip("/")
PUSHGATEWAY = os.environ.get("PUSHGATEWAY", "http://prometheus-prometheus-pushgateway.monitoring:9091").rstrip("/")
ROUTER = os.environ.get("ROUTER", "root@192.168.1.1")
SSH_KEY = os.environ.get("SSH_KEY", "/ssh/id_ed25519")
KNOWN_HOSTS = os.environ.get("KNOWN_HOSTS", "/etc/netsec-agh/known_hosts")


def ch(query, body=None):
    req = urllib.request.Request(
        CH_URL + "/?" + urllib.parse.urlencode({"query": query}), data=body,
        headers={"X-ClickHouse-User": "netsec_writer",
                 "X-ClickHouse-Key": os.environ.get("NETSEC_WRITER_PASSWORD", "")})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return resp.read().decode()


def stored_newest():
    micros = int(ch("SELECT toUnixTimestamp64Micro(max(ts)) FROM netsec.technitium WHERE instance = 'agh'").strip() or 0)
    return dt.datetime.fromtimestamp(micros / 1e6, UTC) if micros > 0 else None


def stored_keys(threshold):
    text = ch("SELECT toString(ts), IPv6NumToString(client_ip), qname, qtype FROM netsec.technitium"
              " WHERE instance = 'agh' AND ts >= toDateTime64('%s', 6, 'UTC') FORMAT TSV" % ch_time(threshold))
    return {tuple(line.split("\t")) for line in text.splitlines() if line}


def insert(rows):
    body = "\n".join(json.dumps({c: r[c] for c in COLUMNS}) for r in rows).encode()
    ch("INSERT INTO netsec.technitium (%s) FORMAT JSONEachRow" % ", ".join(COLUMNS), body)


def fetch(threshold, limit):
    """One SSH session: -> (enabled, entries, ring_exhausted, pages)."""
    proc = subprocess.Popen(
        ["ssh", "-C", "-T", "-i", SSH_KEY, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
         "-o", "UserKnownHostsFile=" + KNOWN_HOSTS, "-o", "ServerAliveInterval=10", ROUTER],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    timer = threading.Timer(SESSION_TIMEOUT, proc.kill)
    timer.start()
    try:
        first = proc.stdout.readline().strip()
        if not first.startswith("enabled="):
            raise RuntimeError("router said %r" % first[:200])
        if first != "enabled=1":
            return False, [], False, 0
        entries, older, exhausted, pages = [], None, False, 0
        while pages < MAX_PAGES:
            proc.stdin.write(request_line(limit, older) + "\n")
            proc.stdin.flush()
            line = proc.stdout.readline()
            pages += 1
            if not line.strip():
                raise RuntimeError("empty answer from AGH")
            data = json.loads(line).get("data") or []
            entries.extend(data)
            times = [parse_time(e["time"]) for e in data]
            if page_done(times, threshold, limit):
                exhausted = len(times) < limit
                break
            nxt = min(times) + BLOCK_WINDOW
            if older is not None and nxt >= older:
                nxt = min(times)  # more than a page within BLOCK_WINDOW: step without padding
            if older is not None and nxt >= older:
                raise RuntimeError("paging made no progress at %s" % older)
            older = nxt
        return True, entries, exhausted, pages
    finally:
        # communicate() closes stdin, which ends the router's read loop.
        try:
            _, err = proc.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            _, err = proc.communicate()
        timer.cancel()
        if err.strip():
            sys.stderr.write("ssh: %s\n" % err.strip()[:500])


def push(metrics):
    body = "".join("%s %s\n" % kv for kv in metrics.items()).encode()
    req = urllib.request.Request(PUSHGATEWAY + "/metrics/job/netsec-agh", data=body, method="PUT")
    with urllib.request.urlopen(req, timeout=10):
        pass


def main():
    limit, gaps, first = MIN_LIMIT, 0, True
    while True:
        started = time.monotonic()
        try:
            newest = stored_newest()
            threshold = newest - OVERLAP if newest else None
            enabled, entries, exhausted, pages = fetch(threshold, limit if threshold else FIRST_RUN_LIMIT)
            rows = [r for r in (entry_row(e) for e in entries) if r]
            new = rows_to_insert(rows, stored_keys(threshold) if threshold else set(), threshold)
            if new:
                insert(new)
            oldest = min((r["ts"] for r in rows), default=None)
            if enabled and exhausted and threshold and oldest and oldest > ch_time(threshold):
                sys.stderr.write("gap: the ring starts at %s, after the threshold %s\n" % (oldest, ch_time(threshold)))
                if not first:
                    gaps += 1
            stamps = [newest.timestamp()] if newest else []
            stamps += [dt.datetime.fromisoformat(r["ts"] + "+00:00").timestamp() for r in new]
            newest_ts = max(stamps, default=0)
            print("enabled=%d pages=%d fetched=%d inserted=%d limit=%d" % (enabled, pages, len(entries), len(new), limit),
                  flush=True)
            limit = next_limit(len(new))
            first = False
            push({
                "netsec_agh_pull_last_success_timestamp": int(time.time()),
                "netsec_agh_enabled": int(enabled),
                "netsec_agh_newest_row_timestamp": int(newest_ts),
                "netsec_agh_rows_inserted": len(new),
                "netsec_agh_gaps_total": gaps,
            })
        except Exception as e:  # noqa: BLE001 - one bad run must not stop the loop
            sys.stderr.write("cycle failed: %s: %s\n" % (type(e).__name__, e))
        time.sleep(max(1, INTERVAL - (time.monotonic() - started)))


if __name__ == "__main__":
    main()
