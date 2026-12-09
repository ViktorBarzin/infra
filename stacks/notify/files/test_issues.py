"""Tests for the alert issue filer. Run: python3 -m unittest test_issues"""

import json
import os
import tempfile
import unittest

import issues

T0 = 1_800_000_000.0
HOUR = 3600.0


def alert(name="DiskOnFire", severity="critical", status="firing", **labels):
    return {
        "status": status,
        "labels": {"alertname": name, "severity": severity, "instance": "10.0.20.5:9100", **labels},
        "annotations": {
            "summary": "%s on node1" % name,
            "description": "The disk is on fire.",
            "runbook_url": "https://forgejo.viktorbarzin.me/viktor/infra/src/branch/master/docs/runbooks/disk.md",
        },
        "startsAt": "2026-12-09T10:00:00Z",
        "endsAt": "2026-12-09T11:30:00Z" if status == "resolved" else "0001-01-01T00:00:00Z",
        "generatorURL": "http://prometheus-server:9090/graph?g0.expr=disk_on_fire",
    }


def payload(name="DiskOnFire", status="firing", alerts=None, severity="critical"):
    return {
        "status": status,
        "groupLabels": {"alertname": name},
        "commonLabels": {"alertname": name, "severity": severity},
        "alerts": alerts or [alert(name, severity, status)],
    }


class FakeForgejo:
    """In-memory viktor/infra: issues, comments, labels. Records every call."""

    def __init__(self, labels=("broken", "incident")):
        self.labels = {name: i + 1 for i, name in enumerate(labels)}
        self.issues = []
        self.calls = []
        self.down = False

    def _hit(self, what):
        self.calls.append(what)
        if self.down:
            raise issues.Unavailable("forgejo down")

    def label_ids(self):
        self._hit("labels")
        return dict(self.labels)

    def open_issues(self):
        self._hit("open")
        return [i for i in self.issues if i["state"] == "open"]

    def closed_since(self, since):
        self._hit("closed")
        return [i for i in self.issues if i["state"] == "closed" and i["closed_at"] >= since]

    def create(self, title, body, label_ids):
        self._hit("create")
        issue = {"number": 100 + len(self.issues), "title": title, "body": body, "labels": label_ids,
                 "state": "open", "created_at": self.now, "closed_at": None, "comments": []}
        self.issues.append(issue)
        return issue

    def comment(self, number, body):
        self._hit("comment")
        next(i for i in self.issues if i["number"] == number)["comments"].append(body)

    def close(self, number, at):
        issue = next(i for i in self.issues if i["number"] == number)
        issue.update(state="closed", closed_at=at)


class Clock:
    def __init__(self):
        self.now = T0

    def __call__(self):
        return self.now


class FilerTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.clock = Clock()
        self.forgejo = FakeForgejo()
        self.forgejo.now = T0
        self.filer = self.make()

    def make(self):
        return issues.Filer(self.forgejo, issues.Switches(os.path.join(self.dir, "switches.json")),
                            issues.Ledger(os.path.join(self.dir, "ledger.json")), clock=self.clock)

    def at(self, seconds):
        self.clock.now = T0 + seconds
        self.forgejo.now = self.clock.now

    def on(self, *names):
        for n in names:
            self.filer.switches.set(n, True, by="admin")

    # --- who can file ---

    def test_a_warning_files_nothing_and_asks_forgejo_nothing(self):
        self.on("DiskOnFire")
        self.assertEqual(self.filer.handle(payload(severity="warning")), "not_critical")
        self.assertEqual(self.forgejo.calls, [])

    def test_every_alert_is_off_until_switched_on(self):
        self.assertEqual(self.filer.handle(payload()), "off")
        self.assertEqual(self.forgejo.calls, [])

    def test_a_critical_alert_switched_on_files_one_broken_issue(self):
        self.on("DiskOnFire")
        self.assertEqual(self.filer.handle(payload()), "filed")
        (issue,) = self.forgejo.issues
        self.assertTrue(issue["title"].endswith("[alert: DiskOnFire]"))
        self.assertEqual(issue["labels"], [self.forgejo.labels["broken"]])

    def test_the_alert_label_is_added_when_the_repo_has_it(self):
        self.forgejo.labels = {"broken": 3, "alert": 9}
        self.on("DiskOnFire")
        self.filer.handle(payload())
        self.assertEqual(sorted(self.forgejo.issues[0]["labels"]), [3, 9])

    def test_without_a_broken_label_nothing_is_filed(self):
        self.forgejo.labels = {"incident": 1}
        self.on("DiskOnFire")
        self.assertEqual(self.filer.handle(payload()), "failed")
        self.assertEqual(self.forgejo.issues, [])

    def test_switching_off_stops_filing(self):
        self.on("DiskOnFire")
        self.filer.switches.set("DiskOnFire", False, by="admin")
        self.assertEqual(self.filer.handle(payload()), "off")

    # --- one issue per alertname ---

    def test_an_open_issue_gets_no_second_issue_and_no_comment_within_6h(self):
        self.on("DiskOnFire")
        self.filer.handle(payload())
        self.at(5 * HOUR)
        self.assertEqual(self.filer.handle(payload()), "quiet")
        self.assertEqual(len(self.forgejo.issues), 1)
        self.assertEqual(self.forgejo.issues[0]["comments"], [])

    def test_still_firing_after_6h_comments_once_per_6h(self):
        self.on("DiskOnFire")
        self.filer.handle(payload())
        self.at(6 * HOUR + 1)
        self.assertEqual(self.filer.handle(payload()), "commented")
        self.at(7 * HOUR)
        self.assertEqual(self.filer.handle(payload()), "quiet")
        self.at(12 * HOUR + 2)
        self.assertEqual(self.filer.handle(payload()), "commented")
        comments = self.forgejo.issues[0]["comments"]
        self.assertEqual(len(comments), 2)
        self.assertIn("still firing", comments[0])
        self.assertEqual(len(self.forgejo.issues), 1)

    def test_an_open_issue_the_ledger_does_not_know_is_found_by_its_marker(self):
        self.forgejo.issues.append({"number": 7, "title": "Disk on fire [alert: DiskOnFire]", "state": "open",
                                    "created_at": T0 - 10 * HOUR, "closed_at": None, "comments": []})
        self.on("DiskOnFire")
        self.assertEqual(self.filer.handle(payload()), "commented")
        self.assertEqual(len(self.forgejo.issues), 1)

    def test_an_issue_for_a_longer_alertname_does_not_count(self):
        self.forgejo.issues.append({"number": 7, "title": "x [alert: DiskOnFireAgain]", "state": "open",
                                    "created_at": T0, "closed_at": None, "comments": []})
        self.on("DiskOnFire")
        self.assertEqual(self.filer.handle(payload()), "filed")

    def test_nothing_is_filed_within_6h_of_a_close(self):
        self.on("DiskOnFire")
        self.filer.handle(payload())
        self.forgejo.close(100, T0 + HOUR)
        self.at(6 * HOUR)
        self.assertEqual(self.filer.handle(payload()), "closed_recently")
        self.at(7 * HOUR + 1)
        self.assertEqual(self.filer.handle(payload()), "filed")
        self.assertEqual(len(self.forgejo.issues), 2)

    # --- resolve ---

    def test_a_resolve_comments_once_with_when_and_leaves_the_issue_open(self):
        self.on("DiskOnFire")
        self.filer.handle(payload())
        self.at(HOUR)
        self.assertEqual(self.filer.handle(payload(status="resolved")), "resolved")
        self.assertEqual(self.filer.handle(payload(status="resolved")), "quiet")
        issue = self.forgejo.issues[0]
        self.assertEqual(issue["state"], "open")
        (comment,) = issue["comments"]
        self.assertIn("resolved", comment)
        self.assertIn("2026-12-09 11:30 UTC", comment)

    def test_firing_again_then_resolving_again_comments_again(self):
        self.on("DiskOnFire")
        self.filer.handle(payload())
        self.at(HOUR)
        self.filer.handle(payload(status="resolved"))
        self.at(2 * HOUR)
        self.assertEqual(self.filer.handle(payload()), "quiet")
        self.at(3 * HOUR)
        self.assertEqual(self.filer.handle(payload(status="resolved")), "resolved")
        self.assertEqual(len(self.forgejo.issues[0]["comments"]), 2)

    def test_a_resolve_without_an_open_issue_does_nothing(self):
        self.on("DiskOnFire")
        self.assertEqual(self.filer.handle(payload(status="resolved")), "no_issue")
        self.assertNotIn("create", self.forgejo.calls)

    # --- cap ---

    def test_at_most_5_new_issues_an_hour_across_alerts(self):
        names = ["Alert%d" % i for i in range(7)]
        self.on(*names)
        with self.assertLogs("notify-issues", "WARNING") as logs:
            results = [self.filer.handle(payload(n)) for n in names]
        self.assertEqual(results, ["filed"] * 5 + ["capped"] * 2)
        self.assertIn("Alert5", "\n".join(logs.output))
        self.at(HOUR + 1)
        self.assertEqual(self.filer.handle(payload("Alert5")), "filed")

    def test_the_cap_survives_a_restart(self):
        names = ["Alert%d" % i for i in range(6)]
        self.on(*names)
        for n in names[:5]:
            self.filer.handle(payload(n))
        self.filer = self.make()
        self.assertEqual(self.filer.handle(payload("Alert5")), "capped")

    # --- failures ---

    def test_forgejo_down_is_failed_not_a_crash(self):
        self.on("DiskOnFire")
        self.forgejo.down = True
        self.assertEqual(self.filer.handle(payload()), "failed")

    def test_switches_and_comment_times_survive_a_restart(self):
        self.on("DiskOnFire")
        self.filer.handle(payload())
        self.filer = self.make()
        self.assertTrue(self.filer.switches.on("DiskOnFire"))
        self.at(HOUR)
        self.assertEqual(self.filer.handle(payload()), "quiet")

    # --- dry run ---

    def test_dry_run_returns_the_issue_without_calling_forgejo(self):
        out = self.filer.dry_run(payload())
        self.assertEqual(self.forgejo.calls, [])
        self.assertEqual(out["alertname"], "DiskOnFire")
        self.assertFalse(out["enabled"])
        self.assertTrue(out["critical"])
        self.assertIn("off", out["decision"])
        self.assertTrue(out["issue"]["title"].endswith("[alert: DiskOnFire]"))
        self.assertEqual(out["issue"]["labels"], ["broken", "alert"])

    def test_dry_run_of_a_warning_says_it_never_files(self):
        out = self.filer.dry_run(payload(severity="warning"))
        self.assertFalse(out["critical"])
        self.assertIn("critical", out["decision"])

    def test_dry_run_reports_the_cap(self):
        names = ["Alert%d" % i for i in range(6)]
        self.on(*names)
        for n in names[:5]:
            self.filer.handle(payload(n))
        out = self.filer.dry_run(payload("Alert5"))
        self.assertEqual(out["filed_last_hour"], 5)
        self.assertIn("cap", out["decision"])


