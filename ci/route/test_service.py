"""Tests for the ci-route service against fake Forgejo and GitHub APIs.

Run: python3 -m unittest discover -s ci/route
"""

import hashlib
import hmac
import http.server
import json
import os
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from urllib.parse import parse_qs, urlsplit

import service

A, B, C, D = ("a" * 40, "b" * 40, "c" * 40, "d" * 40)
ZERO = "0" * 40


def http_error(code):
    return urllib.error.HTTPError("https://api.github.com/x", code, "x", {}, None)


class FakeForgejo:
    def __init__(self):
        self.mirror_map = {"viktor/jobs": "ViktorBarzin/jobs", "emo/jobs": "emo/jobs", "viktor/tv": "ViktorBarzin/tv"}
        self.mirror_error = ""
        self.rules = {}  # repo -> .ci-route.yml text
        self.files = {}  # (repo, base, head) -> files
        self.messages = {}
        self.commits = {}  # (repo, base, head) -> [(message, files)]
        self.tips = {}  # (repo, branch) -> (sha, message)
        self.tags = {}

    def repo(self, full):
        return {"full_name": full, "default_branch": "master", "archived": False}

    def mirrors(self, full):
        gh = self.mirror_map.get(full)
        return [{"remote_address": f"https://github.com/{gh}.git", "last_error": self.mirror_error}] if gh else []

    def rules_text(self, full, ref):
        return self.rules.get(full)

    def compare(self, full, base, head):
        files = self.files.get((full, base, head))
        if files is None:
            return None
        commits = self.commits.get((full, base, head)) or [(m, None) for m in self.messages.get((full, base, head), ["change"])]
        return files, commits

    def branch(self, full, name):
        t = self.tips.get((full, name))
        return t and {"sha": t[0], "message": t[1]}

    def tag_commit(self, full, name):
        return self.tags.get((full, name))


class FakeGitHub:
    """GitHub as ci_route and the service read it. `mirror` says what GitHub's
    refs contain: a list of answers per ref, the last one repeating."""

    def __init__(self, private=(), minutes=0):
        self.private = set(private)
        self.minutes = minutes
        self.mirror = {}  # ref -> [compare status | 404, ...]
        self.mirror_sha = {}  # sha -> [compare status | 404 | "oserror", ...], before the per-ref answers
        self.tip = {}  # ref -> sha GitHub's ref points at
        self.runs = []  # dicts: head_sha, head_branch, status, created_at, workflow
        self.jobs = {}  # run id -> [job dicts: id, name, status, labels]
        self.dispatched = []
        self.expires_at = None
        self.missing_workflows = set()

    def get(self, path):
        u = urlsplit(path)
        q = parse_qs(u.query)
        parts = u.path.split("/")
        if u.path.startswith("/users/") and "billing" in u.path:
            return {"usageItems": [{"sku": "Actions Linux", "quantity": self.minutes, "unitType": "Minutes",
                                    "repositoryName": n.split("/")[1]} for n in sorted(self.private)[:1]]}
        if u.path.startswith("/orgs/") and "billing" in u.path:
            return {"usageItems": []}
        if u.path == "/user/repos" or u.path.startswith("/orgs/"):
            return [{"name": n.split("/")[1], "private": True} for n in self.private] if q["page"] == ["1"] else []
        if len(parts) == 4:  # /repos/o/n
            return {"private": f"{parts[2]}/{parts[3]}" in self.private}
        if parts[4] == "compare":
            sha, ref = u.path.split("/compare/", 1)[1].split("...", 1)
            answers = self.mirror_sha.get(sha) or self.mirror.get(ref, ["identical"])
            a = answers.pop(0) if len(answers) > 1 else answers[0]
            if a == 404:
                raise http_error(404)
            if a == "oserror":
                raise urllib.error.URLError("connection reset")
            return {"status": a}
        if parts[4] == "commits":
            ref = parts[5]
            if ref not in self.tip:
                return None
            return {"sha": self.tip[ref]}
        if parts[4] == "actions" and parts[5] == "runs" and "head_sha" in q:
            return {"workflow_runs": [r for r in self.runs if r["head_sha"] == q["head_sha"][0]]}
        if parts[4] == "actions" and parts[5] == "runs" and len(parts) == 6:
            return {"workflow_runs": list(self.runs)}
        if parts[4] == "actions" and parts[5] == "runs" and parts[7] == "jobs":
            return {"jobs": self.jobs.get(int(parts[6]), [])}
        if parts[4] == "actions" and parts[7] == "runs":
            wf = parts[6]
            if wf in self.missing_workflows:
                raise http_error(404)
            runs = [r for r in self.runs if r.get("workflow", "build.yml") == wf]
            if "head_sha" in q:
                runs = [r for r in runs if r["head_sha"] == q["head_sha"][0]]
            if "branch" in q:
                runs = [r for r in runs if r["head_branch"] == q["branch"][0]]
            return {"workflow_runs": runs}
        raise AssertionError(f"unexpected GET {path}")

    def post(self, path, body):
        assert path.endswith("/dispatches"), path
        self.dispatched.append((path.split("/")[2] + "/" + path.split("/")[3], path.split("/")[6], body["ref"],
                                body["inputs"]["runner"]))


