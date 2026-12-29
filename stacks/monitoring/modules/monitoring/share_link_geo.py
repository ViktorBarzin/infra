#!/usr/bin/env python3
"""Daily Immich share-link geo analytics -> Pushgateway.

Answers "how many distinct people opened this share link, and from which
country?" without putting per-IP data into Prometheus labels and without
touching the Alloy ingest path (a GeoIP mmdb dependency at log-shipper
startup would couple log shipping to a download/NFS mount, which is exactly
the coupling docs forbid for monitoring-critical components).

Pipeline, once a day:
  1. The window is the 30 whole UTC days before today. Each day's per-(slug,
     ip) request/open counts are read from Loki once, with one 24h instant
     query per kind, and kept in the share-link-geo-days ConfigMap (one key
     per day). A normal morning reads only the day that just ended; the first
     run reads all 30 days, a run after missed days reads only those, and
     days that leave the window are deleted. Until 2026-12-29 every run
     re-read all 30 days, 2-5.5 GB of Loki chunk reads each morning.
  2. Download the DB-IP Country Lite database (CSV edition) - free, no
     account/license key. Licensed CC-BY 4.0: this product includes DB-IP
     data from https://db-ip.com (attribution satisfied by this notice).
  3. Sum the stored days. Classify IPs: internal/preview-proxy CIDRs are
     excluded from visitor counts (they are Viktor's own devices, the devvm,
     or Meta's WhatsApp/Messenger link-preview fetchers - fbsv.net fwdproxy
     fleet); the rest resolve to a country.
  4. PUT one metric group to the Pushgateway (replaces the previous run, so
     slugs that age out of the window disappear rather than going stale).

Pure stdlib (urllib/gzip/csv/ipaddress/bisect/array) on stock
python:3.12-alpine - no pip/apk at runtime (alert-digest pattern).
"""

import bisect
import csv
import gzip
import io
import ipaddress
import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from array import array
from datetime import date, datetime, timedelta, timezone

LOKI_URL = os.environ.get("LOKI_URL", "http://loki.monitoring.svc.cluster.local:3100")
PUSHGATEWAY_URL = os.environ.get(
    "PUSHGATEWAY_URL", "http://prometheus-prometheus-pushgateway.monitoring:9091"
)
WINDOW_DAYS = int(os.environ.get("WINDOW_DAYS", "30"))
STATE_CONFIGMAP = os.environ.get("STATE_CONFIGMAP", "share-link-geo-days")
SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"
# A stored day is never read from Loki again, so a day is read only once its
# last lines have surely arrived: a run at 00:20 UTC leaves the day that ended
# 20 minutes ago for the next run.
SETTLE = timedelta(hours=1)
DBIP_URL_TEMPLATE = os.environ.get(
    "DBIP_URL_TEMPLATE",
    "https://download.db-ip.com/free/dbip-country-lite-{month}.csv.gz",
)
# Internal ranges + Meta's link-preview/fwdproxy ranges (AS32934). Excluded
# from visitor counts; reported via immich_share_link_excluded_ips instead.
EXCLUDE_CIDRS = [
    ipaddress.ip_network(c.strip())
    for c in os.environ.get(
        "EXCLUDE_CIDRS",
        "10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,127.0.0.0/8,169.254.0.0/16,"
        "100.64.0.0/10,fc00::/7,::1/128,"
        "31.13.24.0/21,31.13.64.0/18,66.220.144.0/20,69.63.176.0/20,"
        "69.171.224.0/19,74.119.76.0/22,102.132.96.0/20,103.4.96.0/22,"
        "129.134.0.0/16,157.240.0.0/16,173.252.64.0/18,179.60.192.0/22,"
        "185.60.216.0/22,204.15.20.0/22",
    ).split(",")
]

