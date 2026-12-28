"""Tests for ci_route against saved GitHub responses (fixtures/).

Run: python3 -m unittest discover -s ci/route
"""

import contextlib
import io
import json
import pathlib
import unittest
from unittest import mock
from urllib.parse import parse_qs, urlsplit

import ci_route

FIX = pathlib.Path(__file__).parent / "fixtures"


def load(name):
    return json.loads((FIX / name).read_text())


class FakeGitHub:
    """Answers the calls ci_route makes, from fixtures and per-test values."""

    def __init__(self, private=("wealth", "tv"), runs=None, jobs=None, annotations=None, tips=None, sha_runs=None):
        self.private = set(private)
        self.runs = runs or []
        self.tips = tips or {"master": "71d10b2eaade38ec6ffa56f742edf50240adaeda"}
        self.sha_runs = sha_runs or []
        self.jobs = jobs or {}
        self.annotations = annotations or {}
        self.dispatched = []
        self.dispatch_paths = []

    def get(self, path):
        if path.startswith("/users/ViktorBarzin/settings/billing/usage"):
            return load("billing-nov.json")
        if path.startswith("/orgs/immovika/settings/billing/usage"):
            return {"usageItems": [
                {"sku": "Actions Linux", "quantity": 43, "unitType": "Minutes", "repositoryName": "realestate-crawler"},
                {"sku": "Actions Linux", "quantity": 7, "unitType": "Minutes", "repositoryName": "public-thing"},
            ]}
        if path.startswith("/orgs/immovika/repos"):
            page = int(parse_qs(urlsplit(path).query)["page"][0])
            names = sorted(n.split("/")[1] for n in self.private if n.startswith("immovika/"))
            return [{"name": n, "private": True} for n in names] if page == 1 else []
        if path.startswith("/user/repos"):
            page = int(parse_qs(urlsplit(path).query)["page"][0])
            names = sorted(self.private)
            return [{"name": n, "private": True} for n in names] if page == 1 else []
        if path.startswith("/repos/") and path.count("/") == 3:
            owner, name = path.split("/")[2:4]
            full = name if owner == "ViktorBarzin" else f"{owner}/{name}"
            return {"name": name, "private": full in self.private}
        if "/commits/" in path:
            return {"sha": self.tips[path.split("/commits/")[1]]}
        if "/actions/workflows/" in path and "/runs?head_sha=" in path:
            sha = parse_qs(urlsplit(path).query)["head_sha"][0]
            return {"workflow_runs": [r for r in self.sha_runs if r["head_sha"] == sha]}
        if "/actions/workflows/" in path and path.endswith("/runs?event=workflow_dispatch&per_page=5"):
            return {"workflow_runs": self.runs}
        if "/actions/runs/" in path and path.endswith("/jobs"):
            return self.jobs[int(path.split("/")[-2])]
        if "/check-runs/" in path and path.endswith("/annotations"):
            return self.annotations.get(int(path.split("/")[-2]), [])
        raise AssertionError(f"unexpected GET {path}")

    def post(self, path, body):
        if path.endswith("/dispatches"):
            self.dispatch_paths.append(path)
            self.dispatched.append((path.split("/")[6], body["ref"], body["inputs"]["runner"]))
            return None
        raise AssertionError(f"unexpected POST {path}")


class PrivateMinutes(unittest.TestCase):
    def test_counts_only_private_repos(self):
        gh = FakeGitHub(private={"wealth"})
        used = ci_route.private_minutes(gh, year=2026, month=11)
        expected = sum(
            i["quantity"] for i in load("billing-nov.json")["usageItems"] if i["repositoryName"] == "wealth"
        )
        self.assertEqual(used, expected)
        self.assertGreater(used, 0)

    def test_a_repo_of_another_owner_counts_that_owners_minutes(self):
        # Each owner has its own 2,000 free minutes: immovika's crawler must not
        # be gated on ViktorBarzin's figure, nor ViktorBarzin's repos on immovika's.
        gh = FakeGitHub(private={"wealth", "immovika/realestate-crawler"})
        self.assertEqual(ci_route.private_minutes(gh, year=2026, month=12, owner="immovika"), 43)
        self.assertGreater(ci_route.private_minutes(gh, year=2026, month=11), 43)

    def test_macos_minutes_count_ten_times(self):
        item = {"sku": "Actions macOS", "quantity": 3, "unitType": "Minutes", "repositoryName": "x"}
        self.assertEqual(ci_route.weighted(item), 30)


