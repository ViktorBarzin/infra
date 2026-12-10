"""Tests for the settings page's Agent switch. Run: python3 -m unittest test_page_agent"""

import json
import os
import tempfile
import threading
import unittest

import agent
import page
import test_page

ADMIN = "Home Users|Home Server Admins"


class AgentPageTest(unittest.TestCase):
    request = test_page.PageTest.request
    tearDown = test_page.PageTest.tearDown

    def setUp(self):
        self.state = os.path.join(tempfile.mkdtemp(), "agent-off.json")
        self.off = agent.AgentOff(self.state)
        fd, self.proof_file = tempfile.mkstemp()
        os.write(fd, b"proof123\n")
        os.close(fd)
        self.directory = test_page.StubDirectory()
        self.server = page.make_server(("127.0.0.1", 0), self.directory, test_page.StubRules(), self.proof_file,
                                       test_page.URL, test_page.StubApprise(), test_page.StubProm(),
                                       slack_client=test_page.StubSlack(), agent_off=self.off)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.base = "http://127.0.0.1:%d" % self.server.server_port

    def switch(self, name, on, was, **kw):
        return self.request("/agent/switch", {"alert": name, "on": "1" if on else "0", "was": "1" if was else "0"}, **kw)

    # --- the switch on the page ---

    def test_admins_see_it_on_by_default_on_warning_and_critical_rows(self):
        _, html, _ = self.request("/", groups=ADMIN)
        self.assertIn('class="asw" data-alert="PVFillingUp" aria-pressed="true"', html)
        self.assertIn('class="asw" data-alert="HighCPUTemperature" aria-pressed="true"', html)
        self.assertIn("Agent: on", html)
        self.assertNotIn('data-alert="SSDHighWriteRate" aria-pressed', html)

    def test_the_alert_page_has_it_too(self):
        _, html, _ = self.request("/a/HighCPUTemperature", groups=ADMIN)
        self.assertIn('class="asw" data-alert="HighCPUTemperature"', html)
        _, html, _ = self.request("/a/SSDHighWriteRate", groups=ADMIN)
        self.assertNotIn('class="asw', html)

    def test_others_see_no_switch(self):
        _, html, _ = self.request("/")
        self.assertNotIn('class="asw', html)
        _, html, _ = self.request("/a/PVFillingUp")
        self.assertNotIn('class="asw', html)

    def test_a_switched_off_alert_shows_off(self):
        self.off.switch("PVFillingUp", False, was=True)
        _, html, _ = self.request("/", groups=ADMIN)
        self.assertIn('class="asw off" data-alert="PVFillingUp" aria-pressed="false"', html)
        self.assertIn("Agent: off", html)

    def test_the_issue_switch_is_gone(self):
        _, html, _ = self.request("/", groups=ADMIN)
        self.assertNotIn("Issue: ", html)
        self.assertEqual(self.request("/issues/switch", {"alert": "PVFillingUp", "on": "1"}, groups=ADMIN)[0], 404)
        self.assertEqual(self.request("/issues/dry-run/PVFillingUp", groups=ADMIN)[0], 404)

    # --- switching ---

    def test_an_admin_switches_it_off_and_on_and_it_is_logged(self):
        with self.assertLogs("notify-page", "INFO") as logs:
            status, body, _ = self.switch("PVFillingUp", False, was=True, groups=ADMIN)
        self.assertEqual(status, 200)
        self.assertFalse(json.loads(body)["on"])
        self.assertIn("agent switch PVFillingUp off by me@example.com", "\n".join(logs.output))
        with open(self.state) as f:
            self.assertEqual(json.load(f), {"off": ["PVFillingUp"]})
        status, body, _ = self.switch("PVFillingUp", True, was=False, groups=ADMIN)
        self.assertEqual(status, 200)
        self.assertTrue(json.loads(body)["on"])
        self.assertTrue(self.off.on("PVFillingUp"))

    def test_a_switch_from_a_stale_page_is_409_and_says_how_it_is_now(self):
        self.off.switch("PVFillingUp", False, was=True)
        status, body, _ = self.switch("PVFillingUp", False, was=True, groups=ADMIN)
        self.assertEqual(status, 409)
        out = json.loads(body)
        self.assertFalse(out["ok"])
        self.assertFalse(out["on"])
        self.assertIn("since you opened the page", out["message"])
        self.assertEqual(self.off.names(), ["PVFillingUp"])

    def test_only_an_admin_may_switch(self):
        status, _, _ = self.switch("PVFillingUp", False, was=True)
        self.assertEqual(status, 403)
        self.assertEqual(self.off.names(), [])

    def test_only_warning_and_critical_alerts_can_be_switched_off(self):
        status, body, _ = self.switch("SSDHighWriteRate", False, was=True, groups=ADMIN)
        self.assertEqual(status, 400)
        self.assertIn("warning and critical", json.loads(body)["message"])
        self.assertEqual(self.off.names(), [])

    def test_switching_needs_the_page_origin_and_a_valid_name(self):
        status, _, _ = self.switch("PVFillingUp", False, was=True, groups=ADMIN, origin="https://evil.example")
        self.assertEqual(status, 403)
        status, _, _ = self.switch("<x>", False, was=True, groups=ADMIN)
        self.assertEqual(status, 400)
        self.assertEqual(self.off.names(), [])

    def test_how_it_works_explains_the_agent(self):
        _, html, _ = self.request("/how")
        self.assertIn("<b>Agent.</b>", html)
        self.assertNotIn("<b>Issues.</b>", html)


if __name__ == "__main__":
    unittest.main()
