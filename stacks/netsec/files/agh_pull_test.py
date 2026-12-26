#!/usr/bin/env python3
"""Tests for agh_pull's pure seams. Zero-dependency: `python3 agh_pull_test.py`.

testdata/agh_querylog.json is one /control/querylog page in the shape
AdGuard Home 0.107.73 writes it (internal/querylog/json.go), with made-up
names and addresses: a lookup, a block by a filter list, a cached answer to a
client that dnsmasq forwarded with an ECS /32, an IPv6 client whose lookup
got no answer, a blocked service, a rewrite and a malformed question.
"""
import datetime as dt
import json
import os

from agh_pull import (
    BLOCK_WINDOW,
    entry_row,
    page_done,
    parse_time,
    request_line,
    rows_to_insert,
)

HERE = os.path.dirname(os.path.abspath(__file__))
with open(os.path.join(HERE, "testdata", "agh_querylog.json")) as f:
    PAGE = json.load(f)
UTC = dt.timezone.utc


def rows():
    return [entry_row(e) for e in PAGE["data"]]


def test_parse_time_keeps_microseconds_and_converts_to_utc():
    assert parse_time("2026-12-26T12:00:05.123456789+02:00") == dt.datetime(2026, 12, 26, 10, 0, 5, 123456, UTC)
    assert parse_time("2026-12-26T12:00:04.5+02:00") == dt.datetime(2026, 12, 26, 10, 0, 4, 500000, UTC)
    assert parse_time("2026-12-26T10:00:03.000001Z") == dt.datetime(2026, 12, 26, 10, 0, 3, 1, UTC)
    assert parse_time("2026-12-26T12:00:04+02:00") == dt.datetime(2026, 12, 26, 10, 0, 4, 0, UTC)


def test_lookup_row_has_the_technitium_columns():
    r = rows()[0]
    assert r == {
        "ts": "2026-12-26 10:00:05.123456",
        "dlid": 0,
        "instance": "agh",
        "server": "flint",
        "client_ip": "::ffff:192.168.1.23",
        "protocol": "dns",
        "response": "recursive",
        "blocked": False,
        "rcode": "NOERROR",
        "qname": "www.youtube.com",
        "qtype": "A",
        "response_rtt": 18.512301,
        "answer": "A 142.250.187.110",
        "reason": "NotFilteredNotFound",
    }


def test_filter_list_block_is_blocked_with_its_rule():
    r = rows()[1]
    assert (r["blocked"], r["response"], r["reason"]) == (True, "blocked", "FilteredBlackList ||ads.example.net^")
    assert r["answer"] == "A 0.0.0.0"


def test_loopback_client_takes_the_ecs_address_and_cache_shows():
    r = rows()[2]
    assert r["client_ip"] == "::ffff:192.168.1.77"
    assert r["response"] == "cached"
    assert r["answer"] == "CNAME edge.example.com., AAAA 2606:4700::6810:7c60"


def test_ipv6_client_without_answer():
    r = rows()[3]
    assert r["client_ip"] == "fd00::1:2"
    assert r["rcode"] == "" and r["answer"] == "" and r["qtype"] == "HTTPS"
    assert r["ts"] == "2026-12-26 10:00:03.000001"


def test_blocked_service_names_the_service():
    r = rows()[4]
    assert (r["blocked"], r["rcode"], r["reason"]) == (True, "NXDOMAIN", "FilteredBlockedService youtube")


def test_rewrite_is_not_a_block():
    r = rows()[5]
    assert (r["blocked"], r["response"], r["reason"]) == (False, "rewritten", "Rewrite")


def test_entry_without_a_name_is_skipped():
    assert rows()[6] is None


def test_request_line_is_url_safe():
    assert request_line(500, None) == "limit=500"
    at = dt.datetime(2026, 12, 26, 10, 0, 4, 500000, UTC)
    assert request_line(500, at) == "limit=500&older_than=2026-12-26T10:00:04.500000Z"


def test_router_command_accepts_every_request_line():
    # The router's forced command (sofia_agh_querylog.sh) exits 2 on a line
    # with a character outside its allowlist. Until 2026-12-26 the list lacked
    # "_", so every second page (older_than=) ended the session.
    import shutil
    import subprocess
    sh = shutil.which("busybox")
    argv = [sh, "sh", "-c"] if sh else ["sh", "-c"]
    with open(os.path.join(HERE, "sofia_agh_querylog.sh")) as f:
        script = f.read().replace("uci -q get adguardhome.config.enabled", "echo 1").replace(
            "sofia-agh-querylog $q", "echo served")
    at = dt.datetime(2026, 12, 26, 10, 0, 4, 500000, UTC)
    lines = [request_line(500, None), request_line(2000, at), "limit=1;reboot"]
    out = subprocess.run(argv + [script], input="\n".join(lines) + "\n", capture_output=True, text=True)
    assert out.stdout.split("\n")[:3] == ["enabled=1", "served", "served"], out.stdout
    assert out.returncode == 2, "a line with ';' must end the session"


def test_page_done_when_it_reaches_past_the_threshold_by_the_window():
    threshold = dt.datetime(2026, 12, 26, 10, 0, 40, tzinfo=UTC)
    times = [parse_time(e["time"]) for e in PAGE["data"]]
    # oldest entry 10:00:00 is 40 s before the threshold, more than BLOCK_WINDOW
    assert BLOCK_WINDOW < dt.timedelta(seconds=40)
    assert page_done(times, threshold, limit=7) is True
    # a page cut short by the limit whose oldest entry is still inside the window
    assert page_done(times, dt.datetime(2026, 12, 26, 10, 0, 10, tzinfo=UTC), limit=7) is False
    # fewer entries than asked for: the ring has nothing older
    assert page_done(times, dt.datetime(2026, 12, 26, 10, 0, 10, tzinfo=UTC), limit=500) is True
    # first run: no threshold, keep paging until the ring is empty
    assert page_done(times, None, limit=7) is False
    assert page_done([], None, limit=7) is True


def test_rows_to_insert_drops_old_duplicate_and_repeated_rows():
    rs = [r for r in rows() if r]
    threshold = dt.datetime(2026, 12, 26, 10, 0, 3, 500000, tzinfo=UTC)
    seen = {("2026-12-26 10:00:04.500000", "::ffff:192.168.1.40", "ads.example.net", "A")}
    out = rows_to_insert(rs + rs, seen, threshold)
    # 10:00:05 lookup and 10:00:04 cached answer; the block is already stored,
    # and 10:00:03 and older are before the threshold
    assert [r["qname"] for r in out] == ["www.youtube.com", "cdn.example.com"]
    # no threshold (first run): everything once
    assert len(rows_to_insert(rs + rs, set(), None)) == len(rs)


if __name__ == "__main__":
    tests = [(n, f) for n, f in sorted(globals().items()) if n.startswith("test_") and callable(f)]
    failed = 0
    for name, fn in tests:
        try:
            fn()
            print("ok   " + name)
        except Exception as e:  # noqa: BLE001 - report every failure
            failed += 1
            print("FAIL %s: %r" % (name, e))
    print("%d passed, %d failed" % (len(tests) - failed, failed))
    raise SystemExit(1 if failed else 0)
