#!/usr/bin/env python3
"""Run a repo's queued `runs-on: homelab` jobs on one-shot GitHub runners.

The gha-runner pipeline (Forgejo viktor/gha-runner, .woodpecker/gha-runner.yml)
runs this when ci-route has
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
import queue
import re
import signal
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid

OWNER = "ViktorBarzin"
LABEL = "homelab"
# After its last job the pipeline waits this long for another before giving
# the builder slot back. A job that needs the previous one queues within
# seconds of it ending, so 90s (until 2026-12-26) only held the slot.
IDLE_SECONDS = 15
POLL_SECONDS = 10
# A registered runner that has no job after this long is stopped and
# deregistered. The builder agent has two slots, so two pipelines of one repo
# can each register a runner for the same queued job; the one that loses
# would otherwise wait for a job until the pipeline timeout.
ASSIGN_SECONDS = 60
# The runner prints this line when GitHub hands it a job.
ASSIGNED_MARK = "Running job:"
# The base image sets ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=1, so the runner and
# its worker write their trace to stdout rather than to _diag files on disk.
# Woodpecker stores every line we echo, and the INFO trace was 10,272 of the
# 10,586 lines of one tatkovagradina job (pipeline 8922), most of them
# ActionManifestManagerLegacy dumps. So INFO (and VERB) trace lines are read
# but not echoed; WARN and ERR trace lines and the runner's console lines
# (job assigned, job result) still are. The job's own step output is on
# GitHub, as for any runner.
QUIET_TRACE = re.compile(r"^\[(RUNNER|WORKER) \S+ \S+ (INFO|VERB) ")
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
# Where jobs check out and build: relative to RUNNER_DIR, or absolute
# (RUNNER_WORK_FOLDER; GitHub stores it as given and the runner keeps an
# absolute path). The gha-runner pipeline leaves it at the default: on its
# volume, actions/cache restores broke, because cache paths are relative to
# the workspace and $HOME must sit three levels above it, as on GitHub's
# runners. A symlink instead broke actions/checkout (includeIf gitdir:).
DEFAULT_WORK_FOLDER = "_work"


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
        {
            "name": f"homelab-{uuid.uuid4().hex[:8]}",
            "runner_group_id": 1,
            "labels": [LABEL],
            "work_folder": os.environ.get("RUNNER_WORK_FOLDER", DEFAULT_WORK_FOLDER),
        },
    )
    name, runner_id = jit["runner"]["name"], jit["runner"]["id"]
    print(f"gha-runner: runner {name} registered for {repo}", flush=True)
    proc = subprocess.Popen(
        ["./run.sh", "--jitconfig", jit["encoded_jit_config"]],
        cwd=RUNNER_DIR,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        start_new_session=True,
    )
    lines = queue.Queue()

    def pump():
        for line in proc.stdout:
            if not QUIET_TRACE.match(line):
                print(line, end="", flush=True)
            lines.put(line)

    reader = threading.Thread(target=pump, daemon=True)
    reader.start()
    deadline = time.monotonic() + ASSIGN_SECONDS
    assigned = False
    while not assigned and proc.poll() is None:
        try:
            line = lines.get(timeout=max(0.0, deadline - time.monotonic()))
        except queue.Empty:
            break
        assigned = ASSIGNED_MARK in line
    if assigned:
        rc = proc.wait()
        reader.join()
        print(f"gha-runner: runner {name} exited {rc}", flush=True)
        return True
    if proc.poll() is None:
        print(f"gha-runner: runner {name} got no job in {ASSIGN_SECONDS}s; another runner took it", flush=True)
        os.killpg(proc.pid, signal.SIGTERM)
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
    reader.join()
    try:
        api("DELETE", f"{repo_path(repo)}/actions/runners/{runner_id}", token)
    except urllib.error.HTTPError as e:
        # A JIT runner that exited is removed by GitHub on its own.
        if e.code != 404:
            raise
    print(f"gha-runner: runner {name} exited {proc.returncode} without a job", flush=True)
    return False


def main():
    repo, token = os.environ["RUNNER_REPO"], os.environ["GITHUB_RUNNER_TOKEN"]
    start, idle_since, ran = time.time(), time.time(), 0
    try:
        while time.time() - start < LAST_START_SECONDS:
            if waiting_jobs(fetch_runs_jobs(repo, token)):
                if run_one_job(repo, token):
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
    # here, and its homelab sweep starts another for a job still queued once
    # no pipeline of the repo is waiting or running, so a waiting job is
    # taken by the next pipeline.
    print(f"gha-runner: {repo}: ran {ran} job(s); no new job starts after {LAST_START_SECONDS // 60} minutes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
