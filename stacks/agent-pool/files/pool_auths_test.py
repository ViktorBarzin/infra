"""Tests for pool_auths.py. Run: python3 -m unittest stacks/agent-pool/files/pool_auths_test.py"""

import os
import sys
import tempfile
import unittest
import urllib.error
from unittest import mock

sys.path.insert(0, os.path.dirname(__file__))
import pool_auths  # noqa: E402


class Select(unittest.TestCase):
    def test_backs_up_only_files_on_disk(self):
        listing = {"files": [
            {"name": "claude-a@x.json", "source": "file", "runtime_only": False},
            {"name": "codex-b@x.json", "source": "file"},
            {"name": "config-api-key", "source": "config", "runtime_only": True},
            {"name": "notes.txt", "source": "file"},
        ]}
        self.assertEqual(pool_auths.files_to_back_up(listing), ["claude-a@x.json", "codex-b@x.json"])


class Bundle(unittest.TestCase):
    def test_round_trip(self):
        files = {"claude-a@x.json": '{"type":"claude"}'}
        self.assertEqual(pool_auths.unbundle(pool_auths.bundle(files)), files)

    def test_unbundle_ignores_placeholder(self):
        self.assertEqual(pool_auths.unbundle("none"), {})
        self.assertEqual(pool_auths.unbundle(""), {})


class Restore(unittest.TestCase):
    def test_sub_backup_fills_empty_volume(self):
        with tempfile.TemporaryDirectory() as d:
            n = pool_auths.restore(d, pool_auths.bundle({"a.json": "{}", "../evil.json": "{}"}))
            self.assertEqual(n, 1)
            self.assertEqual(sorted(os.listdir(d)), ["a.json"])
            self.assertEqual(os.stat(os.path.join(d, "a.json")).st_mode & 0o777, 0o600)

    def test_never_overwrites_a_volume_with_sign_ins(self):
        with tempfile.TemporaryDirectory() as d:
            with open(os.path.join(d, "live.json"), "w") as f:
                f.write("{}")
            self.assertEqual(pool_auths.restore(d, pool_auths.bundle({"old.json": "{}"})), 0)
            self.assertEqual(os.listdir(d), ["live.json"])


if __name__ == "__main__":
    unittest.main()


class WaitForPool(unittest.TestCase):
    def _run(self, effects, wait=300):
        now = [0.0]
        def sleep(s):
            now[0] += s
        with mock.patch.object(pool_auths, "_get", side_effect=effects) as g:
            return pool_auths._get_when_up("u", "k", wait, sleep=sleep, clock=lambda: now[0]), g.call_count

    def test_retries_while_pool_restarts(self):
        refused = urllib.error.URLError(ConnectionRefusedError(111, "refused"))
        out, calls = self._run([refused, refused, "{}"])
        self.assertEqual((out, calls), ("{}", 3))

    def test_gives_up_after_wait(self):
        refused = urllib.error.URLError(ConnectionRefusedError(111, "refused"))
        with self.assertRaises(urllib.error.URLError):
            self._run([refused] * 100, wait=30)

    def test_http_error_fails_at_once(self):
        err = urllib.error.HTTPError("u", 401, "unauthorized", {}, None)
        with self.assertRaises(urllib.error.HTTPError):
            self._run([err, "{}"])