def cfg(**kw):
    c = service.Config({"DRY_RUN": "0", "WEBHOOK_SECRET": "s3cret", "API_TOKEN": "tok",
                        "GITHUB_TOKEN_VIKTORBARZIN": "t1", "GITHUB_TOKEN_EMO": "t2"})
    c.mirror_wait, c.mirror_poll = 60, 5
    for k, v in kw.items():
        setattr(c, k, v)
    return c


def push(repo="viktor/jobs", ref="refs/heads/master", before=A, after=B, message="Change", total=1):
    return {"ref": ref, "before": before, "after": after, "total_commits": total,
            "head_commit": {"id": after, "message": message},
            "repository": {"full_name": repo, "default_branch": "master"}}


class Harness(unittest.TestCase):
    listed = "viktor/jobs\nemo/jobs\nviktor/tv\n"

    def setUp(self):
        self.tmp = tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False)
        self.tmp.write(self.listed)
        self.tmp.close()
        self.addCleanup(os.unlink, self.tmp.name)
        self.fj = FakeForgejo()
        self.gh = FakeGitHub()
        self.slacked, self.runners, self.queue = [], [], []
        self.now = [1000.0]

    def make(self, dry_run=False, run_now=True):
        def sleep(s):
            self.now[0] += s

        spawn = (lambda fn: fn()) if run_now else self.queue.append
        return service.Service(cfg(dry_run=dry_run, opt_in_file=self.tmp.name), self.fj,
                               github_factory=lambda token: self.gh, spawn=spawn, sleep=sleep,
                               clock=lambda: self.now[0], slack=self.slacked.append,
                               start_runner=self.runners.append, watch=lambda *a: False)


class AlertCounters(Harness):
    def test_the_counters_alerts_watch_exist_at_zero_from_the_start(self):
        out = self.make().metrics.render()
        for line in ('ci_route_routes_total{result="failed"} 0', "ci_route_backstop_missed_total 0",
                     "ci_route_mirror_timeouts_total 0"):
            self.assertIn(line, out)


class OptInAndMapping(Harness):
    def test_an_unlisted_repo_builds_nothing(self):
        svc = self.make()
        rec = svc.handle_push(push(repo="viktor/other"))
        self.assertEqual(rec["ignored"], "not-listed")
        self.assertEqual(self.gh.dispatched, [])

    def test_a_listed_repo_builds_build_yml_on_its_github_mirror(self):
        svc = self.make()
        svc.handle_push(push())
        self.assertEqual(self.gh.dispatched, [("ViktorBarzin/jobs", "build.yml", "master", "ubuntu-latest")])

    def test_a_fork_with_the_same_name_builds_its_own_mirror(self):
        svc = self.make()
        svc.handle_push(push(repo="emo/jobs"))
        self.assertEqual(self.gh.dispatched, [("emo/jobs", "build.yml", "master", "ubuntu-latest")])

    def test_a_repo_with_no_github_mirror_builds_nothing(self):
        self.fj.mirror_map.pop("viktor/jobs")
        svc = self.make()
        self.assertEqual(svc.handle_push(push())["ignored"], "no-github-mirror")
        self.assertEqual(self.gh.dispatched, [])

    def test_skip_ci_and_deletes_build_nothing(self):
        svc = self.make()
        svc.handle_push(push(message="docs [skip ci]"))
        svc.handle_push(push(after=ZERO))
        self.assertEqual(self.gh.dispatched, [])


