"""Route one GitHub workflow of one repo to GitHub's runners or the homelab's.

The ci-route service (service.py, docs/architecture/ci-cd.md "ci-route")
calls route() for every push it builds and for POST /route. Public repos
build on GitHub for free. A private repo spends its owner's 2,000 monthly
minutes (ViktorBarzin's, or an organisation's such as immovika's), so:

- under GATE_MINUTES used this month: dispatch with runner=ubuntu-latest and
  watch the run; if GitHub refuses the job for billing, go on as below;
- at GATE_MINUTES or more: dispatch with runner=homelab and start the
  gha-runner pipeline (Woodpecker viktor/gha-runner), which registers a
  one-shot self-hosted runner.

Before either, a route that finds a run of the workflow already queued or
running at the ref's tip dispatches nothing: workflow_dispatch builds the
tip, so a second dispatch would build the same commit again.

A workflow that can build only on GitHub's runners (tv's android.yml needs
the Android SDK and about 6 GB, which the homelab runner lacks) is routed
with force "hosted-only": it is dispatched to GitHub as above, and when the
minutes are at the gate or GitHub refuses the job, nothing is dispatched and
the route returns "not-routed", so its caller builds it some other way
(homelab deploy tv builds on the devvm).

Each job's runs-on reads `${{ inputs.runner || 'ubuntu-latest' }}`.
"""

import datetime
import json
import time
import urllib.error
import urllib.request

# A bare repo name means ViktorBarzin/<name>; "owner/name" names a repo of
# another owner, such as immovika/realestate-crawler.
OWNER = "ViktorBarzin"
# 2,000 included minutes, less a margin for the billing figure's lag behind
# finished jobs (under 45 minutes measured on 2026-11-26).
GATE_MINUTES = 1950
# GitHub's minute multipliers for the included allowance.
MULTIPLIER = {"Actions Linux": 1, "Actions Windows": 2, "Actions macOS": 10}
WATCH_SECONDS = 180
REFUSAL_WORDS = ("spending limit", "payments have failed")
# The states of a GitHub run that has not finished.
ACTIVE = {"requested", "waiting", "pending", "queued", "in_progress"}
# After an overlapping route, how many times building_run looks for a run of
# the tip, 10 s apart: GitHub lists a dispatched run some seconds late.
LIST_TRIES = 3


class GitHub:
    def __init__(self, token):
        self.token = token
        # When the token stops working, from GitHub's
        # github-authentication-token-expiration header ("2027-03-01 10:00:00
        # UTC"); None until a response carried it (a token with no expiry).
        self.expires_at = None

    def _call(self, method, path, body=None):
        req = urllib.request.Request(
            "https://api.github.com" + path,
            method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={
                "Authorization": f"Bearer {self.token}",
                "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": "2022-11-28",
            },
        )
        with urllib.request.urlopen(req, timeout=30) as resp:
            self._note_expiry(resp.headers.get("github-authentication-token-expiration"))
            raw = resp.read()
        return json.loads(raw) if raw else None

    def _note_expiry(self, value):
        if not value:
            return
        try:
            self.expires_at = datetime.datetime.strptime(value.replace(" UTC", ""), "%Y-%m-%d %H:%M:%S").replace(
                tzinfo=datetime.timezone.utc).timestamp()
        except ValueError:
            pass

    def get(self, path):
        return self._call("GET", path)

    def post(self, path, body):
        return self._call("POST", path, body)


def full_name(repo):
    """owner/name of a repo given as a bare name or as owner/name."""
    return repo if "/" in repo else f"{OWNER}/{repo}"


def repo_path(repo):
    """The API path of a repo given as a bare name or as owner/name."""
    return f"/repos/{full_name(repo)}"


def weighted(item):
    return item["quantity"] * MULTIPLIER.get(item["sku"], 1)


def private_repos(gh, owner=OWNER):
    # OWNER is a user account; every other owner ci-route serves is an
    # organisation, such as immovika.
    base = "/user/repos?visibility=private&affiliation=owner" if owner == OWNER else f"/orgs/{owner}/repos?type=private"
    names, page = set(), 1
    while True:
        batch = gh.get(f"{base}&per_page=100&page={page}")
        if not batch:
            return names
        names.update(r["name"] for r in batch if r.get("private"))
        page += 1


def private_minutes(gh, year, month, owner=OWNER):
    """Minutes the owner's private repos used this month.

    Each owner has its own 2,000 free minutes, so a repo of another owner is
    gated on that owner's figure, not on ViktorBarzin's."""
    account = "users" if owner == OWNER else "orgs"
    usage = gh.get(f"/{account}/{owner}/settings/billing/usage?year={year}&month={month}")
    private = private_repos(gh, owner)
    return sum(
        weighted(i)
        for i in usage["usageItems"]
        if i.get("unitType") == "Minutes" and i.get("repositoryName", "").split("/")[-1] in private
    )


def refused(jobs, annotations_for):
    """True when GitHub turned the run's jobs away for billing.

    A refused job ends at once with no runner and no steps, and its check run
    carries the billing message (seen on 2026-10-30).
    """
    for job in jobs:
        if job.get("conclusion") == "failure" and not job.get("steps") and not job.get("runner_name"):
            notes = annotations_for(job["id"])
            if notes is None:
                # A fine-grained token cannot read check-run annotations (no
                # Checks permission exists for it), so a job that GitHub ended
                # at once with no runner and no steps is taken as refused.
                return True
            text = " ".join(a.get("message", "") for a in notes)
            if any(w in text for w in REFUSAL_WORDS):
                return True
    return False