class Refusal(unittest.TestCase):
    def test_the_30_october_refusal_is_a_refusal(self):
        jobs = load("jobs-refused.json")["jobs"]
        notes = load("annotations-refused.json")
        self.assertTrue(ci_route.refused(jobs, lambda job_id: notes))

    def test_a_job_that_ran_is_not_a_refusal(self):
        jobs = load("jobs-ok.json")["jobs"]
        self.assertFalse(ci_route.refused(jobs, lambda job_id: []))

    def test_a_queued_job_is_not_a_refusal(self):
        jobs = [{"id": 1, "status": "queued", "conclusion": None, "runner_name": None, "steps": []}]
        self.assertFalse(ci_route.refused(jobs, lambda job_id: []))

    def test_unreadable_annotations_of_a_stepless_failed_job_count_as_refused(self):
        # A fine-grained token has no Checks permission to read them.
        jobs = load("jobs-refused.json")["jobs"]
        self.assertTrue(ci_route.refused(jobs, lambda job_id: None))
        self.assertFalse(ci_route.refused(load("jobs-ok.json")["jobs"], lambda job_id: None))


class TokenExpiry(unittest.TestCase):
    def test_githubs_expiry_header_is_kept_as_a_timestamp(self):
        gh = ci_route.GitHub("t")
        gh._note_expiry("2027-03-01 10:00:00 UTC")
        self.assertEqual(gh.expires_at, 1803895200.0)
        gh._note_expiry("garbage")
        self.assertEqual(gh.expires_at, 1803895200.0)


class Route(unittest.TestCase):
    def setUp(self):
        self.started = []
        self.waits = []

    def route(self, gh, repo, minutes=0, refusal=False, force=None):
        return ci_route.route(
            gh,
            repo=repo,
            workflow="build.yml",
            ref="master",
            minutes_used=lambda: minutes,
            watch=lambda *a: refusal,
            start_runner=lambda r: self.started.append(r),
            force=force,
        )

    def test_a_public_repo_always_goes_to_github(self):
        gh = FakeGitHub(private=set())
        self.assertEqual(self.route(gh, "app-stack", minutes=5000), "hosted")
        self.assertEqual(gh.dispatched, [("build.yml", "master", "ubuntu-latest")])
        self.assertEqual(self.started, [])

    def test_a_private_repo_under_the_gate_goes_to_github(self):
        gh = FakeGitHub(private={"wealth"})
        self.assertEqual(self.route(gh, "wealth", minutes=1200), "hosted")
        self.assertEqual(gh.dispatched, [("build.yml", "master", "ubuntu-latest")])
        self.assertEqual(self.started, [])

    def test_a_private_repo_at_the_gate_builds_in_the_cluster(self):
        gh = FakeGitHub(private={"wealth"})
        self.assertEqual(self.route(gh, "wealth", minutes=ci_route.GATE_MINUTES), "homelab")
        self.assertEqual(gh.dispatched, [("build.yml", "master", "homelab")])
        self.assertEqual(self.started, ["wealth"])

    def test_a_refused_hosted_job_moves_to_the_cluster(self):
        gh = FakeGitHub(private={"wealth"})
        self.assertEqual(self.route(gh, "wealth", minutes=1900, refusal=True), "homelab")
        self.assertEqual(
            gh.dispatched,
            [("build.yml", "master", "ubuntu-latest"), ("build.yml", "master", "homelab")],
        )
        self.assertEqual(self.started, ["wealth"])

    def test_force_homelab_skips_the_billing_check(self):
        gh = FakeGitHub(private={"wealth"})
        self.assertEqual(self.route(gh, "wealth", force="homelab"), "homelab")
        self.assertEqual(self.started, ["wealth"])


    def test_a_bare_name_is_a_repo_under_viktorbarzin(self):
        gh = FakeGitHub(private={"wealth"})
        self.route(gh, "wealth", force="homelab")
        self.assertEqual(gh.dispatch_paths, ["/repos/ViktorBarzin/wealth/actions/workflows/build.yml/dispatches"])

    def test_an_owner_and_name_repo_is_dispatched_under_that_owner(self):
        gh = FakeGitHub(private=set())
        repo = "immovika/realestate-crawler"
        self.assertEqual(self.route(gh, repo, force="homelab"), "homelab")
        self.assertEqual(
            gh.dispatch_paths, ["/repos/immovika/realestate-crawler/actions/workflows/build.yml/dispatches"]
        )
        self.assertEqual(self.started, [repo])

    def test_a_public_repo_of_another_owner_goes_to_github(self):
        gh = FakeGitHub(private=set())
        self.assertEqual(self.route(gh, "immovika/realestate-crawler", minutes=5000), "hosted")
        self.assertEqual(
            gh.dispatch_paths, ["/repos/immovika/realestate-crawler/actions/workflows/build.yml/dispatches"]
        )

    def test_a_private_repo_of_another_owner_is_looked_up_under_that_owner(self):
        gh = FakeGitHub(private={"immovika/realestate-crawler"})
        self.assertEqual(
            self.route(gh, "immovika/realestate-crawler", minutes=ci_route.GATE_MINUTES), "homelab"
        )


