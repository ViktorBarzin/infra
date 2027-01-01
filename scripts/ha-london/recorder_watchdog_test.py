#!/usr/bin/env python3
"""Tests for recorder_watchdog.py's restart rule: python3 recorder_watchdog_test.py"""
import importlib.util
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("rw", Path(__file__).with_name("recorder_watchdog.py"))
rw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rw)

NOW = 1_800_000_000
MIN = 60


class RestartRuleTest(unittest.TestCase):
    def test_fresh_history_is_left_alone(self):
        self.assertFalse(rw.should_restart(NOW - 5 * MIN, NOW - 5 * 60 * MIN, NOW))

    def test_stale_history_after_an_hour_of_uptime_restarts(self):
        self.assertTrue(rw.should_restart(NOW - 16 * MIN, NOW - 61 * MIN, NOW))

    def test_stale_history_soon_after_a_start_waits(self):
        self.assertFalse(rw.should_restart(NOW - 16 * MIN, NOW - 30 * MIN, NOW))

    def test_unknown_start_time_never_restarts(self):
        self.assertFalse(rw.should_restart(NOW - 60 * MIN, None, NOW))

    def test_empty_history_table_never_restarts(self):
        self.assertFalse(rw.should_restart(None, NOW - 5 * 60 * MIN, NOW))


if __name__ == "__main__":
    unittest.main()
