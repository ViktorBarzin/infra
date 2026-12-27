#!/usr/bin/env python3
"""Are infra's Scheduled runs applying? Every 30 minutes, to the Pushgateway.

Reads the newest Scheduled runs (cron `ci-scheduled`, ADR-0064) of Woodpecker
repo 1, the registration that runs them, and pushes:

  infra_ci_red_streak                         newest finished runs in a row
                                              that ended error/failure/killed
  infra_ci_last_success_timestamp_seconds     when the newest success finished
                                              (0 when none is in the window)
  infra_ci_newest_red_pipeline                its number, 0 when the streak is 0
  infra_ci_last_finished_timestamp_seconds    when the newest run finished, any
                                              status (0 when none): a cron that
                                              stopped firing ages this
  infra_ci_status_last_run_timestamp_seconds  heartbeat for InfraCIStatusStale

running, pending and the other unfinished states count neither way. A killed
run is red: a newer Scheduled run never cancels one (it skips while the apply
lock is held), so a kill is a timeout, a server restart or a person. A
Scheduled run that skipped (lock held, Maintenance window) is green.

Rules (stacks/monitoring/modules/monitoring/alert_rules/infra-ci.yaml): InfraCIRed fires on
streak >= 2 or a stack pending over 2 h (ci_oldest_pending_seconds, pushed by
the run itself); InfraCIScheduledRunMissing on no run finished for 2 h.

A failed read exits 1 without pushing, so the heartbeat goes stale.
Tests: python3 infra_ci_status_test.py
"""
import json
import os
import sys
import time
import urllib.request
from typing import NamedTuple

WOODPECKER_API = os.environ.get("WOODPECKER_API", "http://woodpecker-server.woodpecker.svc.cluster.local/api")
REPO_ID = os.environ.get("WOODPECKER_REPO_ID", "1")
CRON = os.environ.get("INFRA_CI_CRON", "ci-scheduled")
TOKEN = os.environ.get("WOODPECKER_API_TOKEN", "")
PUSHGATEWAY_URL = os.environ.get("PUSHGATEWAY_URL", "http://prometheus-prometheus-pushgateway.monitoring:9091")
DRY_RUN = os.environ.get("DRY_RUN") == "1"

RED = frozenset({"error", "failure", "killed"})
DONE = RED | {"success"}
PER_PAGE = 50   # Woodpecker's page size cap
MAX_PAGES = 4   # 200 cron pipelines, a few days of every repo-1 cron


class Status(NamedTuple):
    red_streak: int
    last_success: int
    newest_red: int
    last_finished: int


def parse_json(raw):
    # strict=False: pipeline JSON has carried raw control characters.
    return json.loads(raw, strict=False)


def scheduled_runs(pipelines):
    return sorted((p for p in pipelines if p.get("event") == "cron" and p.get("cron") == CRON),
                  key=lambda p: p["number"], reverse=True)


def finished_at(p):
    return int(p.get("finished") or p.get("created") or 0)


def summarise(pipelines):
    runs = [p for p in scheduled_runs(pipelines) if p.get("status") in DONE]
    last_finished = max((finished_at(p) for p in runs), default=0)
    streak, newest_red = 0, 0
    for p in runs:
        if p["status"] == "success":
            return Status(streak, finished_at(p), newest_red, last_finished)
        streak += 1
        newest_red = newest_red or p["number"]
    return Status(streak, 0, newest_red, last_finished)


def metrics_text(s, now):
    gauges = [
        ("infra_ci_red_streak", "Newest finished infra Scheduled runs in a row that ended error/failure/killed.", s.red_streak),
        ("infra_ci_last_success_timestamp_seconds", "Finish time of the newest successful Scheduled run, 0 if none in the window.", s.last_success),
        ("infra_ci_newest_red_pipeline", "Number of the newest red Scheduled run (Woodpecker repo 1), 0 when the streak is 0.", s.newest_red),
        ("infra_ci_last_finished_timestamp_seconds", "Finish time of the newest Scheduled run of any status, 0 if none in the window.", s.last_finished),
        ("infra_ci_status_last_run_timestamp_seconds", "When infra-ci-status last read Woodpecker and pushed.", now),
    ]
    out = []
    for name, help_text, value in gauges:
        out += ["# HELP %s %s" % (name, help_text), "# TYPE %s gauge" % name, "%s %d" % (name, value)]
    return "\n".join(out) + "\n"


def fetch_page(page):
    url = "%s/repos/%s/pipelines?branch=master&event=cron&perPage=%d&page=%d" % (WOODPECKER_API, REPO_ID, PER_PAGE, page)
    headers = {"Authorization": "Bearer %s" % TOKEN} if TOKEN else {}
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=30) as resp:
        return parse_json(resp.read().decode("utf-8"))


def fetch_until_success():
    pipelines = []
    for page in range(1, MAX_PAGES + 1):
        batch = fetch_page(page)
        pipelines += batch
        if not batch or any(p.get("status") == "success" for p in scheduled_runs(batch)):
            break
    return pipelines


def push_metrics(text):
    if DRY_RUN:
        print(text, end="")
        return
    req = urllib.request.Request("%s/metrics/job/infra-ci-status" % PUSHGATEWAY_URL, data=text.encode("utf-8"),
                                 method="PUT", headers={"Content-Type": "text/plain; version=0.0.4"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        if resp.status >= 300:
            raise RuntimeError("Pushgateway PUT failed: HTTP %d" % resp.status)


def main():
    pipelines = fetch_until_success()
    s = summarise(pipelines)
    push_metrics(metrics_text(s, int(time.time())))
    print("infra-ci-status: repo %s cron %s, %d pipelines read, red_streak=%d newest_red=#%d last_success=%d last_finished=%d"
          % (REPO_ID, CRON, len(pipelines), s.red_streak, s.newest_red, s.last_success, s.last_finished))


if __name__ == "__main__":
    try:
        main()
    except Exception as e:  # noqa: BLE001 - one line in the job log, then a failed Job
        print("infra-ci-status: %s: %s" % (type(e).__name__, e), file=sys.stderr)
        sys.exit(1)
