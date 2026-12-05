#!/usr/bin/env python3
"""Run a repo's queued `runs-on: homelab` jobs on one-shot GitHub runners.

The infra pipeline .woodpecker/gha-runner.yml runs this when ci-route has
dispatched a workflow with runner=homelab (plan docs/plans/
2026-11-26-gha-quota-fallback.md). Each pass registers a just-in-time runner
with the label homelab, which takes one job and exits. A workflow with
several jobs queues the next one when the last ends, so the loop goes on
until no homelab job of the repo has waited for IDLE_SECONDS, or until a new
job could not finish before Woodpecker's pipeline timeout.

Env: RUNNER_REPO (a bare name under ViktorBarzin, or owner/name such as
immovika/realestate-crawler), GITHUB_RUNNER_TOKEN
(fine-grained: Administration read and write, Actions read).
Exit 1 on a GitHub API error, so the pipeline fails and Slack hears of it.
A failed job is the workflow's own business: its notify step reports it.
"""

import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid

OWNER = "ViktorBarzin"
LABEL = "homelab"
IDLE_SECONDS = 90
POLL_SECONDS = 10
# Woodpecker kills this pipeline, and the job its runner is running, at the
# infra repo's timeout: 60 minutes on repo 1, a repo setting outside
# Terraform. A job may run for JOB_SECONDS, the timeout-minutes of the build
# workflows sent here, and the pipeline needs about SETUP_SECONDS for
# Docker-in-Docker and registration. So no job starts after
# LAST_START_SECONDS. On 2026-11-29 a run that kept taking jobs for an hour
# lost wrongmove's OpenRent build to the timeout five minutes into it.
PIPELINE_SECONDS = 60 * 60
JOB_SECONDS = 30 * 60
SETUP_SECONDS = 5 * 60
LAST_START_SECONDS = PIPELINE_SECONDS - JOB_SECONDS - SETUP_SECONDS
RUNNER_DIR = "/home/runner"


def api(method, path, token, body=None):
    req = urllib.request.Request(
        "https://api.github.com" + path,
        method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        raw = resp.read()
    return json.loads(raw) if raw else None


def repo_path(repo):
    """The API path of a repo given as a bare name or as owner/name."""
    return f"/repos/{repo}" if "/" in repo else f"/repos/{OWNER}/{repo}"


def waiting_jobs(runs_jobs):
    """Queued jobs that ask for the homelab runner, from {run_id: [jobs]}."""
    return [
        j for jobs in runs_jobs.values() for j in jobs if j.get("status") == "queued" and LABEL in j.get("labels", [])
    ]


# Run statuses whose jobs may be queued for a runner. GitHub reports a run
# whose only job waits for the homelab runner as pending, not queued: on
# 2026-11-29 two wrongmove runs sat 20 minutes under status=pending while
# status=queued and status=in_progress listed nothing.
RUN_STATUSES = ("requested", "queued", "pending", "in_progress")


def fetch_runs_jobs(repo, token):
    """{run_id: [jobs]} for each run that has not completed.

    The status filters can go stale: during GitHub's Actions outage of
    2026-12-02 wrongmove's Build web run sat pending, absent from every
    status filter while the unfiltered list showed it, and two passes found
    no job. So the newest runs of the unfiltered list count too."""
    runs = []
    for status in RUN_STATUSES:
        runs += api("GET", f"{repo_path(repo)}/actions/runs?status={status}&per_page=20", token)["workflow_runs"]
    newest = api("GET", f"{repo_path(repo)}/actions/runs?per_page=20", token)["workflow_runs"]
    runs += [run for run in newest if run.get("status") != "completed"]
    out = {}
    for run in runs:
        if run["id"] not in out:
            out[run["id"]] = api("GET", f"{repo_path(repo)}/actions/runs/{run['id']}/jobs", token)["jobs"]
    return out


def run_one_job(repo, token):
    jit = api(
        "POST",
        f"{repo_path(repo)}/actions/runners/generate-jitconfig",
        token,
        {"name": f"homelab-{uuid.uuid4().hex[:8]}", "runner_group_id": 1, "labels": [LABEL], "work_folder": "_work"},
    )
    print(f"gha-runner: runner {jit['runner']['name']} registered for {repo}", flush=True)
    rc = subprocess.call(["./run.sh", "--jitconfig", jit["encoded_jit_config"]], cwd=RUNNER_DIR)
    print(f"gha-runner: runner exited {rc}", flush=True)


def main():
    repo, token = os.environ["RUNNER_REPO"], os.environ["GITHUB_RUNNER_TOKEN"]
    start, idle_since, ran = time.time(), time.time(), 0
    try:
        while time.time() - start < LAST_START_SECONDS:
            if waiting_jobs(fetch_runs_jobs(repo, token)):
                run_one_job(repo, token)
                ran += 1
                idle_since = time.time()
                continue
            if time.time() - idle_since >= IDLE_SECONDS:
                print(f"gha-runner: {repo}: ran {ran} job(s); none waiting for {IDLE_SECONDS}s")
                return 0
            time.sleep(POLL_SECONDS)
    except urllib.error.HTTPError as e:
        print(f"gha-runner: {e.code} from {e.url}: {e.read()[:300]!r}", file=sys.stderr)
        return 1
    # ci-route starts one gha-runner pipeline for each workflow it sends
    # here, and the builder agent runs them one at a time, so the pipeline
    # started for a waiting job is queued behind this one and takes it next.
    print(f"gha-runner: {repo}: ran {ran} job(s); no new job starts after {LAST_START_SECONDS // 60} minutes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