class PathRules(Harness):
    def setUp(self):
        super().setUp()
        self.fj.rules["viktor/tv"] = "workflows:\n  android.yml:\n    paths: [android/**]\n    hosted-only: true\n"

    def test_a_push_that_touches_no_listed_path_builds_nothing(self):
        self.fj.files[("viktor/tv", A, B)] = ["server/main.py"]
        rec = self.make().handle_push(push(repo="viktor/tv"))
        self.assertEqual(rec["decisions"], [{"workflow": "android.yml", "start": False, "reason": "paths"}])
        self.assertEqual(self.gh.dispatched, [])

    def test_a_push_that_touches_a_listed_path_builds(self):
        self.fj.files[("viktor/tv", A, B)] = ["android/app.kt"]
        self.make().handle_push(push(repo="viktor/tv"))
        self.assertEqual(self.gh.dispatched, [("ViktorBarzin/tv", "android.yml", "master", "ubuntu-latest")])

    def test_unknown_changed_files_build(self):
        # A new branch has no `before`; Forgejo's compare would fail too.
        self.make().handle_push(push(repo="viktor/tv", before=ZERO))
        self.assertEqual(len(self.gh.dispatched), 1)

    def test_a_long_push_builds(self):
        self.fj.files[("viktor/tv", A, B)] = ["server/main.py"]
        self.make().handle_push(push(repo="viktor/tv", total=16))
        self.assertEqual(len(self.gh.dispatched), 1)

    def test_a_broken_rules_file_builds_nothing_and_says_so(self):
        self.fj.rules["viktor/tv"] = "workflows: [oops]"
        rec = self.make().handle_push(push(repo="viktor/tv"))
        self.assertEqual(rec["ignored"], "rules-error")
        self.assertEqual(self.gh.dispatched, [])
        self.assertIn("not valid", self.slacked[0])

    def test_a_tag_rule_builds_the_tag_commit(self):
        self.fj.rules["viktor/jobs"] = "workflows:\n  release.yml:\n    branches: []\n    tags: [v*]\n"
        self.fj.tags[("viktor/jobs", "v1.0")] = C
        self.gh.tip["v1.0"] = C
        self.make().handle_push(push(ref="refs/tags/v1.0", before=ZERO, after=D))
        self.assertEqual(self.gh.dispatched, [("ViktorBarzin/jobs", "release.yml", "v1.0", "ubuntu-latest")])


class MirrorWait(Harness):
    def test_it_waits_until_githubs_ref_contains_the_commit(self):
        self.gh.mirror["master"] = [404, "behind", "ahead"]
        svc = self.make()
        svc.handle_push(push())
        self.assertEqual(len(self.gh.dispatched), 1)
        self.assertEqual(self.now[0], 1010.0)  # two 5 s polls

    def test_a_tip_already_past_the_commit_counts(self):
        # Ancestry, not equality: a newer push already on GitHub contains it.
        self.gh.mirror["master"] = ["ahead"]
        self.make().handle_push(push())
        self.assertEqual(len(self.gh.dispatched), 1)

    def test_after_the_cap_it_posts_the_mirror_error_and_never_dispatches(self):
        self.gh.mirror["master"] = ["behind"]
        self.fj.mirror_error = "remote: Permission denied"
        svc = self.make()
        svc.handle_push(push())
        self.assertEqual(self.gh.dispatched, [])
        route = list(svc.routes.values())[0]
        self.assertEqual((route.state, route.result), ("failed", "mirror-timeout"))
        self.assertIn("Permission denied", self.slacked[0])
        self.assertIn('ci_route_mirror_timeouts_total 1', svc.metrics.render())


class Coalescing(Harness):
    def test_pushes_while_a_route_waits_join_it(self):
        svc = self.make(run_now=False)
        svc.handle_push(push(after=B))
        svc.handle_push(push(before=B, after=C))
        self.assertEqual(len(self.queue), 1)
        self.queue.pop()()
        self.assertEqual(len(self.gh.dispatched), 1)
        route = list(svc.routes.values())[0]
        self.assertEqual((route.sha, route.shas), (C, [B, C]))


