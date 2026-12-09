"""Tests for the settings page's issue switch and dry run. Run: python3 -m unittest test_page_issues"""

import json
import os
import tempfile
import threading
import unittest
import urllib.error
import urllib.request

import issues
import page
import test_page
from test_issues import FakeForgejo, payload

ADMIN = "Home Users|Home Server Admins"


class Rules(test_page.StubRules):
    def rule(self, name):
        if name == "PVFillingUp":
            return {
                "name": "PVFillingUp",
                "query": "used / capacity > 0.85",
                "labels": {"severity": "critical"},
                "annotations": {"summary": "PV {{ $labels.pvc }} is {{ $value | humanizePercentage }} full"},
                "alerts": [{"state": "firing", "activeAt": "2026-12-09T08:00:00Z",
                            "labels": {"alertname": "PVFillingUp", "severity": "critical", "pvc": "immich"},
                            "annotations": {"summary": "PV immich is 91% full"}}],
            }
        return super().rule(name)


class IssuePageTest(unittest.TestCase):
    request = test_page.PageTest.request
    tearDown = test_page.PageTest.tearDown

    def setUp(self):
        self.state = tempfile.mkdtemp()
        self.forgejo = FakeForgejo()
        self.filer = issues.Filer(self.forgejo, issues.Switches(os.path.join(self.state, "s.json")),
                                  issues.Ledger(os.path.join(self.state, "l.json")))
        fd, self.proof_file = tempfile.mkstemp()
        os.write(fd, b"proof123\n")
        os.close(fd)
        self.directory = test_page.StubDirectory()
        self.apprise = test_page.StubApprise()
        self.slack = test_page.StubSlack()
        self.server = page.make_server(("127.0.0.1", 0), self.directory, Rules(), self.proof_file, test_page.URL,
                                       self.apprise, test_page.StubProm(), slack_client=self.slack, filer=self.filer)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.base = "http://127.0.0.1:%d" % self.server.server_port

    # --- the switch on the page ---

    def test_admins_see_a_switch_on_critical_alerts_only(self):
        _, html, _ = self.request("/", groups=ADMIN)
        self.assertIn('class="isw" data-alert="PVFillingUp" aria-pressed="false"', html)
        self.assertNotIn('class="isw" data-alert="HighCPUTemperature"', html)
        _, html, _ = self.request("/a/PVFillingUp", groups=ADMIN)
        self.assertIn('class="isw" data-alert="PVFillingUp"', html)

    def test_others_see_no_switch(self):
        _, html, _ = self.request("/")
        self.assertNotIn('class="isw"', html)
        _, html, _ = self.request("/a/PVFillingUp")
        self.assertNotIn('class="isw"', html)

    def test_a_switched_on_alert_shows_on(self):
        self.filer.switches.set("PVFillingUp", True, by="x")
        _, html, _ = self.request("/", groups=ADMIN)
        self.assertIn('class="isw on" data-alert="PVFillingUp" aria-pressed="true"', html)

    # --- turning it on and off ---

    def test_an_admin_turns_issues_on_and_off(self):
        status, body, _ = self.request("/issues/switch", {"alert": "PVFillingUp", "on": "1"}, groups=ADMIN)
        self.assertEqual(status, 200)
        self.assertTrue(json.loads(body)["on"])
        self.assertTrue(self.filer.switches.on("PVFillingUp"))
        self.request("/issues/switch", {"alert": "PVFillingUp", "on": "0"}, groups=ADMIN)
        self.assertFalse(self.filer.switches.on("PVFillingUp"))

    def test_only_an_admin_may_switch(self):
        status, _, _ = self.request("/issues/switch", {"alert": "PVFillingUp", "on": "1"})
        self.assertEqual(status, 403)
        self.assertFalse(self.filer.switches.on("PVFillingUp"))

    def test_only_critical_alerts_can_be_switched_on(self):
        status, body, _ = self.request("/issues/switch", {"alert": "HighCPUTemperature", "on": "1"}, groups=ADMIN)
        self.assertEqual(status, 400)
        self.assertIn("critical", json.loads(body)["message"])
        self.assertEqual(self.filer.switches.names(), [])

    def test_switching_needs_the_page_origin(self):
        status, _, _ = self.request("/issues/switch", {"alert": "PVFillingUp", "on": "1"}, groups=ADMIN,
                                    origin="https://evil.example")
        self.assertEqual(status, 403)
        self.assertEqual(self.filer.switches.names(), [])

    # --- dry run ---

    def test_dry_run_of_an_alert_builds_it_from_the_rule_and_files_nothing(self):
        status, body, _ = self.request("/issues/dry-run/PVFillingUp", groups=ADMIN)
        self.assertEqual(status, 200)
        out = json.loads(body)
        self.assertEqual(out["alertname"], "PVFillingUp")
        self.assertTrue(out["critical"])
        self.assertFalse(out["enabled"])
        self.assertEqual(out["issue"]["title"], "PV immich is 91% full [alert: PVFillingUp]")
        self.assertIn("2026-12-09T08:00:00Z", out["issue"]["body"])
        self.assertEqual(self.forgejo.calls, [])

    def test_dry_run_of_a_posted_payload(self):
        req_body = json.dumps(payload("DiskOnFire")).encode()
        status, body, _ = self.raw("/issues/dry-run", req_body, groups=ADMIN)
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["issue"]["title"], "DiskOnFire on node1 [alert: DiskOnFire]")
        self.assertEqual(self.forgejo.calls, [])

    def test_dry_run_is_for_admins(self):
        self.assertEqual(self.request("/issues/dry-run/PVFillingUp")[0], 403)
        self.assertEqual(self.raw("/issues/dry-run", b"{}")[0], 403)

    def raw(self, path, data, groups=""):
        headers = {"X-Notify-Ingress-Proof": "proof123", "X-authentik-username": "me@example.com",
                   "Origin": test_page.URL, "Content-Type": "application/json"}
        if groups:
            headers["X-authentik-groups"] = groups
        req = urllib.request.Request(self.base + path, data, headers)
        try:
            resp = urllib.request.urlopen(req)
            return resp.status, resp.read().decode(), resp.headers
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode(), e.headers


if __name__ == "__main__":
    unittest.main()
