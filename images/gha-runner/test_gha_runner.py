"""Run: python3 -m unittest discover -s images/gha-runner"""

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
            return {"runner": {"name": body["name"]}, "encoded_jit_config": "x"}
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
        with mock.patch.object(gha_runner, "api", fake), mock.patch.object(gha_runner.subprocess, "call", return_value=0):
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


if __name__ == "__main__":
    unittest.main()