class JoinDuringTheLastCheck(Harness):
    def test_a_push_that_joins_while_the_mirror_is_checked_is_checked_too(self):
        svc = self.make(run_now=False)
        svc.handle_push(push(after=B))
        asked, real_get = [], self.gh.get

        def get(path):
            if "/compare/" in path:
                asked.append(path.split("/compare/")[1].split("...")[0])
                if len(asked) == 1:
                    svc.handle_push(push(before=B, after=C))  # arrives mid-check, joins
            return real_get(path)

        self.gh.get = get
        self.queue.pop()()
        self.assertEqual(asked, [B, C])
        self.assertEqual(len(self.gh.dispatched), 1)


class ReviewFindings(Harness):
    def test_a_joined_older_push_does_not_let_the_newer_one_skip_the_wait(self):
        # B (child of A) is read first, then A joins: GitHub has A but not B yet.
        svc = self.make(run_now=False)
        svc.handle_push(push(before=A, after=C))  # C is the newer push
        svc.handle_push(push(before=D, after=B))  # B is older and joins second
        self.gh.mirror_sha = {C: ["behind", "behind", "ahead"], B: ["identical"]}
        self.queue.pop()()
        self.assertEqual(len(self.gh.dispatched), 1)
        self.assertEqual(self.now[0], 1010.0)  # waited two polls for C

    def test_a_tag_push_of_the_tip_does_not_hide_a_lost_branch_push(self):
        with open(self.tmp.name, "w") as f:
            f.write("viktor/jobs\n")
        self.fj.tips[("viktor/jobs", "master")] = (C, "Change")
        self.fj.files[("viktor/jobs", B, C)] = ["src/a.py"]
        self.gh.runs = [{"head_sha": B, "head_branch": "master", "status": "completed", "created_at": "2026-12-28T10:00:00Z"}]
        svc = self.make()
        svc.handle_push(push(ref="refs/tags/v1", before=ZERO, after=C))  # build.yml: skip (tag)
        self.assertEqual(svc.backstop_once(), 1)

    def test_a_failed_route_is_retried_even_when_a_later_push_was_skipped(self):
        with open(self.tmp.name, "w") as f:
            f.write("viktor/jobs\n")
        self.fj.rules["viktor/jobs"] = "workflows:\n  build.yml:\n    paths: [src/**]\n"
        self.gh.runs = [{"head_sha": A, "head_branch": "master", "status": "completed", "created_at": "2026-12-28T10:00:00Z"}]
        self.fj.files[("viktor/jobs", A, B)] = ["src/a.py"]
        self.fj.files[("viktor/jobs", B, C)] = ["README"]
        self.fj.files[("viktor/jobs", A, C)] = ["src/a.py", "README"]
        self.gh.mirror["master"] = ["behind"]
        svc = self.make()
        svc.handle_push(push(before=A, after=B))  # route times out on the mirror
        svc.handle_push(push(before=B, after=C))  # docs only: skipped by the rules
        self.gh.mirror["master"] = ["ahead"]
        self.fj.tips[("viktor/jobs", "master")] = (C, "Docs")
        self.assertEqual(svc.backstop_once(), 1)
        self.assertEqual(len(self.gh.dispatched), 1)

    def test_a_push_never_joins_a_queued_api_route(self):
        svc = self.make(run_now=False)
        api = svc.enqueue(service.Route("viktorbarzin/jobs", "ViktorBarzin/jobs", "build.yml", "branch", "master", "", "api"))
        svc.handle_push(push())
        self.assertEqual(len(self.queue), 2)
        self.assertEqual(api.shas, [])

    def test_a_push_that_cannot_be_read_is_alerted_and_posted(self):
        def broken(*a):
            raise urllib.error.URLError("forgejo down")

        self.fj.rules_text = broken
        svc = self.make()
        self.assertIsNone(svc.handle_push(push()))
        self.assertIn('ci_route_routes_total{result="failed"} 1', svc.metrics.render())
        self.assertIn("could not read the push", self.slacked[0])

    def test_a_workflow_that_never_ran_builds_unless_path_rules_apply(self):
        with open(self.tmp.name, "w") as f:
            f.write("viktor/jobs\n")
        self.fj.tips[("viktor/jobs", "master")] = (C, "First")
        self.gh.runs = []
        self.assertEqual(self.make().backstop_once(), 1)
        self.fj.rules["viktor/jobs"] = "workflows:\n  build.yml:\n    paths: [src/**]\n"
        self.assertEqual(self.make().backstop_once(), 0)

    def test_a_network_error_during_the_mirror_wait_is_retried(self):
        self.gh.mirror_sha = {B: ["oserror", "ahead"]}
        self.make().handle_push(push())
        self.assertEqual(len(self.gh.dispatched), 1)