# LogQL: keep in sync with the recording rules in loki.tf ("immich-immich" is
# the main Immich router token; immich-frame kiosk routers don't match it).
#
# GUARDS (load-bearing, mirror loki.tf): slug and ip extraction is ANCHORED to
# the JSON key name, not to a position in the line, because log lines carry
# attacker-controlled User-Agent and Referer values and an unanchored regexp
# would let any client mint arbitrary slug label values via a crafted header.
# The access log became JSON on 2026-09-01; the anchor moved with it and got
# stronger. Traefik escapes `"` as `\"` inside every string value, so the
# literal sequence `"RequestPath":"` cannot occur inside a header value, and
# `[^"]*` can never cross out of one field into another. Status 2xx/304 is
# still required: Immich 404s unknown /s/<slug> and 401s bad ?slug= API calls,
# so junk-slug probes don't count.
#
# `&` reaches Loki HTML-escaped as `\u0026` (Traefik's JSON encoder), so the
# requests query must accept both separators — matching a bare `&` alone
# silently returns nothing.
SLUG_RE = r"(?P<slug>[A-Za-z0-9][A-Za-z0-9_-]{0,63})"
IP_RE = r'"ClientHost":"(?P<ip>[0-9a-fA-F.:]+)"'
JSON_STATUS = r' | json status="DownstreamStatus" | status =~ "2..|304"'
# container="traefik" keeps the nginx auth-proxy / bot-block-proxy streams —
# same namespace, still CLF — out of the scan.
STREAM = r'{namespace="traefik", container="traefik"}'
Q_REQUESTS = (
    r'sum by (slug, ip) (count_over_time(' + STREAM + r' |= "immich-immich"'
    r' |= "slug="'
    r' | regexp `"RequestPath":"[^"]*(?:[?&]|\\u0026)slug=' + SLUG_RE + r'`'
    r' | regexp `' + IP_RE + r'`'
    r' | slug != "" | ip != ""' + JSON_STATUS + r' [24h]))'
)
Q_OPENS = (
    r'sum by (slug, ip) (count_over_time(' + STREAM + r' |= "immich-immich"'
    r' |~ `"RequestMethod":"(GET|HEAD)"`'
    r' |~ `"RequestPath":"/s/`'
    r' | regexp `"RequestPath":"/s/' + SLUG_RE + r'[?/"]`'
    r' | regexp `' + IP_RE + r'`'
    r' | slug != "" | ip != ""' + JSON_STATUS + r' [24h]))'
)


def http_get(url, timeout=300):
    req = urllib.request.Request(url, headers={"User-Agent": "share-link-geo/1.0"})
    return urllib.request.urlopen(req, timeout=timeout)


def load_dbip():
    """Download + parse DB-IP Country Lite. Returns (v4 arrays, v6 lists)."""
    now = datetime.now(timezone.utc)
    months = [now.strftime("%Y-%m"), (now.replace(day=1) - timedelta(days=1)).strftime("%Y-%m")]
    raw, used_month, last_err = None, None, None
    for month in months:
        url = DBIP_URL_TEMPLATE.format(month=month)
        try:
            with http_get(url) as resp:
                raw = resp.read()
            used_month = month
            break
        except urllib.error.HTTPError as e:  # month not published yet -> previous
            last_err = e
    if raw is None:
        raise RuntimeError(f"DB-IP download failed for {months}: {last_err}")

    v4_starts, v4_ends, v4_ccs = array("Q"), array("Q"), []
    v6 = []  # (start_int, end_int, cc) - 128-bit ints don't fit array('Q')
    with gzip.open(io.BytesIO(raw), "rt", encoding="utf-8", errors="replace") as fh:
        for row in csv.reader(fh):
            if len(row) < 3:
                continue
            try:
                start, end = ipaddress.ip_address(row[0]), ipaddress.ip_address(row[1])
            except ValueError:
                continue
            if start.version == 4:
                v4_starts.append(int(start))
                v4_ends.append(int(end))
                v4_ccs.append(row[2])
            else:
                v6.append((int(start), int(end), row[2]))
    v6.sort(key=lambda t: t[0])
    if len(v4_starts) < 100_000:  # sanity: a truncated download would undercount
        raise RuntimeError(f"DB-IP v4 table suspiciously small: {len(v4_starts)} rows")
    print(f"dbip loaded ({used_month}): {len(v4_starts)} v4 + {len(v6)} v6 ranges", flush=True)
    return v4_starts, v4_ends, v4_ccs, v6


