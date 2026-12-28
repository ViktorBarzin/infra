"""Run: python3 -m unittest discover -s images/gha-runner"""

import contextlib
import io
import os
import stat
import tempfile
import time
import unittest
from unittest import mock

import gha_runner


class FakeGitHub:
    """Answers gha_runner's GitHub calls and records their paths."""

    def __init__(self):
        self.calls = []

    def __call__(self, method, path, token, body=None):
        self.calls.append((method, path))
        if "/actions/runs?" in path:
            return {"workflow_runs": [{"id": 7}] if "status=queued" in path else []}
        if path.endswith("/jobs"):
            return {"jobs": [{"id": 70, "status": "queued", "labels": ["homelab"]}]}
        if path.endswith("/generate-jitconfig"):
            return {"runner": {"id": 501, "name": body["name"]}, "encoded_jit_config": "x"}
        if method == "DELETE" and "/actions/runners/" in path:
            return None
        raise AssertionError(f"unexpected {method} {path}")


class WaitingJobs(unittest.TestCase):
    def test_only_queued_homelab_jobs_wait(self):
        runs = {
            1: [
                {"id": 10, "status": "queued", "labels": ["homelab"]},
                {"id": 11, "status": "queued", "labels": ["ubuntu-latest"]},
                {"id": 12, "status": "in_progress", "labels": ["homelab"]},
            ],
            2: [{"id": 20, "status": "completed", "labels": ["homelab"]}],
        }
        self.assertEqual([j["id"] for j in gha_runner.waiting_jobs(runs)], [10])

    def test_nothing_waits_when_there_are_no_runs(self):
        self.assertEqual(gha_runner.waiting_jobs({}), [])



class RepoOwner(unittest.TestCase):
    def paths(self, repo):
        fake = FakeGitHub()
        with (
            tempfile.TemporaryDirectory() as d,
            mock.patch.object(gha_runner, "api", fake),
            mock.patch.object(gha_runner, "RUNNER_DIR", fake_runner(d, "echo 'Running job: build'")),
        ):
            jobs = gha_runner.fetch_runs_jobs(repo, "t")
            gha_runner.run_one_job(repo, "t")
        self.assertEqual(list(jobs), [7])
        return [path for _, path in fake.calls]

    def test_a_bare_name_is_a_repo_under_viktorbarzin(self):
        paths = self.paths("infra-map")
        self.assertTrue(all(p.startswith("/repos/ViktorBarzin/infra-map/") for p in paths), paths)

    def test_an_owner_and_name_repo_is_served_under_that_owner(self):
        paths = self.paths("immovika/realestate-crawler")
        self.assertIn("/repos/immovika/realestate-crawler/actions/runners/generate-jitconfig", paths)
        self.assertTrue(all(p.startswith("/repos/immovika/realestate-crawler/") for p in paths), paths)


def fake_runner(directory, body):
    """A run.sh in directory that runs body, standing in for the GitHub runner."""
    script = os.path.join(directory, "run.sh")
    with open(script, "w") as f:
        f.write("#!/bin/sh\necho 'Listening for Jobs'\n" + body + "\n")
    os.chmod(script, os.stat(script).st_mode | stat.S_IEXEC)
    return directory


class NoJobAssigned(unittest.TestCase):
    """With two builder slots, two gha-runner pipelines of one repo can each
    register a runner for the same queued job. The runner that loses gets no
    job and, left alone, holds its slot until the 60-minute pipeline timeout.
    So a runner with no job after ASSIGN_SECONDS is stopped and deregistered."""

    def run_with(self, body):
        fake = FakeGitHub()
        with (
            tempfile.TemporaryDirectory() as d,
            mock.patch.object(gha_runner, "api", fake),
            mock.patch.object(gha_runner, "RUNNER_DIR", fake_runner(d, body)),
            mock.patch.object(gha_runner, "ASSIGN_SECONDS", 1),
        ):
            start = time.monotonic()
            ran = gha_runner.run_one_job("infra-map", "t")
            took = time.monotonic() - start
        return ran, took, fake.calls

    def test_a_runner_that_gets_no_job_is_stopped_and_deregistered(self):
        ran, took, calls = self.run_with("sleep 30")
        self.assertFalse(ran)
        self.assertLess(took, 15)
        self.assertIn(("DELETE", "/repos/ViktorBarzin/infra-map/actions/runners/501"), calls)

    def test_a_runner_that_gets_a_job_runs_it_to_the_end(self):
        ran, _, calls = self.run_with("echo 'Running job: build'; sleep 2; echo done")
        self.assertTrue(ran)
        self.assertNotIn("DELETE", [m for m, _ in calls])