class Routing(Harness):
    def test_a_private_repo_at_the_gate_goes_to_the_homelab_runner(self):
        self.gh.private, self.gh.minutes = {"ViktorBarzin/jobs"}, 1960
        self.make().handle_push(push())
        self.assertEqual(self.gh.dispatched, [("ViktorBarzin/jobs", "build.yml", "master", "homelab")])
        self.assertEqual(self.runners, ["ViktorBarzin/jobs"])

    def test_a_run_already_building_the_tip_is_not_dispatched_again(self):
        self.gh.tip["master"] = B
        self.gh.runs = [{"head_sha": B, "head_branch": "master", "status": "in_progress", "id": 7}]
        svc = self.make()
        svc.handle_push(push())
        self.assertEqual(self.gh.dispatched, [])
        self.assertEqual(list(svc.routes.values())[0].result, "already-building")

    def test_a_dry_run_says_what_it_would_do_and_dispatches_nothing(self):
        self.gh.private, self.gh.minutes = {"ViktorBarzin/jobs"}, 1960
        self.gh.tip["master"] = B
        svc = self.make(dry_run=True)
        svc.handle_push(push())
        self.assertEqual((self.gh.dispatched, self.runners), ([], []))
        self.assertEqual(list(svc.routes.values())[0].result, "would-homelab")

    def test_a_failed_route_alerts(self):
        def boom(*a):
            raise http_error(500)

        self.gh.post = boom
        svc = self.make()
        svc.handle_push(push())
        self.assertEqual(list(svc.routes.values())[0].result, "failed")
        self.assertIn("FAILED", self.slacked[0])
        self.assertIn('ci_route_routes_total{result="failed"} 1', svc.metrics.render())


class LateHomelabJob(Harness):
    """GitHub can create a run's homelab job after the gha-runner pipeline
    started for it has found nothing and exited: cloud build.yml's job came
    31 minutes after its run on 2026-12-29 and waited with no runner."""

    def setUp(self):
        super().setUp()
        with open(self.tmp.name, "w") as f:
            f.write("viktor/jobs\n")
        self.gh.private, self.gh.minutes = {"ViktorBarzin/jobs"}, 1960
        self.running = set()  # GitHub repos with a gha-runner pipeline that has not finished

    def make(self, **kw):
        svc = super().make(**kw)

        def start(repo):
            self.runners.append(repo)
            self.running.add(repo)

        svc.start_runner = start
        svc.runner_active = lambda repo: repo in self.running
        return svc

    def queued_run(self, jobs=()):
        self.gh.runs = [{"id": 7, "head_sha": B, "head_branch": "master", "status": "queued",
                         "created_at": "2026-12-29T07:39:44Z"}]
        self.gh.jobs[7] = [{"id": 70 + i, "name": name, "status": "queued", "labels": ["homelab"]}
                           for i, name in enumerate(jobs)]

    def test_a_homelab_job_that_appears_after_the_runner_left_gets_a_runner(self):
        svc = self.make()
        svc.handle_push(push())
        self.assertEqual(self.runners, ["ViktorBarzin/jobs"])
        self.queued_run()  # GitHub lists the run, with no job yet
        self.running.clear()  # the pipeline found no job and exited
        svc.sweep_homelab()
        self.assertEqual(len(self.runners), 1)
        self.queued_run(["build"])  # the job appears
        svc.sweep_homelab()
        self.assertEqual(self.runners, ["ViktorBarzin/jobs"] * 2)
        svc.sweep_homelab()  # that pipeline is pending: no second one
        self.assertEqual(len(self.runners), 2)

    def test_after_a_restart_the_backstop_pass_finds_the_waiting_job(self):
        self.fj.tips[("viktor/jobs", "master")] = (B, "Change")
        self.queued_run(["build"])
        svc = self.make()  # a new process: no route in memory
        self.assertEqual(svc.backstop_once(), 0)  # the tip has a run
        svc.sweep_homelab()
        self.assertEqual(self.runners, ["ViktorBarzin/jobs"])

    def test_a_job_no_runner_takes_gets_three_pipelines_then_one_slack_message(self):
        svc = self.make()
        svc.handle_push(push())
        self.queued_run(["build"])
        for _ in range(5):
            self.running.clear()
            svc.sweep_homelab()
        self.assertEqual(len(self.runners), 1 + service.RUNNER_STARTS_PER_JOB)
        self.assertEqual(len(self.slacked), 1)
        self.assertIn("still waits", self.slacked[0])

    def test_a_repo_with_no_unfinished_run_stops_being_watched(self):
        svc = self.make()
        svc.handle_push(push())
        self.gh.runs = [{"id": 7, "head_sha": B, "head_branch": "master", "status": "completed"}]
        self.now[0] += service.HOMELAB_LIST_GRACE + 1
        svc.sweep_homelab()
        self.assertEqual(svc.homelab, {})


