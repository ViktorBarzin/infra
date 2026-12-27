#!/usr/bin/env python3
"""Unit tests for scripts/ci-jobs: when a Scheduled run starts an infra job.

    python3 scripts/ci_jobs_test.py
"""
import os
import unittest
from importlib.machinery import SourceFileLoader

cj = SourceFileLoader("ci_jobs", os.path.join(os.path.dirname(os.path.abspath(__file__)), "ci-jobs")).load_module()

PATHS = ["scripts/kured-lock.sh", "scripts/sofia-flint/**", "docs/post-mortems/*.md"]


class Fake:
    def __init__(self, files=(), status="success", started=("900", "c" * 40)):
        self.files, self.status, self.started, self.starts, self.ranges = list(files), status, started, [], []

    def status_of(self, n):
        return self.status

    def changed(self, base, head):
        self.ranges.append((base, head))
        return self.files

    def start(self, name):
        self.starts.append(name)
        return self.started


def run(data, fake, on_push=False, head="h" * 40):
    return cj.plan_job("job", PATHS, on_push, data, head, fake.status_of, fake.changed, fake.start)


class GlobTest(unittest.TestCase):
    def test_doublestar_crosses_dirs_star_does_not(self):
        self.assertEqual(cj.touches(PATHS, ["scripts/sofia-flint/a/b.sh", "docs/post-mortems/x.md",
                                            "docs/post-mortems/sub/x.md", "scripts/kured-lock.sh.bak"]),
                         ["scripts/sofia-flint/a/b.sh", "docs/post-mortems/x.md"])


class ConfigTest(unittest.TestCase):
    YML = """
variables:
  job_paths: &job_paths
    - scripts/a.sh
when:
  - event: push
    branch: master
    path:
      include: *job_paths
  - event: manual
    evaluate: 'PIPELINE == "x"'
"""

    def test_paths_from_anchor_and_push_trigger(self):
        self.assertEqual(cj.job_config(self.YML), (["scripts/a.sh"], True))

    def test_no_push_trigger(self):
        self.assertEqual(cj.job_config(self.YML.replace("event: push", "event: cron")), (["scripts/a.sh"], False))

    def test_every_job_names_its_files(self):
        root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
        for name in cj.JOBS:
            with open(os.path.join(root, ".woodpecker", name + ".yml")) as f:
                paths, _ = cj.job_config(f.read())
            self.assertTrue(paths, name)


class PlanTest(unittest.TestCase):
    def test_push_still_runs_it(self):
        f = Fake(files=["scripts/kured-lock.sh"])
        upd, _ = run({"job.job": "a" * 40}, f, on_push=True)
        self.assertEqual(upd["job.job"], "h" * 40)
        self.assertEqual(f.starts, [])

    def test_seeded_without_a_run(self):
        f = Fake(files=["scripts/kured-lock.sh"])
        upd, _ = run({}, f)
        self.assertEqual(upd, {"job.job": "h" * 40})
        self.assertEqual(f.starts, [])

    def test_files_changed_starts_it(self):
        f = Fake(files=["README.md", "scripts/kured-lock.sh"])
        upd, line = run({"job.job": "a" * 40}, f)
        self.assertEqual(f.starts, ["job"])
        self.assertEqual(upd, {"job.job.run": "900 " + "c" * 40})
        self.assertIn("scripts/kured-lock.sh", line)

    def test_nothing_changed_moves_the_key(self):
        f = Fake(files=["README.md"])
        upd, _ = run({"job.job": "a" * 40}, f)
        self.assertEqual(f.starts, [])
        self.assertEqual(upd, {"job.job": "h" * 40})

    def test_live_run_waits(self):
        f = Fake(files=["scripts/kured-lock.sh"], status="running")
        upd, _ = run({"job.job": "a" * 40, "job.job.run": "900 " + "c" * 40}, f)
        self.assertEqual((upd, f.starts), ({}, []))

    def test_success_moves_the_key_to_the_run_commit(self):
        f = Fake(files=[])
        upd, _ = run({"job.job": "a" * 40, "job.job.run": "900 " + "c" * 40}, f)
        self.assertEqual(f.ranges, [("c" * 40, "h" * 40)])
        self.assertEqual(upd, {"job.job.run": None, "job.job.failed": None, "job.job": "h" * 40})

    def test_failure_is_not_retried_until_its_files_change(self):
        f = Fake(files=["scripts/kured-lock.sh"], status="failure")
        upd, _ = run({"job.job": "a" * 40, "job.job.run": "900 " + "c" * 40}, f)
        # a..h still touches the file, but c..h is the same stub answer: make
        # the second range answer "nothing" to model "unchanged since c".
        self.assertEqual(upd["job.job.failed"], "c" * 40)
        f2 = Fake(files=["scripts/kured-lock.sh"])
        f2.changed = lambda base, head: ["scripts/kured-lock.sh"] if base == "a" * 40 else []
        upd2, line = run({"job.job": "a" * 40, "job.job.failed": "c" * 40}, f2)
        self.assertEqual((upd2, f2.starts), ({}, []))
        self.assertIn("not starting it again", line)
        f3 = Fake(files=["scripts/kured-lock.sh"])
        run({"job.job": "a" * 40, "job.job.failed": "c" * 40}, f3)
        self.assertEqual(f3.starts, ["job"])


if __name__ == "__main__":
    unittest.main()