def country_of(ip_str, v4_starts, v4_ends, v4_ccs, v6):
    try:
        ip = ipaddress.ip_address(ip_str)
    except ValueError:
        return "unknown"
    n = int(ip)
    if ip.version == 4:
        i = bisect.bisect_right(v4_starts, n) - 1
        if i >= 0 and v4_ends[i] >= n:
            return v4_ccs[i]
    else:
        i = bisect.bisect_right(v6, (n, 2**128, "")) - 1
        if i >= 0 and v6[i][1] >= n:
            return v6[i][2]
    return "unknown"


def is_excluded(ip_str):
    try:
        ip = ipaddress.ip_address(ip_str)
    except ValueError:
        return True
    return any(ip in net for net in EXCLUDE_CIDRS)


def loki_instant(query, at_epoch):
    params = urllib.parse.urlencode({"query": query, "time": str(at_epoch)})
    with http_get(f"{LOKI_URL}/loki/api/v1/query?{params}") as resp:
        body = json.load(resp)
    if body.get("status") != "success":
        raise RuntimeError(f"loki query failed: {body}")
    return body["data"]["result"]


def window(now):
    """The WINDOW_DAYS whole UTC days that ended before now - SETTLE, oldest first."""
    last = (now - SETTLE).date() - timedelta(days=1)
    return [last - timedelta(days=k) for k in range(WINDOW_DAYS - 1, -1, -1)]


def fetch_day(day):
    """One UTC day from Loki: {"requests": {slug: {ip: n}}, "opens": {...}}."""
    end = int(datetime(day.year, day.month, day.day, tzinfo=timezone.utc).timestamp()) + 86400
    out = {}
    for kind, query in (("requests", Q_REQUESTS), ("opens", Q_OPENS)):
        by_slug = out[kind] = {}
        for series in loki_instant(query, end):  # covers (end - 24h, end]
            slug = series["metric"].get("slug", "")
            ip = series["metric"].get("ip", "")
            if slug and ip:
                by_ip = by_slug.setdefault(slug, {})
                by_ip[ip] = by_ip.get(ip, 0) + int(float(series["value"][1]))
    return out


def combine(days):
    """Sum per-day results into ({slug: {ip: n}} requests, same for opens)."""
    total = {"requests": {}, "opens": {}}
    for day in days:
        for kind, by_slug in day.items():
            for slug, by_ip in by_slug.items():
                acc = total[kind].setdefault(slug, {})
                for ip, n in by_ip.items():
                    acc[ip] = acc.get(ip, 0) + n
    return total["requests"], total["opens"]


def configmap(method, body=None):
    """GET or merge-PATCH the job's own ConfigMap; returns its data."""
    def sa(name):
        with open(f"{SA_DIR}/{name}", encoding="utf-8") as fh:
            return fh.read().strip()

    host = os.environ["KUBERNETES_SERVICE_HOST"]
    port = os.environ.get("KUBERNETES_SERVICE_PORT", "443")
    url = f"https://{host}:{port}/api/v1/namespaces/{sa('namespace')}/configmaps/{STATE_CONFIGMAP}"
    headers = {"Authorization": f"Bearer {sa('token')}"}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/merge-patch+json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    ctx = ssl.create_default_context(cafile=f"{SA_DIR}/ca.crt")
    with urllib.request.urlopen(req, timeout=30, context=ctx) as resp:
        return json.load(resp).get("data") or {}


