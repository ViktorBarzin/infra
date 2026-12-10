"""Tests for the Agent switch's store. Run: python3 -m unittest test_agent"""

import json
import os
import tempfile
import unittest

import agent
import subs


class AgentOffTest(unittest.TestCase):
    def setUp(self):
        self.path = os.path.join(tempfile.mkdtemp(), "agent-off.json")

    def test_a_missing_file_means_every_alert_is_on(self):
        off = agent.AgentOff(self.path)
        self.assertEqual(off.names(), [])
        self.assertTrue(off.on("PVFillingUp"))
        self.assertEqual(off.document(), {"off": []})

    def test_switching_off_is_saved_sorted_and_survives_a_restart(self):
        off = agent.AgentOff(self.path)
        off.switch("ZetaDown", False, was=True)
        off.switch("AlphaDown", False, was=True)
        with open(self.path) as f:
            self.assertEqual(json.load(f), {"off": ["AlphaDown", "ZetaDown"]})
        again = agent.AgentOff(self.path)
        self.assertFalse(again.on("AlphaDown"))
        self.assertEqual(again.names(), ["AlphaDown", "ZetaDown"])

    def test_switching_back_on_removes_it(self):
        off = agent.AgentOff(self.path)
        off.switch("AlphaDown", False, was=True)
        off.switch("AlphaDown", True, was=False)
        self.assertEqual(agent.AgentOff(self.path).names(), [])

    def test_a_switch_from_a_stale_page_is_a_conflict(self):
        off = agent.AgentOff(self.path)
        off.switch("AlphaDown", False, was=True)
        with self.assertRaises(subs.Conflict):
            off.switch("AlphaDown", False, was=True)
        with self.assertRaises(subs.Conflict):
            off.switch("BetaDown", True, was=False)
        self.assertEqual(off.names(), ["AlphaDown"])

    def test_a_damaged_file_or_bad_names_are_ignored(self):
        with open(self.path, "w") as f:
            f.write('{"off": ["GoodName", "bad name", 7]}')
        self.assertEqual(agent.AgentOff(self.path).names(), ["GoodName"])
        with open(self.path, "w") as f:
            f.write("not json")
        self.assertEqual(agent.AgentOff(self.path).names(), [])

    def test_a_failed_save_changes_nothing(self):
        off = agent.AgentOff(os.path.join(self.path, "missing-dir", "agent-off.json"))
        with self.assertRaises(subs.Unavailable):
            off.switch("AlphaDown", False, was=True)
        self.assertTrue(off.on("AlphaDown"))

    def test_without_a_path_it_keeps_the_list_in_memory(self):
        off = agent.AgentOff()
        off.switch("AlphaDown", False, was=True)
        self.assertEqual(off.names(), ["AlphaDown"])

    def test_which_severities_have_a_switch(self):
        self.assertTrue(agent.switchable("warning"))
        self.assertTrue(agent.switchable("critical"))
        self.assertFalse(agent.switchable("info"))
        self.assertFalse(agent.switchable(""))
        self.assertFalse(agent.switchable(None))


if __name__ == "__main__":
    unittest.main()
