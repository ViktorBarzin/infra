#!/usr/bin/env python3
"""ci-route: starts each listed repo's GitHub workflows when Forgejo says a push landed.

One instance-wide Forgejo webhook (stacks/ci-route) posts every push here.
The service answers at once and routes in the background (docs/architecture/
ci-cd.md, "ci-route"):

1. drop pushes of repos not on the opt-in list, deleted refs and commits
   marked [skip ci];
2. read the repo's rules (.ci-route.yml at the pushed commit, see rules.py)
   and the changed files (Forgejo compare before...after);
3. map the Forgejo repo to its GitHub repo through its push mirror;
4. wait until GitHub's ref contains the pushed commit, since
   workflow_dispatch builds GitHub's tip; give up after MIRROR_WAIT_SECONDS,
   post the mirror's last error to Slack and never dispatch;
5. route each workflow with ci_route.route: GitHub's runners under the
   minutes gate, the homelab runner past it (the gha-runner pipeline in its
   own Woodpecker repo).

Routes of the same repo, workflow, ref and force run one at a time, and a
push that arrives while one waits joins it: a dispatch builds the tip, so
one dispatch covers both.

A backstop pass, at start and every BACKSTOP_SECONDS, compares each listed
repo's branch tips with the head_sha of GitHub's runs and routes any commit
that the rules say should have built and did not. Pending routes live in
memory; a restart drops them, and the start-up pass finds them again from
Forgejo's tips and GitHub's runs.

A homelab sweep, every HOMELAB_SWEEP_SECONDS, looks at each repo that a
route sent to the homelab runner, or whose unfinished run the backstop saw,
and starts the gha-runner pipeline again for a queued homelab job when no
pipeline of that repo is waiting or running. GitHub can create a job after
the pipeline started at dispatch has gone idle and exited.

DRY_RUN=1 does everything up to the dispatch and logs what it would do.

Endpoints: POST /hooks/forgejo (HMAC-signed webhook), POST /route (bearer
API_TOKEN; synchronous route for homelab deploy tv), GET /routes?repo=&sha= (what happened to a
commit), GET /healthz, GET /metrics.
"""

import collections
import datetime
import hmac
import http.server
import itertools
import json
import os
import pathlib
import sys
import threading
import time
import traceback
import urllib.error
import urllib.parse
import urllib.request

import ci_route
import rules

RULES_FILE = ".ci-route.yml"
# A route that found nothing building may have just dispatched; GitHub lists a
# dispatched run some seconds late, so a route of the same key soon after
# looks a few times (ci_route.building_run).
OVERLAP_SECONDS = 300
RECORDS_KEPT = 3000
MINUTES_CACHE_SECONDS = 120
# The gha-runner pipeline started at dispatch exits once no homelab job of the
# repo has waited for 15 s, and GitHub can create a job later than that: on
# 2026-12-29 cloud build.yml's only job came 31 minutes after its run, and
# nothing started a runner for it. So every HOMELAB_SWEEP_SECONDS the service
# looks at each repo with unfinished homelab work and starts the pipeline for
# a queued homelab job when no pipeline of that repo is waiting or running.
HOMELAB_SWEEP_SECONDS = 60
# A repo stays watched this long after a homelab route even with no
# unfinished run, since GitHub lists a dispatched run up to a minute late.
HOMELAB_LIST_GRACE = 600
# Pipelines the sweep starts for one job before it gives up and posts to
# Slack: a node move can kill one pipeline, three in a row is not transient.
RUNNER_STARTS_PER_JOB = 3
# Woodpecker pipeline states that will still take a job.
RUNNER_ACTIVE = {"created", "pending", "running"}
# Run conclusions that leave a branch red.
FAILED = {"failure", "timed_out", "startup_failure"}