class RunnerLog(unittest.TestCase):
    """The base image prints the runner's whole trace to stdout. Its INFO lines
    were 10,272 of the 10,586 log lines of one tatkovagradina job (pipeline
    8922), stored by Woodpecker for every job. WARN and ERR trace lines and the
    runner's own console lines stay."""

    LOG = "\n".join(
        [
            "echo '[RUNNER 2026-12-27 23:33:24Z INFO Listener] Listening'",
            "echo '2026-12-27 23:33:26Z: Running job: build'",
            # The job runs a while, as a real one does; a runner that exits
            # before the assignment is read counts as no job.
            "sleep 2",
            "echo '[WORKER 2026-12-27 23:33:33Z INFO ActionManifestManagerLegacy]   \"type\": 2,'",
            "echo '[WORKER 2026-12-27 23:33:33Z ERR  GitHubActionsService] GET request failed'",
            "echo '[RUNNER 2026-12-27 23:36:25Z WARN GitHubActionsService] slow broker'",
            "echo '2026-12-27 23:36:25Z: Job build completed with result: Succeeded'",
        ]
    )

    def test_info_trace_is_dropped_and_the_rest_is_shown(self):
        out = io.StringIO()
        with (
            tempfile.TemporaryDirectory() as d,
            mock.patch.object(gha_runner, "api", FakeGitHub()),
            mock.patch.object(gha_runner, "RUNNER_DIR", fake_runner(d, self.LOG)),
            contextlib.redirect_stdout(out),
        ):
            ran = gha_runner.run_one_job("infra-map", "t")
        self.assertTrue(ran)
        shown = out.getvalue()
        self.assertNotIn(" INFO ", shown)
        for kept in ("Running job: build", "ERR  GitHubActionsService", "WARN GitHubActionsService", "result: Succeeded"):
            self.assertIn(kept, shown)


class WorkFolder(unittest.TestCase):
    """The runner's work folder sits on the pipeline volume, not on the node
    disk, and as a real path: a symlink to the volume broke actions/checkout,
    whose credentials are scoped with includeIf gitdir: on the path the runner
    uses (2026-12-26)."""

    def registered_body(self, env):
        bodies = []

        def fake(method, path, token, body=None):
            if path.endswith("/generate-jitconfig"):
                bodies.append(body)
                return {"runner": {"id": 1, "name": body["name"]}, "encoded_jit_config": "x"}
            return None

        with (
            tempfile.TemporaryDirectory() as d,
            mock.patch.dict(gha_runner.os.environ, env, clear=False),
            mock.patch.object(gha_runner, "api", fake),
            mock.patch.object(gha_runner, "RUNNER_DIR", fake_runner(d, "echo 'Running job: build'")),
        ):
            gha_runner.run_one_job("infra-map", "t")
        return bodies[0]

    def test_the_work_folder_comes_from_the_pipeline(self):
        body = self.registered_body({"RUNNER_WORK_FOLDER": "/woodpecker/runner-work"})
        self.assertEqual(body["work_folder"], "/woodpecker/runner-work")

    def test_without_it_the_runner_keeps_its_default(self):
        with mock.patch.dict(gha_runner.os.environ, {}, clear=False):
            gha_runner.os.environ.pop("RUNNER_WORK_FOLDER", None)
            body = self.registered_body({})
        self.assertEqual(body["work_folder"], "_work")


class IdleTail(unittest.TestCase):
    """After its last job the pipeline used to wait 90s for another before
    giving the builder slot back; a dependent job queues within seconds."""

    def test_the_slot_is_given_back_within_half_a_minute(self):
        self.assertLessEqual(gha_runner.IDLE_SECONDS + gha_runner.POLL_SECONDS, 30)


class RunStatus(unittest.TestCase):
    """GitHub lists a run whose homelab job waits for a runner under
    status=pending, not queued: wrongmove's Build web and Build OpenRent
    image runs sat 20 minutes that way on 2026-11-29 while every gha-runner
    pass saw nothing and exited idle."""

    def jobs_seen(self, run_status):
        def fake(method, path, token, body=None):
            if "/actions/runs?" in path:
                return {"workflow_runs": [{"id": 8}] if f"status={run_status}&" in path else []}
            if path.endswith("/runs/8/jobs"):
                return {"jobs": [{"id": 80, "status": "queued", "labels": ["homelab"]}]}
            raise AssertionError(f"unexpected {method} {path}")

        with mock.patch.object(gha_runner, "api", fake):
            runs_jobs = gha_runner.fetch_runs_jobs("immovika/realestate-crawler", "t")
        return [j["id"] for j in gha_runner.waiting_jobs(runs_jobs)]

    def test_a_queued_job_of_a_pending_run_waits(self):
        self.assertEqual(self.jobs_seen("pending"), [80])

    def test_a_queued_job_of_a_requested_run_waits(self):
        self.assertEqual(self.jobs_seen("requested"), [80])

    def test_a_queued_job_of_a_queued_run_still_waits(self):
        self.assertEqual(self.jobs_seen("queued"), [80])