class HostedOnly(unittest.TestCase):
    """A workflow that builds only on GitHub's runners, such as tv's
    android.yml: the homelab runner has no Android SDK. Its caller (homelab
    deploy tv) builds on the devvm when GitHub does not take the job."""

    def setUp(self):
        self.started = []

    def route(self, gh, minutes=0, refusal=False):
        return ci_route.route(
            gh,
            repo="tv",
            workflow="android.yml",
            ref="master",
            minutes_used=lambda: minutes,
            watch=lambda *a: refusal,
            start_runner=lambda r: self.started.append(r),
            force="hosted-only",
        )

    def test_under_the_gate_it_goes_to_github(self):
        gh = FakeGitHub(private={"tv"})
        self.assertEqual(self.route(gh, minutes=1200), "hosted")
        self.assertEqual(gh.dispatched, [("android.yml", "master", "ubuntu-latest")])
        self.assertEqual(self.started, [])

    def test_at_the_gate_nothing_is_dispatched(self):
        gh = FakeGitHub(private={"tv"})
        self.assertEqual(self.route(gh, minutes=ci_route.GATE_MINUTES), "not-routed")
        self.assertEqual(gh.dispatched, [])
        self.assertEqual(self.started, [])

    def test_a_refused_job_does_not_move_to_the_cluster(self):
        gh = FakeGitHub(private={"tv"})
        self.assertEqual(self.route(gh, minutes=1900, refusal=True), "not-routed")
        self.assertEqual(gh.dispatched, [("android.yml", "master", "ubuntu-latest")])
        self.assertEqual(self.started, [])

    def test_main_exits_with_the_not_routed_code(self):
        env = {"GITHUB_ROUTE_TOKEN": "t", "ROUTE_FORCE": "hosted-only"}
        with mock.patch.dict(ci_route.os.environ, env), mock.patch.object(
            ci_route, "route", return_value="not-routed"
        ):
            code = ci_route.main(["android.yml", "--repo", "tv", "--ref", "master"])
        self.assertEqual(code, ci_route.NOT_ROUTED)
        self.assertNotIn(ci_route.NOT_ROUTED, (0, 1))