class Backstop(Harness):
    def setUp(self):
        super().setUp()
        self.fj.tips[("viktor/jobs", "master")] = (C, "Change")
        self.gh.runs = [{"head_sha": B, "head_branch": "master", "status": "completed", "created_at": "2026-12-28T10:00:00Z"}]

    def only_jobs(self):
        with open(self.tmp.name, "w") as f:
            f.write("viktor/jobs\n")

    def test_a_tip_with_no_run_and_a_relevant_change_is_built_and_counted(self):
        self.only_jobs()
        self.fj.files[("viktor/jobs", B, C)] = ["src/a.py"]
        svc = self.make()
        self.assertEqual(svc.backstop_once(), 1)
        self.assertEqual(self.gh.dispatched, [("ViktorBarzin/jobs", "build.yml", "master", "ubuntu-latest")])
        self.assertIn('ci_route_backstop_missed_total 1', svc.metrics.render())

    def test_a_tip_that_has_a_run_is_left_alone(self):
        self.only_jobs()
        self.gh.runs.append({"head_sha": C, "head_branch": "master", "status": "queued", "created_at": "2026-12-28T11:00:00Z"})
        self.assertEqual(self.make().backstop_once(), 0)

    def test_a_change_the_path_rules_skip_is_left_alone(self):
        self.only_jobs()
        self.fj.rules["viktor/jobs"] = "workflows:\n  build.yml:\n    paths-ignore: [docs/**]\n"
        self.fj.files[("viktor/jobs", B, C)] = ["docs/a.md"]
        self.assertEqual(self.make().backstop_once(), 0)

    def test_a_tip_the_service_already_decided_is_left_alone(self):
        self.only_jobs()
        self.fj.rules["viktor/jobs"] = "workflows:\n  build.yml:\n    paths: [src/**]\n"
        self.fj.files[("viktor/jobs", B, C)] = ["README"]
        svc = self.make()
        svc.handle_push(push(before=B, after=C))
        self.fj.files[("viktor/jobs", B, C)] = ["src/a.py"]  # would build if not decided
        self.assertEqual(svc.backstop_once(), 0)

    def test_a_tip_not_on_github_yet_is_not_built_and_shows_as_behind(self):
        self.only_jobs()
        self.fj.files[("viktor/jobs", B, C)] = ["src/a.py"]
        self.gh.mirror["master"] = ["behind"]
        svc = self.make()
        self.assertEqual(svc.backstop_once(), 0)
        self.assertIn('ci_route_mirror_behind{branch="master",repo="viktor/jobs"} 1', svc.metrics.render())

    def test_a_skip_ci_tip_still_builds_an_unbuilt_change_under_it(self):
        self.only_jobs()
        self.fj.tips[("viktor/jobs", "master")] = (C, "Add a file [skip ci]")
        self.fj.files[("viktor/jobs", B, C)] = ["src/a.py"]
        self.fj.messages[("viktor/jobs", B, C)] = ["Real change", "Add a file [skip ci]"]
        self.assertEqual(self.make().backstop_once(), 1)

    def test_files_of_a_commit_marked_skip_ci_do_not_count(self):
        # offline-reader 080df589 changed build-capture.yml with [ci skip] on
        # purpose; the docs commit after it must not build it.
        self.only_jobs()
        self.fj.rules["viktor/jobs"] = "workflows:\n  build.yml:\n    paths: [src/**]\n"
        self.fj.files[("viktor/jobs", B, C)] = ["src/a.py", "README.md"]
        self.fj.commits[("viktor/jobs", B, C)] = [("Docs", ["README.md"]), ("Build tweak [ci skip]", ["src/a.py"])]
        svc = self.make()
        self.assertEqual(svc.backstop_once(), 0)
        self.assertNotIn("ci_route_backstop_errors_total", svc.metrics.render())
        # Without the skip-ci commit's exclusion, the same range builds.
        self.fj.commits[("viktor/jobs", B, C)] = [("Docs", ["README.md"]), ("Build tweak", ["src/a.py"])]
        self.assertEqual(self.make().backstop_once(), 1)

    def test_a_workflow_github_does_not_have_is_skipped_not_an_error(self):
        self.only_jobs()
        self.gh.missing_workflows = {"build.yml"}
        svc = self.make()
        self.assertEqual(svc.backstop_once(), 0)
        self.assertNotIn("ci_route_backstop_errors_total", svc.metrics.render())

    def test_only_skip_ci_commits_since_the_last_build_are_left_alone(self):
        self.only_jobs()
        self.fj.files[("viktor/jobs", B, C)] = ["src/a.py"]
        self.fj.messages[("viktor/jobs", B, C)] = ["bump [skip ci]"]
        self.assertEqual(self.make().backstop_once(), 0)



