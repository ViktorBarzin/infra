#!/usr/bin/env python3
"""Push GitGuardian's open secret incidents to Prometheus.

Runs as the gitguardian task of the Loop in the Pushgateway's pod
(gitguardian.tf). Lists the incidents in status TRIGGERED or ASSIGNED and PUTs them to the Pushgateway:

    gitguardian_incident_open{incident_id,detector,validity,severity}
                                                 when GitGuardian found it, epoch seconds
    gitguardian_open_incidents                   number of open incidents
    gitguardian_last_success_timestamp_seconds   when this run finished

The PUT replaces the whole group, so an incident that was resolved or ignored
drops out at the next run. GitGuardianIncidentOpen fires per incident and the
alert fixer works it; GitGuardianPollStale fires when no run has succeeded for
3 hours.

One attempt per run: a 401, 403 or 429 stops the run and pushes nothing.
A free-plan personal access token allows 50 requests a minute; a run makes
one request per 100 open incidents, plus one per status.

Tests: python3 gitguardian_test.py
"""
import datetime
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

API = "https://api.gitguardian.com/v1"
PUSHGATEWAY_URL = os.environ.get("PUSHGATEWAY_URL", "http://prometheus-prometheus-pushgateway.monitoring:9091")
OPEN_STATUSES = ("TRIGGERED", "ASSIGNED")
MAX_PAGES = int(os.environ.get("MAX_PAGES", "20"))
DRY_RUN = os.environ.get("DRY_RUN") == "1"

PLAIN = re.compile(r"^[A-Za-z0-9_.-]{1,64}$")
NEXT = re.compile(r'<(https://api\.gitguardian\.com/v1/[^>]+)>;\s*rel="next"')


class ApiRefused(Exception):
    def __init__(self, status):
        super().__init__("GitGuardian answered HTTP %d" % status)
        self.status = status


def _label(value):
    return value if isinstance(value, str) and PLAIN.match(value) else "unknown"


def _epoch(value):
    try:
        return int(datetime.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp())
    except (AttributeError, TypeError, ValueError):
        return 0


def parse_incidents(raw):
    """Return the open incidents as plain label dicts, oldest id first, no duplicates."""
    out = {}
    for inc in raw:
        if not isinstance(inc, dict) or inc.get("status") not in OPEN_STATUSES:
            continue
        iid = inc.get("id")
        if not isinstance(iid, int) or isinstance(iid, bool) or iid in out:
            continue
        detector = inc.get("detector") if isinstance(inc.get("detector"), dict) else {}
        out[iid] = {
            "incident_id": str(iid),
            "detector": _label(detector.get("name")),
            "validity": _label(inc.get("validity")),
            "severity": _label(inc.get("severity")),
            "date": _epoch(inc.get("date")),
        }
    return [out[k] for k in sorted(out)]


def metrics_text(incidents, now):
    lines = ["# TYPE gitguardian_incident_open gauge"]
    lines += ['gitguardian_incident_open{incident_id="%s",detector="%s",validity="%s",severity="%s"} %d'
              % (i["incident_id"], i["detector"], i["validity"], i["severity"], i["date"]) for i in incidents]
    lines += [
        "# TYPE gitguardian_open_incidents gauge",
        "gitguardian_open_incidents %d" % len(incidents),
        "# TYPE gitguardian_last_success_timestamp_seconds gauge",
        "gitguardian_last_success_timestamp_seconds %d" % now,
    ]
    return "\n".join(lines) + "\n"


def next_link(header):
    m = NEXT.search(header or "")
    return m.group(1) if m else None


def fetch_open_incidents(get, max_pages=MAX_PAGES):
    """get(url) -> (list, link header). Follows the cursor of each open status."""
    out = []
    for status in OPEN_STATUSES:
        url = "%s/incidents/secrets?status=%s&per_page=100" % (API, status)
        pages = 0
        while url:
            pages += 1
            if pages > max_pages:
                raise RuntimeError("more than %d pages of %s incidents" % (max_pages, status))
            page, link = get(url)
            if not isinstance(page, list):
                raise RuntimeError("GitGuardian returned no incident list")
            out += page
            url = next_link(link)
    return out


def http_get(token):
    def get(url):
        req = urllib.request.Request(url, headers={"Authorization": "Token %s" % token,
                                                   "User-Agent": "homelab-gitguardian/1"})
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                return json.load(resp), resp.headers.get("Link")
        except urllib.error.HTTPError as e:
            if e.code in (401, 403, 429):
                raise ApiRefused(e.code) from None
            raise
    return get


def push_metrics(text):
    if DRY_RUN:
        print(text, end="")
        return
    req = urllib.request.Request("%s/metrics/job/gitguardian" % PUSHGATEWAY_URL, data=text.encode("utf-8"),
                                 method="PUT", headers={"Content-Type": "text/plain; version=0.0.4"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        if resp.status >= 300:
            raise RuntimeError("Pushgateway PUT failed: HTTP %d" % resp.status)


def main():
    token = os.environ.get("GITGUARDIAN_TOKEN", "").strip()
    if not token:
        raise RuntimeError("GITGUARDIAN_TOKEN is empty")
    incidents = parse_incidents(fetch_open_incidents(http_get(token)))
    push_metrics(metrics_text(incidents, int(time.time())))
    print("gitguardian: pushed %d open incidents" % len(incidents))


if __name__ == "__main__":
    try:
        main()
    except Exception as e:  # GitGuardianPollStale covers a lasting failure
        print("gitguardian: %s" % e, file=sys.stderr)
        sys.exit(1)
