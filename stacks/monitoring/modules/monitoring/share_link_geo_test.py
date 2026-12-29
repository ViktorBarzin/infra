#!/usr/bin/env python3
"""Tests for share_link_geo.py. Run: python3 share_link_geo_test.py

The job runs for real against fakes of everything it talks to over HTTP:
Loki, the DB-IP download, the Pushgateway and the Kubernetes API (its
per-day ConfigMap). Loki answers from a fixed list of log events, so each
test can say what a correct 30-day result is (`expected`) and how much of
Loki a run read. No network.
"""

import gzip
import io
import json
import os
import re
import shutil
import ssl
import sys
import tempfile
import unittest
import urllib.parse
from datetime import datetime, timedelta, timezone
from unittest import mock

import share_link_geo as job

DAY = 86400
# A run at the CronJob's hour, 06:45 UTC on 2026-12-29.
T0 = int(datetime(2026, 12, 29, 6, 45, tzinfo=timezone.utc).timestamp())
MIDNIGHT0 = int(datetime(2026, 12, 29, tzinfo=timezone.utc).timestamp())


def _events():
    """(epoch, kind, slug, ip) log events from 45 days before T0 to T0 + 5 days."""
    ev = []
    visitors = ["81.2.69.10", "81.2.69.11", "85.10.1.1", "93.184.216.34", "2a01:4f8::1"]
    for d in range(-45, 6):
        base = MIDNIGHT0 + d * DAY
        ev.append((base + 3600 * 10, "requests", "wedding", visitors[d % 5]))
        ev.append((base + 3600 * 10 + 5, "requests", "wedding", visitors[d % 5]))
        ev.append((base + 3600 * 11, "opens", "wedding", visitors[(d + 1) % 5]))
        if d % 3 == 0:
            ev.append((base + 3600 * 15, "requests", "trip", visitors[(d + 2) % 5]))
        if d % 7 == 0:
            ev.append((base + 3600 * 12, "requests", "wedding", "10.0.10.5"))  # LAN
            ev.append((base + 3600 * 12, "opens", "trip", "157.240.1.2"))  # Meta preview
        # Exactly midnight belongs to the day that ends there.
        ev.append((base, "requests", "midnight", visitors[(d + 3) % 5]))
        # Between 00:00 and the 06:45 run: the next morning's run counts it.
        ev.append((base + 3600 * 3, "opens", "early", visitors[d % 4]))
    # Seen only before the 06:45 run on 12-29: that run must not count it yet.
    ev.append((MIDNIGHT0 + 3600 * 3, "requests", "edge", "93.184.216.99"))
    return ev


EVENTS = _events()


def expected(end):
    """The pushed samples for the 30 whole days ending at `end`, from EVENTS."""
    req, opens = {}, {}
    for t, kind, slug, ip in EVENTS:
        if end - 30 * DAY < t <= end:
            by = (req if kind == "requests" else opens).setdefault(slug, {})
            by[ip] = by.get(ip, 0) + 1
    country = {"81": "GB", "85": "BG", "93": "DE"}
    out = {"share_link_geo_window_hours": 720.0}
    for slug in set(req) | set(opens):
        ips = set(req.get(slug, {})) | set(opens.get(slug, {}))
        ext = [ip for ip in ips if not ip.startswith(("10.", "157.240."))]
        out[f'immich_share_link_unique_ips{{slug="{slug}"}}'] = float(len(ext))
        out[f'immich_share_link_excluded_ips{{slug="{slug}"}}'] = float(len(ips) - len(ext))
        cc = {}
        for ip in ext:
            c = "FR" if ":" in ip else country.get(ip.split(".")[0], "ZZ")
            cc[c] = cc.get(c, 0) + 1
        for c, n in cc.items():
            out[f'immich_share_link_unique_ips_by_country{{slug="{slug}",country="{c}"}}'] = float(n)
        out[f'immich_share_link_requests_window{{slug="{slug}"}}'] = float(sum(req.get(slug, {}).values()))
        out[f'immich_share_link_opens_window{{slug="{slug}"}}'] = float(sum(opens.get(slug, {}).values()))
    return out


def _dbip_gz():
    """A DB-IP Country Lite CSV: all of IPv4 in /15 blocks, one IPv6 range."""
    country = {81: "GB", 85: "BG", 93: "DE"}
    rows = []
    for i in range(2**17):
        start = i << 15
        a = start >> 24
        lo = ".".join(str((start >> s) & 255) for s in (24, 16, 8, 0))
        end = start + 2**15 - 1
        hi = ".".join(str((end >> s) & 255) for s in (24, 16, 8, 0))
        rows.append(f"{lo},{hi},{country.get(a, 'ZZ')}")
    rows.append("2a01::,2a01:ffff:ffff:ffff:ffff:ffff:ffff:ffff,FR")
    return gzip.compress(("\n".join(rows) + "\n").encode())


DBIP = _dbip_gz()