class WatchForRefusal(unittest.TestCase):
    def test_watches_the_run_under_the_repo_owner(self):
        jobs = load("jobs-ok.json")
        run = {"id": 42, "created_at": "2026-11-29T10:00:01Z"}
        gh = FakeGitHub(private=set(), runs=[run], jobs={42: jobs})
        seen = []
        get = gh.get
        gh.get = lambda path: (seen.append(path), get(path))[1]
        with mock.patch.object(ci_route.time, "sleep"):
            refused = ci_route.watch_for_refusal(gh, "immovika/realestate-crawler", "build.yml", "2026-11-29T10:00:00Z")
        self.assertFalse(refused)
        self.assertTrue(seen)
        self.assertTrue(all(p.startswith("/repos/immovika/realestate-crawler/") for p in seen), seen)


    def watch(self, gh, repo="tv"):
        out = io.StringIO()
        with mock.patch.object(ci_route.time, "sleep"), contextlib.redirect_stdout(out):
            refused = ci_route.watch_for_refusal(gh, repo, "server-image.yml", "2026-12-08T18:01:00Z")
        return refused, out.getvalue()

    def test_says_which_run_it_found_and_that_it_started(self):
        run = {"id": 42, "created_at": "2026-12-08T18:01:02Z", "html_url": "https://github.com/ViktorBarzin/tv/actions/runs/42"}
        refused, log = self.watch(FakeGitHub(runs=[run], jobs={42: load("jobs-ok.json")}))
        self.assertFalse(refused)
        self.assertIn("GitHub lists the dispatched run 42: https://github.com/ViktorBarzin/tv/actions/runs/42", log)
        self.assertIn("a GitHub runner took run 42; the build has started", log)

    def test_a_run_not_listed_yet_is_said_plainly_not_an_error(self):
        # GitHub's run list lags the dispatch (infra#275); a null list must not crash.
        clock = iter(range(0, 10_000, 10))
        gh = FakeGitHub()
        get = gh.get
        gh.get = lambda path: {"workflow_runs": None} if "/runs?" in path else get(path)
        with mock.patch.object(ci_route.time, "time", lambda: next(clock)):
            refused, log = self.watch(gh)
        self.assertFalse(refused)
        self.assertIn("the dispatch succeeded, but GitHub has not listed the run", log)
        self.assertIn("gh run list -R ViktorBarzin/tv --workflow server-image.yml", log)

    def test_a_failed_poll_is_retried_not_raised(self):
        run = {"id": 7, "created_at": "2026-12-08T18:01:05Z"}
        gh = FakeGitHub(runs=[run], jobs={7: load("jobs-ok.json")})
        get, calls = gh.get, []

        def flaky(path):
            calls.append(path)
            if len(calls) == 1:
                raise ci_route.urllib.error.URLError("timed out")
            return get(path)

        gh.get = flaky
        refused, log = self.watch(gh)
        self.assertFalse(refused)
        self.assertIn("could not read the run list this time", log)
        self.assertIn("https://github.com/ViktorBarzin/tv/actions/runs/7", log)
        self.assertIn("the build has started", log)


class Request(unittest.TestCase):
    def test_an_app_repo_asks_infra_to_route_its_push(self):
        sent = []
        ci_route.request_route(
            repo="infra-map", workflow="build.yml", ref="master", force=None, post=lambda body: sent.append(body)
        )
        self.assertEqual(
            sent,
            [
                {
                    "branch": "master",
                    "variables": {
                        "PIPELINE": "ci-route",
                        "ROUTE_REPO": "infra-map",
                        "ROUTE_WORKFLOW": "build.yml",
                        "ROUTE_REF": "master",
                        "ROUTE_FORCE": "",
                    },
                }
            ],
        )


TIP = "71d10b2eaade38ec6ffa56f742edf50240adaeda"


def run_at(sha=TIP, branch="master", status="in_progress", conclusion=None, run_id=52097581527):
    return {"id": run_id, "head_sha": sha, "head_branch": branch, "status": status, "conclusion": conclusion,
            "html_url": f"https://github.com/ViktorBarzin/tv/actions/runs/{run_id}"}