def annotations_reader(gh, repo):
    """annotations_for(job_id) for refused(): None when the token may not read them."""
    def read(job_id):
        try:
            return gh.get(f"{repo_path(repo)}/check-runs/{job_id}/annotations") or []
        except urllib.error.HTTPError as e:
            if e.code in (401, 403, 404):
                return None
            raise
    return read


def dispatch(gh, repo, workflow, ref, runner):
    gh.post(
        f"{repo_path(repo)}/actions/workflows/{workflow}/dispatches",
        {"ref": ref, "inputs": {"runner": runner}},
    )


def watch_for_refusal(gh, repo, workflow, since):
    """Wait for the dispatched run to start; True if GitHub refused it.

    Says in the log what it saw: the run it found, or that GitHub has not
    listed it yet (the run list lags the dispatch by seconds to a minute).
    The dispatch has already succeeded here, so a failed poll is reported
    and retried, never raised: it must not read as "the build did not start".
    """
    deadline = time.time() + WATCH_SECONDS
    listed = None
    while time.time() < deadline:
        time.sleep(10)
        try:
            runs = gh.get(f"{repo_path(repo)}/actions/workflows/{workflow}/runs?event=workflow_dispatch&per_page=5")
            fresh = [r for r in (runs or {}).get("workflow_runs") or [] if r.get("created_at", "") >= since]
            if not fresh:
                continue
            run = fresh[0]
            if listed is None:
                listed = run
                url = run.get("html_url") or f"https://github.com/{full_name(repo)}/actions/runs/{run['id']}"
                print(f"ci-route: GitHub lists the dispatched run {run['id']}: {url}")
            jobs = (gh.get(f"{repo_path(repo)}/actions/runs/{run['id']}/jobs") or {}).get("jobs") or []
            if refused(jobs, annotations_reader(gh, repo)):
                return True
            if any(j.get("runner_name") or j.get("steps") for j in jobs):
                print(f"ci-route: a GitHub runner took run {run['id']}; the build has started")
                return False
        except (OSError, ValueError, KeyError, TypeError) as e:  # URLError, HTTPError, timeouts, bad JSON
            print(f"ci-route: could not read the run list this time ({e}); the dispatch itself succeeded, retrying")
    if listed is None:
        print(
            f"ci-route: the dispatch succeeded, but GitHub has not listed the run within {WATCH_SECONDS}s; "
            f"it normally appears soon (gh run list -R {full_name(repo)} --workflow {workflow})"
        )
    else:
        print(f"ci-route: no runner took run {listed['id']} within {WATCH_SECONDS}s; leaving it queued on GitHub")
    return False


def active_run(gh, repo, workflow, ref):
    """The run of the workflow that is queued or running at the ref's tip, or None.

    A finished run does not count: routing a commit that already built
    rebuilds it on purpose.
    """
    sha = gh.get(f"{repo_path(repo)}/commits/{ref}")["sha"]
    runs = gh.get(f"{repo_path(repo)}/actions/workflows/{workflow}/runs?head_sha={sha}&per_page=20") or {}
    for run in runs.get("workflow_runs") or []:
        if run.get("head_branch") == ref and run.get("status") in ACTIVE:
            return run
    return None


def building_run(gh, repo, workflow, ref, overlapped):
    """The run already building the ref's tip; after an earlier route, look a few times."""
    for attempt in range(LIST_TRIES if overlapped else 1):
        if attempt:
            time.sleep(10)
        run = active_run(gh, repo, workflow, ref)
        if run:
            return run
    return None


def route(gh, repo, workflow, ref, minutes_used, watch, start_runner, force=None, building=lambda: None):
    """Dispatch the workflow and return where it runs: 'hosted' or 'homelab',
    'not-routed' when a hosted-only workflow was not dispatched, or
    'already-building' when a run of the ref's tip is queued or running."""
    run = building()
    if run:
        url = run.get("html_url") or f"https://github.com/{full_name(repo)}/actions/runs/{run['id']}"
        print(f"ci-route: run {run['id']} is already building {run['head_sha'][:8]}, the tip of {ref}; "
              f"not dispatching {workflow} again: {url}")
        return "already-building"
    hosted_only = force == "hosted-only"
    target = None if hosted_only else force
    if target is None:
        if not gh.get(repo_path(repo))["private"]:
            target = "hosted"
        else:
            used = minutes_used()
            print(f"ci-route: private minutes this month {used:.0f} of 2000 (gate {GATE_MINUTES})")
            target = "hosted" if used < GATE_MINUTES else "homelab"
    if target == "homelab" and hosted_only:
        print(f"ci-route: {repo} {workflow} builds only on GitHub, and the minutes are at the gate; not dispatched")
        return "not-routed"
    if target == "hosted":
        since = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        dispatch(gh, repo, workflow, ref, "ubuntu-latest")
        print(f"ci-route: {repo} {workflow} on {ref} -> GitHub runners")
        if force == "hosted":
            print("ci-route: --force-hosted, so the run is not watched")
            return "hosted"
        if not watch(gh, repo, workflow, since):
            return "hosted"
        if hosted_only:
            print("ci-route: GitHub refused the job for billing; it builds only on GitHub, so nothing else is dispatched")
            return "not-routed"
        print("ci-route: GitHub refused the job for billing; moving it to the homelab")
    dispatch(gh, repo, workflow, ref, "homelab")
    start_runner(repo)
    print(f"ci-route: {repo} {workflow} on {ref} -> homelab runner")
    return "homelab"