def log(what, /, **fields):
    fields = {"ts": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"), "event": what, **fields}
    print(json.dumps(fields, default=str), flush=True)


def now_iso():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class Config:
    def __init__(self, env=os.environ):
        self.dry_run = env.get("DRY_RUN", "1") not in ("0", "false", "")
        self.forgejo_url = env.get("FORGEJO_URL", "http://forgejo.forgejo.svc.cluster.local").rstrip("/")
        self.forgejo_token = env.get("FORGEJO_TOKEN", "")
        self.webhook_secret = env.get("WEBHOOK_SECRET", "")
        self.api_token = env.get("API_TOKEN", "")
        self.slack_webhook = env.get("SLACK_WEBHOOK", "")
        self.woodpecker_url = env.get("WOODPECKER_URL", "http://woodpecker-server.woodpecker.svc.cluster.local").rstrip("/")
        self.woodpecker_token = env.get("WOODPECKER_TOKEN", "")
        self.runner_repo_id = env.get("RUNNER_WOODPECKER_REPO", "")
        self.opt_in_file = env.get("OPT_IN_FILE", "/config/repos.txt")
        self.mirror_wait = int(env.get("MIRROR_WAIT_SECONDS", "600"))
        self.mirror_poll = int(env.get("MIRROR_POLL_SECONDS", "5"))
        self.backstop_every = int(env.get("BACKSTOP_SECONDS", "1200"))
        self.port = int(env.get("PORT", "8080"))
        # GITHUB_TOKEN_<OWNER>: one token per GitHub owner. GITHUB_TOKEN_FALLBACK
        # serves owners with no token of their own, only while DRY_RUN is set.
        self.github_tokens = {
            k[len("GITHUB_TOKEN_"):].lower(): v
            for k, v in env.items()
            if k.startswith("GITHUB_TOKEN_") and v and k != "GITHUB_TOKEN_FALLBACK"
        }
        self.github_fallback = env.get("GITHUB_TOKEN_FALLBACK", "") if self.dry_run else ""


class HTTPClient:
    """JSON over HTTP with a token header; GET returns None on 404."""

    def __init__(self, base, header):
        self.base, self.header = base, header

    def call(self, method, path, body=None, raw=False, timeout=30):
        req = urllib.request.Request(
            self.base + path,
            method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={**self.header, "Content-Type": "application/json", "Accept": "application/json"},
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                data = resp.read()
        except urllib.error.HTTPError as e:
            if e.code == 404 and method == "GET":
                return None
            raise
        if raw:
            return data.decode()
        return json.loads(data) if data else None


class Forgejo:
    def __init__(self, url, token):
        self.http = HTTPClient(url + "/api/v1", {"Authorization": f"token {token}"} if token else {})

    def repo(self, full):
        return self.http.call("GET", f"/repos/{full}")

    def mirrors(self, full):
        return self.http.call("GET", f"/repos/{full}/push_mirrors") or []

    def rules_text(self, full, ref):
        q = urllib.parse.quote(ref, safe="")
        return self.http.call("GET", f"/repos/{full}/raw/{RULES_FILE}?ref={q}", raw=True)

    def compare(self, full, base, head):
        """(changed file names, commits) of base...head, or None. Each commit is
        (message, its own file names, or None when Forgejo sent none)."""
        try:
            c = self.http.call("GET", f"/repos/{full}/compare/{base}...{head}")
        except (OSError, ValueError) as e:
            log("forgejo-compare-failed", repo=full, base=base, head=head, error=str(e))
            return None
        if not c:
            return None
        files = [f["filename"] for f in c.get("files") or []]
        commits = [((x.get("commit") or {}).get("message", ""),
                    None if x.get("files") is None else [f["filename"] for f in x["files"]])
                   for x in c.get("commits") or []]
        return files, commits

    def branch(self, full, name):
        b = self.http.call("GET", f"/repos/{full}/branches/{urllib.parse.quote(name, safe='')}")
        if not b:
            return None
        return {"sha": b["commit"]["id"], "message": b["commit"].get("message", "")}

    def tag_commit(self, full, name):
        t = self.http.call("GET", f"/repos/{full}/tags/{urllib.parse.quote(name, safe='')}")
        return t and t["commit"]["sha"]


class Metrics:
    def __init__(self):
        self.lock = threading.Lock()
        self.counters = collections.Counter()
        self.gauges = {}
        self.help = {}

    def inc(self, name, value=1, **labels):
        with self.lock:
            self.counters[(name, tuple(sorted(labels.items())))] += value

    def set(self, name, value, **labels):
        with self.lock:
            self.gauges[(name, tuple(sorted(labels.items())))] = value

    def replace(self, name, series):
        """Set every series of gauge `name` to `series` ({labels dict as sorted tuple: value}),
        dropping the ones not in it."""
        with self.lock:
            for key in [k for k in self.gauges if k[0] == name]:
                del self.gauges[key]
            for labels, value in series.items():
                self.gauges[(name, labels)] = value

    def render(self):
        out = []
        with self.lock:
            items = [(k, v, "counter") for k, v in self.counters.items()] + [
                (k, v, "gauge") for k, v in self.gauges.items()]
        seen = set()
        for (name, labels), value, kind in sorted(items, key=lambda x: x[0]):
            if name not in seen:
                out.append(f"# TYPE {name} {kind}")
                seen.add(name)
            lab = ",".join(f'{k}="{str(v)}"' for k, v in labels)
            out.append(f"{name}{{{lab}}} {value}" if lab else f"{name} {value}")
        return "\n".join(out) + "\n"


class Route:
    """One route of one workflow at one ref: a webhook's, the backstop's or an API caller's."""

    _ids = itertools.count(1)

    def __init__(self, repo, github, workflow, kind, ref, sha, origin, hosted_only=False, force=None):
        self.id = next(self._ids)
        self.repo, self.github, self.workflow = repo, github, workflow
        self.kind, self.ref, self.sha = kind, ref, sha
        self.shas = [sha] if sha else []
        self.origin, self.hosted_only, self.force = origin, hosted_only, force
        self.state = "pending"  # pending, waiting-mirror, routing, done, failed
        self.result = None  # hosted, homelab, already-building, not-routed, mirror-timeout, failed; would-* in a dry run
        self.detail = ""
        self.created = now_iso()
        self.dispatched_at = None
        self.finished = None
        self.run = None
        self.done = threading.Event()

    @property
    def key(self):
        return (self.github.lower(), self.workflow, self.ref, self.force or ("hosted-only" if self.hosted_only else ""))

    def view(self):
        return {k: getattr(self, k) for k in (
            "id", "repo", "github", "workflow", "kind", "ref", "sha", "shas", "origin", "hosted_only", "force",
            "state", "result", "detail", "created", "dispatched_at", "finished", "run")}


class Service:
    def __init__(self, cfg, forgejo, github_factory=ci_route.GitHub, spawn=None, sleep=time.sleep, clock=time.time,
                 slack=None, start_runner=None, watch=ci_route.watch_for_refusal):
        self.cfg = cfg
        self.forgejo = forgejo
        self.github_factory = github_factory
        self.spawn = spawn or (lambda fn: threading.Thread(target=fn, daemon=True).start())
        self.sleep, self.clock = sleep, clock
        self.slack = slack or self._slack
        self.start_runner = start_runner or self._start_runner
        self.runner_active = self._runner_active
        self.watch = watch
        self.homelab = {}  # GitHub repo, lower case -> (name, watched at least until this clock time)
        self.runner_starts = collections.Counter()  # GitHub job id -> pipelines the sweep started for it
        self.metrics = Metrics()
        self.failing_since = {}  # labels -> start of the red streak, filled by each backstop pass
        self.lock = threading.RLock()
        self.active = {}  # key -> Route still pending or running
        self.routes = collections.OrderedDict()  # id -> Route, newest last
        self.pushes = collections.deque(maxlen=RECORDS_KEPT)
        self.handling = collections.Counter()  # Forgejo repo -> pushes being read
        self.last_dispatch = {}
        self.githubs = {}
        self.minutes_cache = {}
        self.mirror_cache = {}
        self.opt_in, self.opt_in_mtime = set(), None
        self.metrics.set("ci_route_dry_run", 1 if cfg.dry_run else 0)
        # Counters the alerts watch start at 0: Prometheus sees no increase in
        # a series whose first sample is already 1.
        for result in ("failed", "rules-error", "mirror-timeout"):
            self.metrics.inc("ci_route_routes_total", 0, result=result)
        self.metrics.inc("ci_route_backstop_missed_total", 0)
        self.metrics.inc("ci_route_mirror_timeouts_total", 0)

    # ---- inputs ---------------------------------------------------------

    def listed(self):
        """The opt-in list, re-read when its ConfigMap file changes."""
        try:
            mtime = os.stat(self.cfg.opt_in_file).st_mtime
            if mtime != self.opt_in_mtime:
                self.opt_in = rules.parse_opt_in(pathlib.Path(self.cfg.opt_in_file).read_text())
                self.opt_in_mtime = mtime
                self.metrics.set("ci_route_listed_repos", len(self.opt_in))
                log("opt-in-loaded", repos=len(self.opt_in))
        except OSError as e:
            log("opt-in-unreadable", error=str(e))
        return self.opt_in

    def github_for(self, full):
        owner = full.split("/")[0].lower()
        with self.lock:
            gh = self.githubs.get(owner)
            if gh is None:
                token = self.cfg.github_tokens.get(owner) or self.cfg.github_fallback
                if not token:
                    raise LookupError(f"no GitHub token for owner {owner}")
                gh = self.githubs[owner] = self.github_factory(token)
            return gh

    def github_repo_of(self, repo):
        """GitHub owner/name of a Forgejo repo, from its push mirror (cached 10 min)."""
        hit = self.mirror_cache.get(repo)
        if hit and hit[1] > self.clock():
            return hit[0]
        gh = rules.github_repo(self.forgejo.mirrors(repo))
        self.mirror_cache[repo] = (gh, self.clock() + 600)
        return gh

    def minutes_used(self, gh, full):
        owner = full.split("/")[0]
        now = datetime.datetime.now(datetime.timezone.utc)
        hit = self.minutes_cache.get(owner)
        if hit and hit[1] > self.clock():
            return hit[0]
        used = ci_route.private_minutes(gh, now.year, now.month, owner if owner.lower() != "viktorbarzin" else ci_route.OWNER)
        self.minutes_cache[owner] = (used, self.clock() + MINUTES_CACHE_SECONDS)
        self.metrics.set("ci_route_github_private_minutes", used, owner=owner)
        return used

    # ---- webhook --------------------------------------------------------

    def handle_push(self, payload, delivery=""):
        """Decide which workflows a push starts and queue their routes. Returns the push record."""
        try:
            return self._handle_push(payload, delivery)
        except Exception as e:  # noqa: BLE001 - Forgejo or GitHub failed while the push was read
            repo = (payload.get("repository") or {}).get("full_name")
            self.metrics.inc("ci_route_routes_total", result="failed")
            log("push-error", repo=repo, ref=payload.get("ref"), after=payload.get("after"),
                error=f"{type(e).__name__}: {e}", trace=traceback.format_exc()[-800:])
            self.slack(f"ci-route could not read the push of {repo} {payload.get('ref')} at "
                       f"{(payload.get('after') or '')[:8]} ({type(e).__name__}: {e}); nothing was started. "
                       "A branch push is built by the next backstop pass; a tag push needs POST /route.")
            return None

    def _handle_push(self, payload, delivery):
        push = rules.parse_push(payload)
        name = ((payload.get("repository") or {}).get("full_name") or "").lower()
        record = {"delivery": delivery, "repo": name, "ref": payload.get("ref"), "after": payload.get("after"),
                  "before": payload.get("before"), "received": now_iso(), "decisions": [], "ignored": None}
        with self.lock:
            self.pushes.append(record)
        if isinstance(push, rules.Ignored):
            return self._ignored(record, push.reason)
        if push.repo not in self.listed():
            return self._ignored(record, "not-listed")
        with self.lock:
            self.handling[push.repo] += 1
        try:
            github = self.github_repo_of(push.repo)
            if not github:
                return self._ignored(record, "no-github-mirror")
            record["github"] = github
            ref_for_rules = push.after if push.kind == "branch" else push.name
            try:
                rule_list = rules.parse_rules(self.forgejo.rules_text(push.repo, ref_for_rules))
            except rules.RulesError as e:
                record["ignored"] = "rules-error"
                record["error"] = str(e)
                self.metrics.inc("ci_route_routes_total", result="rules-error")
                self.slack(f"ci-route: {push.repo} {RULES_FILE} at {push.after[:8]} is not valid ({e}); nothing built.")
                log("push", **record)
                return record
            files = None
            if push.kind == "branch" and rules.files_knowable(push):
                cmp = self.forgejo.compare(push.repo, push.before, push.after)
                files = cmp[0] if cmp else None
            sha = push.after
            if push.kind == "tag":
                sha = self.forgejo.tag_commit(push.repo, push.name) or push.after
            for d in rules.decide(push, rule_list, push.default_branch, files):
                record["decisions"].append({"workflow": d.workflow, "start": d.start, "reason": d.reason})
                self.metrics.inc("ci_route_push_decisions_total", decision="start" if d.start else f"skip-{d.reason}")
                if d.start:
                    self.enqueue(Route(push.repo, github, d.workflow, push.kind, push.name, sha, "push",
                                       hosted_only=d.hosted_only))
            log("push", **record)
            return record
        finally:
            with self.lock:
                self.handling[push.repo] -= 1

    def _ignored(self, record, reason):
        record["ignored"] = reason
        self.metrics.inc("ci_route_push_decisions_total", decision=f"ignored-{reason}")
        log("push", **record)
        return record

    # ---- routing --------------------------------------------------------

    def enqueue(self, route):
        """Start the route, or fold it into the same key's route that has not dispatched yet."""
        with self.lock:
            cur = self.active.get(route.key)
            if cur is not None and cur.state in ("pending", "waiting-mirror") and "api" not in (cur.origin, route.origin):
                if route.sha and route.sha not in cur.shas:
                    cur.shas.append(route.sha)
                    cur.sha = route.sha
                log("route-joined", id=cur.id, sha=route.sha, origin=route.origin)
                return cur
            # Otherwise a route of the same key runs after the current one.
            self.active[route.key] = route
            self.routes[route.id] = route
            while len(self.routes) > RECORDS_KEPT:
                self.routes.popitem(last=False)
        self.metrics.set("ci_route_pending_routes", len(self.active))
        self.spawn(lambda: self._run(route, cur))
        return route

    def _run(self, route, before=None):
        if before is not None:
            before.done.wait(timeout=3600)
        try:
            gh = self.github_for(route.github)
            if route.origin != "api" and not self._wait_for_mirror(gh, route):
                return
            route.state = "routing"
            route.result = self._route(gh, route)
            route.state = "done"
        except Exception as e:  # noqa: BLE001 - every failure must be recorded, alerted and logged
            route.state, route.result = "failed", "failed"
            route.detail = f"{type(e).__name__}: {e}"
            detail = e.read()[:300] if isinstance(e, urllib.error.HTTPError) else ""
            log("route-error", id=route.id, error=route.detail, body=str(detail), trace=traceback.format_exc()[-800:])
            self.slack(f"ci-route FAILED for {route.github} {route.workflow} on {route.ref} at {route.sha[:8]}: "
                       f"{route.detail}. The build did not start.")
        finally:
            route.finished = now_iso()
            with self.lock:
                if self.active.get(route.key) is route:
                    del self.active[route.key]
            self.metrics.set("ci_route_pending_routes", len(self.active))
            self.metrics.inc("ci_route_routes_total", result=route.result or "failed")
            log("route", **route.view(), dry_run=self.cfg.dry_run)
            route.done.set()

    def _mirror_has(self, gh, route, sha=None):
        sha = sha or route.sha
        if route.kind == "tag":
            c = gh.get(f"/repos/{route.github}/commits/{urllib.parse.quote(route.ref, safe='')}")
            return bool(c) and c.get("sha") == sha
        c = gh.get(f"/repos/{route.github}/compare/{sha}...{urllib.parse.quote(route.ref, safe='')}")
        return bool(c) and c.get("status") in ("identical", "ahead")

    def _wait_for_mirror(self, gh, route):
        """Wait until GitHub's ref contains every commit of the route: joined
        pushes arrive in any order, so the newest sha is not always the last."""
        route.state = "waiting-mirror"
        start = self.clock()
        deadline = start + self.cfg.mirror_wait
        confirmed = set()
        while True:
            try:
                for sha in list(route.shas):
                    if sha not in confirmed and self._mirror_has(gh, route, sha):
                        confirmed.add(sha)
                with self.lock:
                    # Stop taking joins only once every sha, including one that
                    # joined during the checks, is on GitHub.
                    if set(route.shas) <= confirmed:
                        route.state = "routing"
                if route.state == "routing":
                    waited = self.clock() - start
                    self.metrics.inc("ci_route_mirror_wait_seconds_sum", waited)
                    self.metrics.inc("ci_route_mirror_wait_seconds_count")
                    return True
            except urllib.error.HTTPError as e:
                # 404: GitHub does not have the commit yet; 5xx: try again.
                if e.code != 404 and e.code < 500:
                    raise
            except OSError as e:  # timeouts and connection errors: try again
                log("mirror-check-failed", id=route.id, error=str(e))
            if self.clock() >= deadline:
                break
            self.sleep(self.cfg.mirror_poll)
        mirror_error = ""
        try:
            mirror_error = "; ".join(m.get("last_error") or "" for m in self.forgejo.mirrors(route.repo)).strip("; ")
        except (OSError, ValueError) as e:
            mirror_error = f"(could not read the push mirror: {e})"
        route.state, route.result = "failed", "mirror-timeout"
        route.detail = f"GitHub's {route.ref} did not contain {', '.join(x[:8] for x in route.shas if x not in confirmed)} after {self.cfg.mirror_wait}s; mirror error: {mirror_error or 'none'}"
        self.metrics.inc("ci_route_mirror_timeouts_total")
        self.slack(f"ci-route: the GitHub mirror of {route.repo} did not get {route.sha[:8]} on {route.ref} within "
                   f"{self.cfg.mirror_wait // 60} min, so {route.workflow} was not started. Mirror error: "
                   f"{mirror_error or 'none recorded'}. Fix the mirror, then push again or POST /route.")
        return False

    def _building(self, gh, route, overlapped):
        try:
            return ci_route.building_run(gh, route.github, route.workflow, route.ref, overlapped)
        except (OSError, ValueError, KeyError, TypeError) as e:
            log("building-check-failed", id=route.id, error=str(e))
            return None

    def _route(self, gh, route):
        force = route.force or ("hosted-only" if route.hosted_only else None)
        overlapped = self.clock() - self.last_dispatch.get(route.key, float("-inf")) < OVERLAP_SECONDS
        if self.cfg.dry_run:
            return self._dry_run(gh, route, force, overlapped)
        route.dispatched_at = now_iso()
        result = ci_route.route(
            gh, route.github, route.workflow, route.ref,
            lambda: self.minutes_used(gh, route.github),
            self.watch,
            self.start_runner,
            force,
            lambda: self._building(gh, route, overlapped),
        )
        if result in ("hosted", "homelab"):
            self.last_dispatch[route.key] = self.clock()
        if result == "homelab":
            self.watch_homelab(route.github, HOMELAB_LIST_GRACE)
        return result

    def _dry_run(self, gh, route, force, overlapped):
        """What ci_route.route would do, without dispatching."""
        run = self._building(gh, route, overlapped)
        hosted_only = force == "hosted-only"
        target = None if hosted_only else force
        if target is None:
            private = gh.get(ci_route.repo_path(route.github))["private"]
            target = "hosted" if not private or self.minutes_used(gh, route.github) < ci_route.GATE_MINUTES else "homelab"
        if target == "homelab" and hosted_only:
            target = "not-routed"
        route.detail = f"target {target}" + (f"; run {run['id']} already builds the tip" if run else "")
        return "would-already-building" if run else f"would-{target}"

    def _woodpecker(self):
        if not (self.cfg.woodpecker_token and self.cfg.runner_repo_id):
            raise RuntimeError("no Woodpecker token or gha-runner repo id; cannot start the homelab runner")
        return HTTPClient(self.cfg.woodpecker_url + "/api", {"Authorization": f"Bearer {self.cfg.woodpecker_token}"})

    def _runner_active(self, repo):
        """True when a gha-runner pipeline for this GitHub repo has not finished."""
        pipelines = self._woodpecker().call("GET", f"/repos/{self.cfg.runner_repo_id}/pipelines?perPage=50") or []
        return any(p.get("status") in RUNNER_ACTIVE
                   and ci_route.full_name((p.get("variables") or {}).get("RUNNER_REPO") or "-").lower() == repo.lower()
                   for p in pipelines)

    def _start_runner(self, repo):
        """Start the gha-runner pipeline (its own Woodpecker repo) for this GitHub repo."""
        wp = self._woodpecker()
        body = {"branch": "master", "variables": {"PIPELINE": "gha-runner", "RUNNER_REPO": repo}}
        for attempt in range(3):
            try:
                p = wp.call("POST", f"/repos/{self.cfg.runner_repo_id}/pipelines", body, timeout=60)
                log("runner-started", repo=repo, pipeline=(p or {}).get("number"))
                return
            except (OSError, ValueError) as e:
                log("runner-start-failed", repo=repo, attempt=attempt + 1, error=str(e))
                self.sleep(15)
        raise RuntimeError("could not start the gha-runner pipeline")

    # ---- homelab sweep ----------------------------------------------------

    def watch_homelab(self, github, keep=0):
        """Look at this repo's homelab jobs on each sweep: while it has an
        unfinished run, and for at least `keep` seconds."""
        if self.cfg.dry_run:
            return
        with self.lock:
            until = max(self.homelab.get(github.lower(), (github, 0))[1], self.clock() + keep)
            self.homelab[github.lower()] = (github, until)

    def sweep_homelab(self):
        """Start the gha-runner pipeline for each watched repo whose queued
        homelab job no pipeline will take."""
        with self.lock:
            watched = list(self.homelab.items())
        for key, (github, until) in watched:
            try:
                self._sweep_repo(key, github, until)
            except Exception as e:  # noqa: BLE001 - one repo must not stop the sweep
                log("homelab-sweep-error", github=github, error=f"{type(e).__name__}: {e}")

    def _sweep_repo(self, key, github, until):
        gh = self.github_for(github)
        runs = [r for r in (gh.get(f"/repos/{github}/actions/runs?per_page=20") or {}).get("workflow_runs") or []
                if r.get("status") in ci_route.ACTIVE]
        if not runs:
            if self.clock() >= until:
                with self.lock:
                    if self.homelab.get(key) == (github, until):
                        del self.homelab[key]
            return
        waiting = [(run, job) for run in runs
                   for job in (gh.get(f"/repos/{github}/actions/runs/{run['id']}/jobs") or {}).get("jobs") or []
                   if job.get("status") == "queued" and "homelab" in (job.get("labels") or [])]
        if not waiting or self.runner_active(github):
            return
        fresh = []
        for run, job in waiting:
            starts = self.runner_starts[job["id"]]
            if starts < RUNNER_STARTS_PER_JOB:
                fresh.append(job)
            elif starts == RUNNER_STARTS_PER_JOB:
                self.runner_starts[job["id"]] += 1  # post once
                log("homelab-job-stuck", github=github, run=run["id"], job=job["id"])
                self.slack(f"ci-route: homelab job {job.get('name')} of {github} run {run['id']} still waits for a "
                           f"runner after ci-route started the gha-runner pipeline {RUNNER_STARTS_PER_JOB} times; "
                           f"look at the pipelines of Woodpecker repo {self.cfg.runner_repo_id}: "
                           f"https://github.com/{github}/actions/runs/{run['id']}")
        if not fresh:
            return
        for job in fresh:
            self.runner_starts[job["id"]] += 1
        log("homelab-job-waiting", github=github, jobs=[j["id"] for j in fresh])
        self.metrics.inc("ci_route_homelab_runner_starts_total")
        self.start_runner(github)

    def homelab_loop(self):
        while True:
            self.sleep(HOMELAB_SWEEP_SECONDS)
            try:
                self.sweep_homelab()
            except Exception as e:  # noqa: BLE001
                log("homelab-sweep-crashed", error=f"{type(e).__name__}: {e}")

    def _slack(self, text):
        log("slack", text=text)
        if not self.cfg.slack_webhook:
            return
        try:
            HTTPClient(self.cfg.slack_webhook, {}).call("POST", "", {"text": text}, raw=True, timeout=15)
        except (OSError, ValueError) as e:
            log("slack-failed", error=str(e))

    # ---- API ------------------------------------------------------------

    def route_now(self, repo, workflow, ref, force=None, wait=900):
        """POST /route: route a workflow at the ref's current tip and return the result."""
        github = ci_route.full_name(repo)
        route = self.enqueue(Route(github.lower(), github, workflow, "branch", ref, "", "api", force=force or None))
        route.done.wait(timeout=wait)
        return route

    def find(self, repo, sha):
        """Push records and routes of a commit, for GET /routes."""
        repo, sha = (repo or "").lower(), (sha or "").lower()
        with self.lock:
            routes = [r for r in self.routes.values()
                      if repo in (r.repo.lower(), r.github.lower()) and any(s.startswith(sha) for s in r.shas)]
            pushes = [p for p in self.pushes
                      if repo in (p["repo"], (p.get("github") or "").lower()) and (p.get("after") or "").startswith(sha)]
        for r in routes:
            if r.state == "done" and r.result in ("hosted", "homelab", "already-building") and not (r.run or {}).get("conclusion"):
                self._resolve_run(r)
        views = [r.view() for r in routes]
        listed = repo in self.listed()
        if not pushes and not routes and listed and len(sha) == 40:
            # Records live in memory, so after a restart GitHub's runs of the
            # commit are the record.
            views = self._runs_of(repo, sha)
        # listed: ci-route builds this repo's pushes, so a caller waits for its
        # record rather than for a Woodpecker pipeline (homelab ci watch).
        return {"repo": repo, "sha": sha, "dry_run": self.cfg.dry_run, "listed": listed,
                "pushes": pushes, "routes": views}

    def _runs_of(self, repo, sha):
        """GitHub's runs of a commit, shaped as routes, for a commit this process never saw."""
        try:
            github = self.github_repo_of(repo)
            if not github:
                return []
            gh = self.github_for(github)
            runs = (gh.get(f"/repos/{github}/actions/runs?head_sha={sha}&per_page=20") or {}).get("workflow_runs") or []
        except (OSError, ValueError, KeyError, LookupError) as e:
            log("run-lookup-failed", repo=repo, sha=sha, error=str(e))
            return []
        return [{"workflow": (r.get("path") or "").rsplit("/", 1)[-1] or r.get("name"), "github": github, "sha": sha,
                 "origin": "github", "state": "done", "result": "found", "detail": "from GitHub's runs of the commit",
                 "run": {"id": r["id"], "url": r.get("html_url"), "status": r.get("status"),
                         "conclusion": r.get("conclusion"), "head_sha": r.get("head_sha")}}
                for r in runs if r.get("event") == "workflow_dispatch"]

    def _resolve_run(self, route):
        """The GitHub run that builds a route's commit, looked up when asked for."""
        try:
            gh = self.github_for(route.github)
            base = f"/repos/{route.github}/actions/workflows/{route.workflow}/runs"
            runs = (gh.get(f"{base}?head_sha={route.sha}&per_page=5") or {}).get("workflow_runs") or []
            if not runs and route.dispatched_at:
                recent = (gh.get(f"{base}?event=workflow_dispatch&branch={urllib.parse.quote(route.ref)}&per_page=5") or {}).get("workflow_runs") or []
                runs = sorted((r for r in recent if r.get("created_at", "") >= route.dispatched_at[:19]),
                              key=lambda r: r.get("created_at", ""))
            if runs:
                r = runs[0]
                route.run = {"id": r["id"], "url": r.get("html_url"), "status": r.get("status"),
                             "conclusion": r.get("conclusion"), "head_sha": r.get("head_sha")}
        except (OSError, ValueError, KeyError, LookupError) as e:
            log("run-lookup-failed", id=route.id, error=str(e))

    # ---- backstop -------------------------------------------------------

    def backstop_once(self):
        """Route every listed repo's branch tip that should have built and did not."""
        missed = 0
        self.failing_since = {}
        for repo in sorted(self.listed()):
            try:
                missed += self._backstop_repo(repo)
            except Exception as e:  # noqa: BLE001 - one repo must not stop the pass
                self.metrics.inc("ci_route_backstop_errors_total", repo=repo)
                log("backstop-error", repo=repo, error=f"{type(e).__name__}: {e}")
        # Only listed repos keep a series, so a repo taken off the list stops alerting.
        self.metrics.replace("ci_route_default_branch_failing_since_seconds", self.failing_since)
        self.metrics.set("ci_route_backstop_last_run_timestamp_seconds", int(self.clock()))
        for owner, gh in list(self.githubs.items()):
            if getattr(gh, "expires_at", None):
                self.metrics.set("ci_route_github_token_expiry_timestamp_seconds", int(gh.expires_at), owner=owner)
        log("backstop", missed=missed)
        return missed

    def _backstop_repo(self, repo):
        with self.lock:
            if self.handling[repo]:
                return 0
        info = self.forgejo.repo(repo)
        if not info or info.get("archived"):
            return 0
        github = self.github_repo_of(repo)
        if not github:
            return 0
        default = info.get("default_branch") or "master"
        tip0 = self.forgejo.branch(repo, default)
        if not tip0:
            return 0
        try:
            rule_list = rules.parse_rules(self.forgejo.rules_text(repo, tip0["sha"]))
        except rules.RulesError:
            return 0
        branches = {default} | {b for r in rule_list for b in (r.branches or ()) if not any(c in b for c in "*?[{")}
        gh = self.github_for(github)
        for rule in rule_list:
            if rules.ref_matches(rule, "branch", default, default):
                self._record_failing_since(repo, github, gh, rule.workflow, default)
        missed = 0
        for branch in sorted(branches):
            tip = tip0 if branch == default else self.forgejo.branch(repo, branch)
            if not tip:
                continue
            probe = Route(repo, github, "", "branch", branch, tip["sha"], "backstop")
            try:
                mirrored = self._mirror_has(gh, probe)
            except urllib.error.HTTPError as e:
                if e.code != 404:
                    raise
                mirrored = False
            # A mirror that stays behind for two passes raises CIRouteMirrorBehind.
            self.metrics.set("ci_route_mirror_behind", 0 if mirrored else 1, repo=repo, branch=branch)
            if not mirrored:
                continue
            for rule in rule_list:
                if not rules.ref_matches(rule, "branch", branch, default):
                    continue
                if self._backstop_missed(repo, github, gh, rule, branch, tip):
                    missed += 1
        return missed

    def _branch_runs(self, gh, github, workflow, branch):
        """The last 10 runs of a workflow on a branch, or None when GitHub has no such workflow."""
        try:
            return (gh.get(f"/repos/{github}/actions/workflows/{workflow}/runs?branch={urllib.parse.quote(branch)}&per_page=10") or {}).get("workflow_runs")
        except urllib.error.HTTPError as e:
            if e.code != 404:
                raise
            return None

    def _record_failing_since(self, repo, github, gh, workflow, branch):
        """When the current streak of failed runs on the default branch began, 0 when the
        newest finished run passed. A red master build stops that app's deploys, and the
        first-failure Slack post is easy to miss (AppBuildRedOnMaster)."""
        since = 0
        runs = self._branch_runs(gh, github, workflow, branch) or []
        for run in sorted(runs, key=lambda r: r.get("created_at", ""), reverse=True):
            if run.get("status") != "completed" or run.get("conclusion") not in FAILED | {"success"}:
                continue  # running, cancelled or skipped: says nothing about master
            if run["conclusion"] == "success":
                break
            since = int(datetime.datetime.strptime(run["created_at"], "%Y-%m-%dT%H:%M:%SZ")
                        .replace(tzinfo=datetime.timezone.utc).timestamp())
        labels = tuple(sorted({"repo": repo, "github": github, "workflow": workflow}.items()))
        self.failing_since[labels] = since

    def _seen(self, repo, branch, sha, workflow):
        """True when this service already decided this branch tip for this
        workflow: a route took it and did not fail, or the rules skipped its
        push. After a failed route (an error, or a mirror that did not catch
        up) the tip is not taken as decided, so the changes since the last
        run decide."""
        with self.lock:
            mine = [r for r in self.routes.values()
                    if r.repo == repo and r.workflow == workflow and r.kind == "branch" and r.ref == branch]
            if any(sha in r.shas and r.state != "failed" for r in mine):
                return True
            if mine and mine[-1].state == "failed":
                return False
            ref = "refs/heads/" + branch
            return any(p["repo"] == repo and p.get("after") == sha and p.get("ref") == ref
                       and any(d["workflow"] == workflow and not d["start"] for d in p["decisions"])
                       for p in self.pushes)

    def _backstop_missed(self, repo, github, gh, rule, branch, tip):
        key = (github.lower(), rule.workflow, branch, "hosted-only" if rule.hosted_only else "")
        with self.lock:
            if key in self.active:
                return False
        if self._seen(repo, branch, tip["sha"], rule.workflow):
            return False
        runs = self._branch_runs(gh, github, rule.workflow, branch)
        if runs is None:
            log("backstop-no-workflow", repo=repo, github=github, workflow=rule.workflow)
            return False
        if any(r.get("status") in ci_route.ACTIVE for r in runs):
            # After a restart this is how an unfinished homelab run is found.
            self.watch_homelab(github)
        if any(r.get("head_sha") == tip["sha"] for r in runs):
            return False
        last = max(runs, key=lambda r: r.get("created_at", ""))["head_sha"] if runs else None
        if last is None and (rule.paths or rule.paths_ignore):
            # Never built and path rules: nothing says this tip changed a path.
            return False
        cmp = None if last is None else self.forgejo.compare(repo, last, tip["sha"])
        if cmp is not None:
            files, commits = cmp
            built = [c for c in commits if not rules.skip_ci(c[0])]
            if commits and not built:
                return False
            # A commit marked [skip ci] was left unbuilt on purpose: only the
            # files of the other commits count, when Forgejo lists them.
            if built and all(c[1] is not None for c in built):
                files = sorted({f for c in built for f in c[1]})
            if not rules.paths_match(rule, files):
                return False
        log("backstop-missed", repo=repo, github=github, workflow=rule.workflow, branch=branch, sha=tip["sha"],
            last_built=last, dry_run=self.cfg.dry_run)
        self.metrics.inc("ci_route_backstop_missed_total")
        self.enqueue(Route(repo, github, rule.workflow, "branch", branch, tip["sha"], "backstop",
                           hosted_only=rule.hosted_only))
        return True

    def backstop_loop(self):
        self.sleep(60)
        while True:
            try:
                self.backstop_once()
            except Exception as e:  # noqa: BLE001
                log("backstop-crashed", error=f"{type(e).__name__}: {e}")
            self.sleep(self.cfg.backstop_every)


def make_handler(svc):
    class Handler(http.server.BaseHTTPRequestHandler):
        server_version = "ci-route"

        def log_message(self, fmt, *args):  # one JSON line per request instead
            pass

        def reply(self, code, obj, ctype="application/json"):
            body = obj.encode() if isinstance(obj, str) else json.dumps(obj, default=str).encode()
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def body(self, limit=5 << 20):
            n = int(self.headers.get("Content-Length") or 0)
            if n > limit:
                raise ValueError("body too large")
            return self.rfile.read(n)

        def do_GET(self):
            url = urllib.parse.urlsplit(self.path)
            q = dict(urllib.parse.parse_qsl(url.query))
            if url.path == "/healthz":
                return self.reply(200, {"ok": True, "dry_run": svc.cfg.dry_run})
            if url.path == "/metrics":
                return self.reply(200, svc.metrics.render(), "text/plain; version=0.0.4")
            if url.path == "/routes":
                if len(q.get("sha", "")) < 7 or "/" not in q.get("repo", ""):
                    return self.reply(400, {"error": "need repo=owner/name and sha (7+ characters)"})
                return self.reply(200, svc.find(q["repo"], q["sha"]))
            return self.reply(404, {"error": "not found"})

        def do_POST(self):
            url = urllib.parse.urlsplit(self.path)
            try:
                raw = self.body()
            except ValueError as e:
                return self.reply(413, {"error": str(e)})
            if url.path == "/hooks/forgejo":
                return self.hook(raw)
            if url.path == "/route":
                return self.api_route(raw)
            return self.reply(404, {"error": "not found"})

        def hook(self, raw):
            event = self.headers.get("X-Forgejo-Event") or self.headers.get("X-Gitea-Event") or ""
            sig = self.headers.get("X-Forgejo-Signature") or self.headers.get("X-Gitea-Signature")
            if not rules.signature_ok(svc.cfg.webhook_secret, raw, sig):
                svc.metrics.inc("ci_route_webhooks_total", result="bad-signature")
                log("webhook-refused", reason="bad signature", forgejo_event=event)
                return self.reply(401, {"error": "bad signature"})
            if event != "push":
                svc.metrics.inc("ci_route_webhooks_total", result="other-event")
                return self.reply(202, {"ignored": event})
            try:
                payload = json.loads(raw)
            except ValueError:
                svc.metrics.inc("ci_route_webhooks_total", result="bad-json")
                return self.reply(400, {"error": "not JSON"})
            delivery = self.headers.get("X-Forgejo-Delivery") or ""
            svc.metrics.inc("ci_route_webhooks_total", result="accepted")
            # Forgejo gives up after 30 s and a route can take minutes: answer now.
            svc.spawn(lambda: safe(svc.handle_push, payload, delivery))
            return self.reply(202, {"accepted": delivery})

        def api_route(self, raw):
            auth = self.headers.get("Authorization") or ""
            if not svc.cfg.api_token or not hmac.compare_digest(auth.encode(), f"Bearer {svc.cfg.api_token}".encode()):
                return self.reply(401, {"error": "bad token"})
            try:
                req = json.loads(raw)
                repo, workflow, ref = req["repo"], req["workflow"], req.get("ref") or "master"
                force = req.get("force") or None
            except (ValueError, KeyError, TypeError):
                return self.reply(400, {"error": "need JSON {repo, workflow, ref, force}"})
            if force not in (None, "homelab", "hosted", "hosted-only"):
                return self.reply(400, {"error": f"unknown force {force!r}"})
            if not rules.WORKFLOW_NAME.match(workflow):
                return self.reply(400, {"error": "workflow must be a workflow file name"})
            route = svc.route_now(repo, workflow, ref, force)
            return self.reply(200, route.view())

    return Handler


def safe(fn, *args):
    try:
        fn(*args)
    except Exception as e:  # noqa: BLE001
        log("handler-error", error=f"{type(e).__name__}: {e}", trace=traceback.format_exc()[-800:])


def main():
    cfg = Config()
    if not cfg.webhook_secret:
        sys.exit("WEBHOOK_SECRET is not set")
    svc = Service(cfg, Forgejo(cfg.forgejo_url, cfg.forgejo_token))
    svc.listed()
    log("start", dry_run=cfg.dry_run, owners=sorted(cfg.github_tokens), fallback=bool(cfg.github_fallback))
    threading.Thread(target=svc.backstop_loop, daemon=True).start()
    threading.Thread(target=svc.homelab_loop, daemon=True).start()
    server =http.server.ThreadingHTTPServer(("", cfg.port), make_handler(svc))
    server.daemon_threads = True
    server.serve_forever()


if __name__ == "__main__":
    main()
