#!/usr/bin/env python3
"""Tests for gitguardian. Zero-dependency: `python3 gitguardian_test.py`.

The incident samples have the shape of GitGuardian's
GET /v1/incidents/secrets response (fields trimmed to the ones the job reads).
"""
import sys

import gitguardian
from gitguardian import ApiRefused, fetch_open_incidents, metrics_text, next_link, parse_incidents


def incident(id_, status="TRIGGERED", detector="generic_password", validity="no_checker",
             severity="high", date="2026-12-09T11:29:05Z"):
    return {"id": id_, "status": status, "validity": validity, "severity": severity, "date": date,
            "detector": {"name": detector, "display_name": "Generic Password"}}


def test_parse_keeps_open_incidents_with_their_labels_and_date():
    got = parse_incidents([incident(42925983, detector="generic_high_entropy_secret", validity="valid",
                                    severity="critical", date="2026-12-09T11:29:05Z")])
    assert got == [{"incident_id": "42925983", "detector": "generic_high_entropy_secret",
                    "validity": "valid", "severity": "critical", "date": 1796815745}], got


def test_parse_drops_closed_incidents_and_duplicates():
    got = parse_incidents([incident(1), incident(1, status="ASSIGNED"), incident(2, status="IGNORED"),
                           incident(3, status="RESOLVED"), incident(4, status="ASSIGNED")])
    assert [i["incident_id"] for i in got] == ["1", "4"], got


def test_parse_replaces_label_values_that_are_not_plain():
    got = parse_incidents([incident(5, detector='evil"} 1\nx{', validity=None, severity="")])
    assert got[0]["detector"] == "unknown" and got[0]["validity"] == "unknown" and got[0]["severity"] == "unknown", got


def test_parse_skips_entries_without_a_numeric_id():
    got = parse_incidents([{"id": "abc", "status": "TRIGGERED"}, "junk", incident(6)])
    assert [i["incident_id"] for i in got] == ["6"], got


def test_metrics_text_has_one_series_per_incident_plus_count_and_success():
    text = metrics_text(parse_incidents([incident(7), incident(8, validity="valid")]), now=1796900000)
    assert 'gitguardian_incident_open{incident_id="7",detector="generic_password",validity="no_checker",severity="high"} 1796815745' in text, text
    assert 'gitguardian_incident_open{incident_id="8",detector="generic_password",validity="valid",severity="high"} 1796815745' in text, text
    assert "gitguardian_open_incidents 2\n" in text, text
    assert "gitguardian_last_success_timestamp_seconds 1796900000\n" in text, text


def test_metrics_text_with_no_incidents_still_reports_zero_and_success():
    text = metrics_text([], now=1796900000)
    assert "gitguardian_incident_open{" not in text
    assert "gitguardian_open_incidents 0\n" in text


def test_next_link_follows_the_cursor_and_stays_on_the_api_host():
    link = '<https://api.gitguardian.com/v1/incidents/secrets?cursor=cD0z&per_page=100>; rel="next"'
    assert next_link(link) == "https://api.gitguardian.com/v1/incidents/secrets?cursor=cD0z&per_page=100"
    assert next_link('<https://evil.example/v1/x>; rel="next"') is None
    assert next_link(None) is None
    assert next_link('<https://api.gitguardian.com/v1/x>; rel="prev"') is None


def test_fetch_reads_every_page_of_each_open_status():
    pages = {
        "https://api.gitguardian.com/v1/incidents/secrets?status=TRIGGERED&per_page=100":
            ([incident(1)], '<https://api.gitguardian.com/v1/incidents/secrets?cursor=p2&per_page=100>; rel="next"'),
        "https://api.gitguardian.com/v1/incidents/secrets?cursor=p2&per_page=100": ([incident(2)], None),
        "https://api.gitguardian.com/v1/incidents/secrets?status=ASSIGNED&per_page=100":
            ([incident(3, status="ASSIGNED")], None),
    }
    calls = []

    def get(url):
        calls.append(url)
        return pages[url]

    got = fetch_open_incidents(get)
    assert [i["id"] for i in got] == [1, 2, 3], got
    assert len(calls) == 3


def test_fetch_refuses_an_unbounded_backlog():
    def get(url):
        return [incident(1)], '<https://api.gitguardian.com/v1/incidents/secrets?cursor=again>; rel="next"'
    try:
        fetch_open_incidents(get, max_pages=5)
    except RuntimeError as e:
        assert "5 pages" in str(e)
        return
    raise AssertionError("an endless cursor chain was followed")


def test_api_refused_stops_the_run_without_retry():
    calls = []

    def get(url):
        calls.append(url)
        raise ApiRefused(403)
    try:
        fetch_open_incidents(get)
    except ApiRefused:
        assert len(calls) == 1
        return
    raise AssertionError("a 403 did not stop the run")


def main():
    failed = 0
    for name, fn in sorted(vars(sys.modules[__name__]).items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
                print("ok   %s" % name)
            except Exception as e:  # report every failing test, not just the first
                failed += 1
                print("FAIL %s: %r" % (name, e))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