class RenderTest(unittest.TestCase):
    def test_body_holds_what_the_fixer_needs(self):
        issue = issues.render(payload(alerts=[alert(), alert(instance="10.0.20.6:9100")]))
        body = issue["body"]
        for needle in ("DiskOnFire", "critical", "DiskOnFire on node1", "The disk is on fire.",
                       "docs/runbooks/disk.md", "2026-12-09T10:00:00Z", "instance=10.0.20.5:9100",
                       "http://prometheus-server:9090/graph?g0.expr=disk_on_fire", "Alerts in the group: 2"):
            self.assertIn(needle, body)
        self.assertEqual(issue["title"], "DiskOnFire on node1 [alert: DiskOnFire]")

    def test_emails_public_ips_and_people_are_dropped(self):
        a = alert(instance="81.2.69.142:443", owner_email="someone@example.com", recipient="personname",
                  api_token="abc", node="k8s-node1", lan="192.168.1.20")
        a["annotations"]["description"] = "Mail bob@example.com about it."
        a["annotations"]["summary"] = "Disk on fire at 2a00:1450:4009:81c::200e"
        issue = issues.render(payload(alerts=[a]))
        text = issue["title"] + issue["body"]
        for gone in ("81.2.69.142", "someone@example.com", "bob@example.com", "personname", "api_token", "2a00:1450"):
            self.assertNotIn(gone, text)
        self.assertIn("node=k8s-node1", text)
        self.assertIn("lan=192.168.1.20", text)
        self.assertEqual(issue["title"], "DiskOnFire is firing [alert: DiskOnFire]")

    def test_a_long_summary_titles_with_its_first_sentence(self):
        a = alert()
        a["annotations"]["summary"] = ("CVE-1 is on the known-exploited list and runs in 5 namespaces. "
                                       "Run `kubectl get vulnerabilityreports -A` to list them.")
        self.assertEqual(issues.render(payload(alerts=[a]))["title"],
                         "CVE-1 is on the known-exploited list and runs in 5 namespaces. [alert: DiskOnFire]")
        a["annotations"]["summary"] = "word " * 60
        title = issues.render(payload(alerts=[a]))["title"]
        self.assertLessEqual(len(title), 125 + len(" [alert: DiskOnFire]"))
        self.assertTrue(title.endswith("word… [alert: DiskOnFire]"))

    def test_mentions_cannot_ping_anyone(self):
        a = alert()
        a["annotations"]["description"] = "ping @viktor now"
        self.assertNotIn("@viktor", issues.render(payload(alerts=[a]))["body"])

    def test_safe(self):
        self.assertTrue(issues.safe("10.0.20.5:9100"))
        self.assertTrue(issues.safe("::1"))
        self.assertTrue(issues.safe("12:30:00"))
        self.assertFalse(issues.safe("8.8.8.8"))
        self.assertFalse(issues.safe("a.b@c.io"))


class SwitchesTest(unittest.TestCase):
    def test_saved_privately_and_read_back(self):
        path = os.path.join(tempfile.mkdtemp(), "s.json")
        s = issues.Switches(path)
        s.set("DiskOnFire", True, by="admin")
        self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
        self.assertEqual(issues.Switches(path).names(), ["DiskOnFire"])
        with open(path) as f:
            self.assertEqual(json.load(f)["DiskOnFire"]["by"], "admin")


if __name__ == "__main__":
    unittest.main()