class Cluster:
    """Fakes for every HTTP endpoint the job calls, sharing one ConfigMap."""

    def __init__(self, fail_after_queries=None):
        self.configmap = {}
        self.loki_calls = []  # (kind, start, end): the query covered (start, end]
        self.pushed = None
        self.fail_after_queries = fail_after_queries

    def urlopen(self, req, timeout=None, context=None):
        url = req.full_url if hasattr(req, "full_url") else req
        method = req.get_method() if hasattr(req, "get_method") else "GET"
        parsed = urllib.parse.urlparse(url)
        if url.startswith(job.LOKI_URL + "/loki/api/v1/query?"):
            return self._loki(urllib.parse.parse_qs(parsed.query))
        if "db-ip.com" in url:
            return io.BytesIO(DBIP)
        if url.startswith(job.PUSHGATEWAY_URL):
            assert method == "PUT", method
            self.pushed = req.data.decode()
            return io.BytesIO(b"")
        if parsed.path.endswith("/configmaps/share-link-geo-days"):
            assert parsed.path.startswith("/api/v1/namespaces/monitoring/"), parsed.path
            if method == "PATCH":
                assert req.headers["Content-type"] == "application/merge-patch+json"
                for k, v in json.loads(req.data)["data"].items():
                    if v is None:
                        self.configmap.pop(k, None)
                    else:
                        self.configmap[k] = v
            return io.BytesIO(json.dumps({"data": dict(self.configmap)}).encode())
        raise AssertionError(f"unexpected request {method} {url}")

    def _loki(self, qs):
        if self.fail_after_queries is not None and len(self.loki_calls) >= self.fail_after_queries:
            raise OSError("loki unavailable")
        q, at = qs["query"][0], int(float(qs["time"][0]))
        kind = "opens" if '"RequestPath":"/s/' in q else "requests"
        hours = int(re.search(r"\[(\d+)h\]", q).group(1))
        start = at - hours * 3600
        self.loki_calls.append((kind, start, at))
        counts = {}
        for t, k, slug, ip in EVENTS:
            if k == kind and start < t <= at:
                counts[(slug, ip)] = counts.get((slug, ip), 0) + 1
        result = [{"metric": {"slug": s, "ip": i}, "value": [at, str(n)]} for (s, i), n in counts.items()]
        return io.BytesIO(json.dumps({"status": "success", "data": {"result": result}}).encode())

    def run(self, now):
        """Run the job once at epoch `now`; return what it pushed as {sample: value}."""
        self.loki_calls = []
        with mock.patch("urllib.request.urlopen", self.urlopen), mock.patch("time.time", return_value=now):
            job.main()
        return samples(self.pushed)

    def hours_read(self):
        return sum(end - start for _, start, end in self.loki_calls) / 3600


def samples(payload):
    out = {}
    for line in payload.splitlines():
        if line and not line.startswith("#") and not line.startswith("share_link_geo_last_success"):
            name, value = line.rsplit(" ", 1)
            out[name] = float(value)
    return out


class ShareLinkGeoTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # The job reads its ServiceAccount files for the ConfigMap calls.
        cls.sa = tempfile.mkdtemp()
        for name, text in (("token", "t"), ("namespace", "monitoring")):
            with open(os.path.join(cls.sa, name), "w") as fh:
                fh.write(text)
        shutil.copy(ssl.get_default_verify_paths().openssl_cafile, os.path.join(cls.sa, "ca.crt"))
        cls.env = mock.patch.dict(os.environ, {"KUBERNETES_SERVICE_HOST": "10.96.0.1"})
        cls.env.start()
        if hasattr(job, "SA_DIR"):
            job.SA_DIR = cls.sa

    @classmethod
    def tearDownClass(cls):
        cls.env.stop()
        shutil.rmtree(cls.sa)

    def test_daily_run_reads_only_the_day_that_just_ended(self):
        c = Cluster()
        c.run(T0)
        got = c.run(T0 + DAY)
        self.assertEqual(got, expected(MIDNIGHT0 + DAY))
        self.assertEqual(sorted(c.loki_calls), [
            ("opens", MIDNIGHT0, MIDNIGHT0 + DAY),
            ("requests", MIDNIGHT0, MIDNIGHT0 + DAY),
        ])
        self.assertEqual(len(c.configmap), 30)
        self.assertNotIn("2026-11-29", c.configmap)  # left the window

    def test_first_run_backfills_30_days_once(self):
        c = Cluster()
        got = c.run(T0)
        self.assertEqual(got, expected(MIDNIGHT0))
        self.assertEqual(c.hours_read(), 2 * 720)  # 30 days, once per kind
        self.assertEqual(sorted(c.configmap), [
            (datetime(2026, 11, 29) + timedelta(days=i)).strftime("%Y-%m-%d") for i in range(30)
        ])

    def test_missed_days_fetch_only_the_gap(self):
        c = Cluster()
        c.run(T0)
        got = c.run(T0 + 3 * DAY)
        self.assertEqual(got, expected(MIDNIGHT0 + 3 * DAY))
        self.assertEqual(c.hours_read(), 2 * 3 * 24)
        self.assertEqual(len(c.configmap), 30)

    def test_rerun_on_the_same_day_reads_nothing(self):
        c = Cluster()
        first = c.run(T0)
        second = c.run(T0 + 3600)
        self.assertEqual(second, first)
        self.assertEqual(c.loki_calls, [])

    def test_day_is_not_fetched_until_it_has_settled(self):
        # 20 minutes after midnight the day that just ended may still be
        # arriving in Loki; it is fetched the next morning instead.
        c = Cluster()
        c.run(T0)
        got = c.run(MIDNIGHT0 + DAY + 20 * 60)
        self.assertEqual(got, expected(MIDNIGHT0))
        self.assertEqual(c.loki_calls, [])

    def test_failed_backfill_keeps_the_days_it_finished(self):
        c = Cluster(fail_after_queries=20)
        with self.assertRaises(OSError):
            c.run(T0)
        self.assertEqual(len(c.configmap), 10)
        c.fail_after_queries = None
        got = c.run(T0)
        self.assertEqual(got, expected(MIDNIGHT0))
        self.assertEqual(c.hours_read(), 2 * 20 * 24)


if __name__ == "__main__":
    unittest.main(verbosity=2)
