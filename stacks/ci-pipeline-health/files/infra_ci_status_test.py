#!/usr/bin/env python3
"""Tests for infra_ci_status. Zero-dependency: `python3 infra_ci_status_test.py`.

The pipelines are Scheduled runs (cron ci-scheduled) of Woodpecker repo 1 as
the API lists them, trimmed to the fields the job reads.
"""
import json
import sys

from infra_ci_status import metrics_text, scheduled_runs, summarise


def pl(number, status, finished, event="cron", cron="ci-scheduled"):
    return {"number": number, "status": status, "event": event, "cron": cron,
            "created": finished - 600 if finished else 1795781700, "finished": finished}


# Newest first, as the API lists them.
RUNS = [
    pl(9005, "running", 0),
    pl(9004, "failure", 1795788000),
    pl(9003, "error", 1795784400),
    pl(9002, "success", 1795780800),
    pl(9001, "failure", 1795777200),
]


def test_counts_red_runs_since_the_newest_success_and_skips_a_running_one():
    s = summarise(RUNS)
    assert s.red_streak == 2, s
    assert s.last_success == 1795780800, s
    assert s.newest_red == 9004, s
    assert s.last_finished == 1795788000, s


def test_a_success_on_top_clears_the_streak():
    s = summarise([pl(9006, "success", 1795791600)] + RUNS)
    assert (s.red_streak, s.last_success, s.newest_red, s.last_finished) == (0, 1795791600, 0, 1795791600), s


def test_a_killed_run_is_red():
    # Scheduled runs are never cancelled by a newer one: a kill is a timeout,
    # a server restart or a person, and the apply did not finish.
    s = summarise([pl(3, "killed", 1700007200), pl(2, "killed", 1700003600), pl(1, "success", 1700000000)])
    assert s.red_streak == 2, s


def test_order_comes_from_the_pipeline_number_not_the_list_position():
    s = summarise(list(reversed(RUNS)))
    assert (s.red_streak, s.newest_red) == (2, 9004), s


def test_no_run_in_the_window_reports_zero():
    s = summarise([])
    assert (s.red_streak, s.last_success, s.newest_red, s.last_finished) == (0, 0, 0, 0), s


def test_only_scheduled_runs_count():
    got = scheduled_runs([
        pl(5, "error", 1700000500, cron="drift-detection"),
        pl(4, "error", 1700000400, event="manual", cron=""),
        pl(3, "error", 1700000300, event="push", cron=""),
        pl(2, "success", 1700000200),
    ])
    assert [p["number"] for p in got] == [2], got


def test_metrics_text_is_valid_exposition_with_every_gauge():
    text = metrics_text(summarise(RUNS), now=1795788600)
    lines = [ln for ln in text.splitlines() if ln and not ln.startswith("#")]
    values = dict(ln.split(" ", 1) for ln in lines)
    assert values == {
        "infra_ci_red_streak": "2",
        "infra_ci_last_success_timestamp_seconds": "1795780800",
        "infra_ci_newest_red_pipeline": "9004",
        "infra_ci_last_finished_timestamp_seconds": "1795788000",
        "infra_ci_status_last_run_timestamp_seconds": "1795788600",
    }, values
    assert text.endswith("\n")
    for name in values:
        assert "# TYPE %s gauge" % name in text


def test_raw_control_characters_in_commit_messages_parse():
    from infra_ci_status import parse_json
    raw = '[{"number": 1, "status": "success", "event": "cron", "cron": "ci-scheduled",' \
          ' "created": 5, "finished": 6, "message": "a\tb\x01"}]'
    assert parse_json(raw)[0]["number"] == 1
    assert json.dumps(parse_json(raw))


if __name__ == "__main__":
    failed = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
                print("ok   %s" % name)
            except Exception as e:  # noqa: BLE001
                failed += 1
                print("FAIL %s: %s: %s" % (name, type(e).__name__, e))
    sys.exit(1 if failed else 0)