class RedMaster(Harness):
    """A master build that has failed for a day stops that app's deploys with
    no one looking: five apps sat red for days after the @viktorbarzin/auth v2
    update (2026-12-29). The backstop pass exports when the current streak of
    failed master runs began, and AppBuildRedOnMaster fires after a day."""

    def setUp(self):
        super().setUp()
        with open(self.tmp.name, "w") as f:
            f.write("viktor/jobs\n")
        self.fj.tips[("viktor/jobs", "master")] = (C, "Change")

    def runs(self, *runs):
        self.gh.runs = [{"head_sha": sha, "head_branch": "master", "status": "completed", "conclusion": c,
                         "created_at": at} for sha, c, at in runs]

    def gauge(self, svc):
        for line in svc.metrics.render().splitlines():
            if line.startswith("ci_route_default_branch_failing_since_seconds{"):
                return line
        return None

    def test_a_failing_streak_reports_when_it_began(self):
        self.runs((C, "failure", "2026-12-31T10:00:00Z"), (B, "failure", "2026-12-30T09:00:00Z"),
                  (A, "success", "2026-12-29T08:00:00Z"))
        svc = self.make()
        svc.backstop_once()
        self.assertEqual(self.gauge(svc), 'ci_route_default_branch_failing_since_seconds'
                         '{github="ViktorBarzin/jobs",repo="viktor/jobs",workflow="build.yml"} 1798621200')

    def test_a_green_newest_run_reports_zero(self):
        self.runs((C, "success", "2026-12-31T10:00:00Z"), (B, "failure", "2026-12-30T09:00:00Z"))
        svc = self.make()
        svc.backstop_once()
        self.assertTrue(self.gauge(svc).endswith(" 0"), self.gauge(svc))

    def test_cancelled_and_running_runs_do_not_end_or_start_a_streak(self):
        self.gh.runs = [{"head_sha": C, "head_branch": "master", "status": "in_progress", "conclusion": None,
                         "created_at": "2026-12-31T12:00:00Z"}]
        self.gh.runs += [{"head_sha": C, "head_branch": "master", "status": "completed", "conclusion": "cancelled",
                          "created_at": "2026-12-31T11:00:00Z"},
                         {"head_sha": B, "head_branch": "master", "status": "completed", "conclusion": "failure",
                          "created_at": "2026-12-30T09:00:00Z"}]
        svc = self.make()
        svc.backstop_once()
        self.assertTrue(self.gauge(svc).endswith(" 1798621200"), self.gauge(svc))

    def test_a_repo_taken_off_the_list_stops_reporting(self):
        self.runs((C, "failure", "2026-12-31T10:00:00Z"))
        svc = self.make()
        svc.backstop_once()
        self.assertIsNotNone(self.gauge(svc))
        with open(self.tmp.name, "w") as f:
            f.write("viktor/tv\n")
        os.utime(self.tmp.name, (self.now[0] + 100, self.now[0] + 100))
        svc.backstop_once()
        self.assertNotIn("viktor/jobs", self.gauge(svc) or "")