def main():
    now = datetime.fromtimestamp(time.time(), timezone.utc)
    days = [d.isoformat() for d in window(now)]
    stored = configmap("GET")
    gone = [key for key in stored if key not in days]
    if gone:  # a null in a merge patch deletes the key
        configmap("PATCH", {"data": {key: None for key in gone}})
    missing = [key for key in days if key not in stored]
    for key in missing:  # saved one by one, so a failed run keeps its progress
        stored[key] = json.dumps(fetch_day(date.fromisoformat(key)), sort_keys=True)
        configmap("PATCH", {"data": {key: stored[key]}})
    print(f"window {days[0]}..{days[-1]}: read {len(missing)} day(s) from Loki "
          f"{missing}, dropped {len(gone)}", flush=True)
    requests_by, opens_by = combine(json.loads(stored[key]) for key in days)

    v4s, v4e, v4c, v6 = load_dbip()
    slugs = sorted(set(requests_by) | set(opens_by))

    # Text exposition requires all samples of a metric family to be grouped
    # under one TYPE line - collect per-family, then emit family by family.
    fam = {
        "immich_share_link_unique_ips": [],
        "immich_share_link_unique_ips_by_country": [],
        "immich_share_link_excluded_ips": [],
        "immich_share_link_requests_window": [],
        "immich_share_link_opens_window": [],
    }
    for slug in slugs:
        ips = set(requests_by.get(slug, {})) | set(opens_by.get(slug, {}))
        external = [ip for ip in ips if not is_excluded(ip)]
        excluded = len(ips) - len(external)
        by_country = {}
        for ip in external:
            cc = country_of(ip, v4s, v4e, v4c, v6)
            by_country[cc] = by_country.get(cc, 0) + 1
        fam["immich_share_link_unique_ips"].append(
            f'immich_share_link_unique_ips{{slug="{slug}"}} {len(external)}'
        )
        for cc, cnt in sorted(by_country.items()):
            fam["immich_share_link_unique_ips_by_country"].append(
                f'immich_share_link_unique_ips_by_country{{slug="{slug}",country="{cc}"}} {cnt}'
            )
        fam["immich_share_link_excluded_ips"].append(
            f'immich_share_link_excluded_ips{{slug="{slug}"}} {excluded}'
        )
        fam["immich_share_link_requests_window"].append(
            f'immich_share_link_requests_window{{slug="{slug}"}} '
            f"{sum(requests_by.get(slug, {}).values())}"
        )
        fam["immich_share_link_opens_window"].append(
            f'immich_share_link_opens_window{{slug="{slug}"}} '
            f"{sum(opens_by.get(slug, {}).values())}"
        )
        print(f"{slug}: {len(external)} external IPs {by_country}, "
              f"{excluded} excluded", flush=True)

    lines = [
        "# HELP immich_share_link_unique_ips Distinct external visitor IPs per share link over the window (internal + preview-bot CIDRs excluded)"
    ]
    for name, samples in fam.items():
        lines.append(f"# TYPE {name} gauge")
        lines += samples
    lines.append("# TYPE share_link_geo_window_hours gauge")
    lines.append(f"share_link_geo_window_hours {WINDOW_DAYS * 24}")
    lines.append("# TYPE share_link_geo_last_success_timestamp gauge")
    lines.append(f"share_link_geo_last_success_timestamp {int(time.time())}")
    payload = "\n".join(lines) + "\n"

    req = urllib.request.Request(
        f"{PUSHGATEWAY_URL}/metrics/job/share-link-geo",
        data=payload.encode(),
        method="PUT",
        headers={"Content-Type": "text/plain"},
    )
    with urllib.request.urlopen(req, timeout=60) as resp:
        resp.read()
    print(f"pushed {len(slugs)} slugs to pushgateway", flush=True)


if __name__ == "__main__":
    try:
        main()
    except Exception as e:
        print(f"FATAL: {e}", file=sys.stderr, flush=True)
        sys.exit(1)