class StaleStatusFilter(unittest.TestCase):
    """During GitHub's Actions outage of 2026-12-02, wrongmove's Build web
    run 46941433631 sat pending with its job queued for the homelab runner.
    The unfiltered runs list showed it, but every status filter still
    answered as it had 1.5 hours before, so two gha-runner pipelines saw no
    job and exited, and the build waited until one was started by hand."""

    PENDING = {"id": 46941433631, "name": "Build web", "status": "pending"}
    DONE = {"id": 46941000001, "name": "Build web", "status": "completed"}
    STALE = {"id": 46939000002, "name": "Build OpenRent image", "status": "in_progress"}

    def fetch(self, filtered):
        calls = []

        def fake(method, path, token, body=None):
            calls.append(path)
            if "/actions/runs?" in path:
                if "status=" not in path:
                    return {"total_count": 3, "workflow_runs": [self.PENDING, self.DONE, self.STALE]}
                status = path.split("status=")[1].split("&")[0]
                return {"total_count": 1, "workflow_runs": filtered.get(status, [])}
            run_id = int(path.split("/runs/")[1].split("/")[0])
            if run_id == self.PENDING["id"]:
                return {"jobs": [{"id": 1, "status": "queued", "labels": ["homelab"]}]}
            if run_id == self.STALE["id"]:
                return {"jobs": [{"id": 2, "status": "completed", "labels": ["homelab"]}]}
            raise AssertionError(f"unexpected {method} {path}")

        with mock.patch.object(gha_runner, "api", fake):
            runs_jobs = gha_runner.fetch_runs_jobs("immovika/realestate-crawler", "t")
        return runs_jobs, calls

    def test_a_run_missing_from_every_status_filter_still_gives_its_queued_job(self):
        runs_jobs, _ = self.fetch(filtered={"in_progress": [self.STALE]})
        self.assertEqual([j["id"] for j in gha_runner.waiting_jobs(runs_jobs)], [1])

    def test_a_completed_run_in_the_unfiltered_list_is_not_read(self):
        runs_jobs, calls = self.fetch(filtered={})
        self.assertNotIn(self.DONE["id"], runs_jobs)
        self.assertFalse(any(f"/runs/{self.DONE['id']}/" in c for c in calls), calls)

    def test_a_run_in_both_lists_has_its_jobs_read_once(self):
        _, calls = self.fetch(filtered={"pending": [self.PENDING], "in_progress": [self.STALE]})
        self.assertEqual(sum(c.endswith(f"/runs/{self.PENDING['id']}/jobs") for c in calls), 1)
        self.assertEqual(sum(c.endswith(f"/runs/{self.STALE['id']}/jobs") for c in calls), 1)


class Clock:
    """A fake time.time and time.sleep, for main()'s timing."""

    def __init__(self):
        self.now = 1000.0

    def time(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class StartWindow(unittest.TestCase):
    """Woodpecker kills the gha-runner pipeline at its repo timeout, and with
    it any job still running (wrongmove's OpenRent build, 2026-11-29). So a
    job starts only while it can still finish before that timeout."""

    def run_main(self, job_seconds):
        clock, started = Clock(), []

        def run_one_job(repo, token):
            started.append(clock.now - 1000.0)
            clock.now += job_seconds
            return True

        env = {"RUNNER_REPO": "immovika/realestate-crawler", "GITHUB_RUNNER_TOKEN": "t"}
        always_waiting = {7: [{"status": "queued", "labels": ["homelab"]}]}
        with (
            mock.patch.dict(gha_runner.os.environ, env),
            mock.patch.object(gha_runner.time, "time", clock.time),
            mock.patch.object(gha_runner.time, "sleep", clock.sleep),
            mock.patch.object(gha_runner, "fetch_runs_jobs", return_value=always_waiting),
            mock.patch.object(gha_runner, "run_one_job", run_one_job),
        ):
            rc = gha_runner.main()
        return rc, started

    def test_no_job_starts_too_late_to_finish_before_the_pipeline_timeout(self):
        _, started = self.run_main(job_seconds=4 * 60)
        self.assertTrue(started)
        for at in started:
            self.assertLessEqual(at + gha_runner.JOB_SECONDS, gha_runner.PIPELINE_SECONDS)

    def test_jobs_keep_starting_until_the_window_closes(self):
        _, started = self.run_main(job_seconds=4 * 60)
        self.assertGreater(started[-1] + 4 * 60, gha_runner.LAST_START_SECONDS)

    def test_waiting_jobs_at_the_window_close_are_left_for_the_next_pipeline(self):
        rc, _ = self.run_main(job_seconds=4 * 60)
        self.assertEqual(rc, 0)

    def test_the_window_leaves_room_for_the_longest_job(self):
        self.assertGreater(gha_runner.LAST_START_SECONDS, 0)
        self.assertLessEqual(gha_runner.LAST_START_SECONDS + gha_runner.JOB_SECONDS, gha_runner.PIPELINE_SECONDS)


if __name__ == "__main__":
    unittest.main()