class AlreadyBuilding(unittest.TestCase):
    """workflow_dispatch builds the ref's tip, so a second route while a run
    of that tip is queued or running would build the same commit twice
    (December 2026: two pushes seconds apart, or a push followed by
    `homelab deploy tv --tv`; 31 such pairs)."""

    def setUp(self):
        self.started = []

    def route(self, gh, building, minutes=0, force=None):
        return ci_route.route(
            gh,
            repo="tv",
            workflow="android.yml",
            ref="master",
            minutes_used=lambda: minutes,
            watch=lambda *a: False,
            start_runner=lambda r: self.started.append(r),
            force=force,
            building=building,
        )

    def test_a_run_building_the_tip_is_not_dispatched_again(self):
        gh = FakeGitHub(private={"tv"})
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            where = self.route(gh, building=lambda: run_at(), force="hosted-only")
        self.assertEqual(where, "already-building")
        self.assertEqual(gh.dispatched, [])
        self.assertEqual(self.started, [])
        self.assertIn("run 52097581527 is already building 71d10b2e", out.getvalue())

    def test_at_the_gate_a_run_building_the_tip_starts_no_runner(self):
        gh = FakeGitHub(private={"tv"})
        with contextlib.redirect_stdout(io.StringIO()):
            where = self.route(gh, building=lambda: run_at(), minutes=ci_route.GATE_MINUTES)
        self.assertEqual(where, "already-building")
        self.assertEqual(self.started, [])

    def test_with_no_run_of_the_tip_it_dispatches(self):
        gh = FakeGitHub(private={"tv"})
        self.assertEqual(self.route(gh, building=lambda: None, minutes=100), "hosted")
        self.assertEqual(gh.dispatched, [("android.yml", "master", "ubuntu-latest")])

    def active(self, *runs):
        return ci_route.active_run(FakeGitHub(sha_runs=list(runs)), "tv", "android.yml", "master")

    def test_a_queued_or_running_run_of_the_tip_counts(self):
        self.assertEqual(self.active(run_at(status="queued"))["id"], 52097581527)
        self.assertEqual(self.active(run_at(status="in_progress"))["id"], 52097581527)

    def test_a_finished_run_of_the_tip_does_not_count(self):
        # Routing a commit that already built rebuilds it on purpose.
        self.assertIsNone(self.active(run_at(status="completed", conclusion="success")))
        self.assertIsNone(self.active(run_at(status="completed", conclusion="failure")))

    def test_a_run_of_the_same_commit_on_another_ref_does_not_count(self):
        # A tag push of master's tip runs the workflow with the tag as its ref.
        self.assertIsNone(self.active(run_at(branch="v1.2.0")))

    def test_main_exits_zero_when_a_run_already_builds_the_tip(self):
        env = {"GITHUB_ROUTE_TOKEN": "t", "ROUTE_FORCE": "hosted-only"}
        with mock.patch.dict(ci_route.os.environ, env), mock.patch.object(
            ci_route, "route", return_value="already-building"
        ):
            code = ci_route.main(["android.yml", "--repo", "tv", "--ref", "master"])
        self.assertEqual(code, 0)


def route_pipeline(number, created, status="running", repo="tv", workflow="android.yml", ref="master"):
    """An infra pipeline as Woodpecker's /api/repos/1/pipelines lists it."""
    return {"number": number, "status": status, "created": created, "variables": {
        "PIPELINE": "ci-route", "ROUTE_REPO": repo, "ROUTE_WORKFLOW": workflow, "ROUTE_REF": ref, "ROUTE_FORCE": ""}}


class EarlierRoutes(unittest.TestCase):
    """Two routes of one workflow seconds apart both see no run yet, because
    GitHub lists a dispatched run some seconds late. The later one waits for
    the earlier one to finish, then looks again."""

    NOW = 1_797_068_000

    def wait(self, listings, me=7809):
        listings = iter(listings)
        clock = iter(range(self.NOW, self.NOW + 10_000, 5))
        out = io.StringIO()
        with mock.patch.object(ci_route.time, "sleep"), mock.patch.object(
            ci_route.time, "time", lambda: next(clock)
        ), contextlib.redirect_stdout(out):
            seen = ci_route.wait_for_earlier_routes(lambda: next(listings), "tv", "android.yml", "master", me)
        return seen, out.getvalue()

    def test_waits_for_an_earlier_route_of_the_same_workflow(self):
        running = [route_pipeline(7808, self.NOW - 16)]
        done = [route_pipeline(7808, self.NOW - 16, status="success")]
        seen, log = self.wait([running, running, done])
        self.assertTrue(seen)
        self.assertIn("waiting for infra pipeline 7808", log)

    def test_another_workflow_or_ref_is_not_waited_for(self):
        others = [route_pipeline(7808, self.NOW - 5, workflow="server-image.yml"),
                  route_pipeline(7807, self.NOW - 5, ref="v1.2.0"),
                  route_pipeline(7806, self.NOW - 5, repo="cloud")]
        self.assertEqual(self.wait([others]), (False, ""))

    def test_a_later_or_old_route_is_not_waited_for(self):
        listing = [route_pipeline(7810, self.NOW - 1), route_pipeline(7700, self.NOW - 3600, status="success")]
        self.assertEqual(self.wait([listing]), (False, ""))

    def test_a_route_that_finished_just_before_still_counts(self):
        # Its run may not be listed yet, so the caller looks a few times.
        self.assertEqual(self.wait([[route_pipeline(7808, self.NOW - 40, status="success")]]), (True, ""))


if __name__ == "__main__":
    unittest.main()