def sign(body):
    return hmac.new(b"s3cret", body, hashlib.sha256).hexdigest()


class HTTP(Harness):
    def setUp(self):
        super().setUp()
        self.svc = self.make()
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), service.make_handler(self.svc))
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.shutdown)
        self.base = f"http://127.0.0.1:{self.server.server_address[1]}"

    def post(self, path, body, headers):
        req = urllib.request.Request(self.base + path, data=body, method="POST", headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                return r.status, json.loads(r.read())
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read())

    def test_an_unsigned_or_wrongly_signed_hook_is_refused(self):
        body = json.dumps(push()).encode()
        self.assertEqual(self.post("/hooks/forgejo", body, {"X-Forgejo-Event": "push"})[0], 401)
        self.assertEqual(self.post("/hooks/forgejo", body, {"X-Forgejo-Event": "push",
                                                            "X-Forgejo-Signature": sign(b"other")})[0], 401)
        self.assertEqual(self.gh.dispatched, [])

    def test_a_signed_push_is_accepted_and_routed(self):
        body = json.dumps(push()).encode()
        code, _ = self.post("/hooks/forgejo", body, {"X-Forgejo-Event": "push", "X-Forgejo-Signature": sign(body),
                                                      "X-Forgejo-Delivery": "d1"})
        self.assertEqual(code, 202)
        self.assertEqual(len(self.gh.dispatched), 1)

    def test_route_needs_the_api_token_and_returns_the_result(self):
        body = json.dumps({"repo": "tv", "workflow": "android.yml", "ref": "master", "force": "hosted-only"}).encode()
        self.assertEqual(self.post("/route", body, {"Authorization": "Bearer nope"})[0], 401)
        self.gh.private, self.gh.minutes = {"ViktorBarzin/tv"}, 1990
        code, out = self.post("/route", body, {"Authorization": "Bearer tok"})
        self.assertEqual((code, out["result"]), (200, "not-routed"))
        self.assertEqual(self.gh.dispatched, [])

    def test_routes_reports_what_happened_to_a_commit(self):
        self.gh.runs = [{"id": 9, "head_sha": B, "head_branch": "master", "status": "queued", "html_url": "u"}]
        self.gh.tip["master"] = "f" * 40  # the run above is not at the tip, so it dispatches
        self.svc.handle_push(push())
        with urllib.request.urlopen(f"{self.base}/routes?repo=viktor/jobs&sha={B[:8]}", timeout=10) as r:
            out = json.loads(r.read())
        self.assertEqual((out["listed"], out["dry_run"]), (True, False))
        self.assertEqual(out["pushes"][0]["decisions"][0]["start"], True)
        self.assertEqual((out["routes"][0]["result"], out["routes"][0]["run"]["id"]), ("hosted", 9))


class RecordAfterRestart(Harness):
    def test_a_commit_this_process_never_saw_is_answered_from_githubs_runs(self):
        self.gh.runs = [{"id": 4, "head_sha": B, "head_branch": "master", "status": "completed", "conclusion": "success",
                         "event": "workflow_dispatch", "path": ".github/workflows/build.yml", "html_url": "u"},
                        {"id": 5, "head_sha": B, "head_branch": "master", "status": "completed", "conclusion": "success",
                         "event": "push", "path": ".github/workflows/other.yml"}]
        out = self.make().find("viktor/jobs", B)
        self.assertEqual([(r["workflow"], r["run"]["id"]) for r in out["routes"]], [("build.yml", 4)])


if __name__ == "__main__":
    unittest.main()
