"""stacks/uptime-kuma/modules/uptime-kuma/files/interval_floor.py against a fake Kuma API.

Run by tests/uptime-kuma.test.sh, or alone:
python3 -I tests/uptime-kuma/interval_floor_test.py
"""

import enum
import importlib.util
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "stacks" / "uptime-kuma" / "modules" / "uptime-kuma" / "files" / "interval_floor.py"
_spec = importlib.util.spec_from_file_location("interval_floor", SCRIPT)
floor = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(floor)


class MonitorType(str, enum.Enum):
    """The values uptime_kuma_api's MonitorType uses."""
    HTTP = "http"
    PORT = "port"
    PUSH = "push"
    PING = "ping"


class FakeApi:
    def __init__(self, monitors):
        self.monitors = {m["id"]: dict(m) for m in monitors}
        self.edits = []

    def get_monitors(self):
        return [dict(m) for m in self.monitors.values()]

    def edit_monitor(self, id_, **kwargs):
        self.edits.append((id_, kwargs))
        self.monitors[id_].update(kwargs)


def mon(id_, name, interval, type_=MonitorType.HTTP, active=True):
    return {"id": id_, "name": name, "interval": interval, "type": type_, "active": active, "retryInterval": 60}


def run(api, keep=(), owned=()):
    lines = []
    raised = floor.apply_interval_floor(
        api, api.get_monitors(), keep_names=set(keep), owned_names=set(owned),
        log=lines.append, pause=0,
    )
    return raised, lines


class IntervalFloorTest(unittest.TestCase):
    def test_floor_is_600(self):
        self.assertEqual(floor.FLOOR, 600)

    def test_raises_fast_hand_made_monitors_only_interval(self):
        api = FakeApi([mon(1, "Grafana", 300), mon(2, "ha-sofia-public", 30, MonitorType.HTTP),
                       mon(3, "PVE NFS (2049)", 30, MonitorType.PORT)])
        raised, lines = run(api)
        self.assertEqual(raised, 3)
        self.assertEqual(api.edits, [(1, {"interval": 600}), (2, {"interval": 600}), (3, {"interval": 600})])
        self.assertTrue(any("Grafana" in l and "300" in l and "600" in l for l in lines))

    def test_leaves_monitors_at_or_above_floor(self):
        api = FakeApi([mon(1, "a", 600), mon(2, "b", 1800), mon(3, "c", 9000)])
        self.assertEqual(run(api)[0], 0)
        self.assertEqual(api.edits, [])

    def test_skips_push_monitors(self):
        api = FakeApi([mon(1, "Email Roundtrip E2E", 60, MonitorType.PUSH), mon(2, "raw push", 60, "push")])
        self.assertEqual(run(api)[0], 0)

    def test_skips_paused_monitors_so_they_stay_paused(self):
        api = FakeApi([mon(1, "Repowise API", 60, active=False), mon(2, "HackMD", 300, active=0)])
        self.assertEqual(run(api)[0], 0)
        self.assertEqual(api.edits, [])

    def test_skips_allowlisted_names(self):
        api = FakeApi([mon(1, "Mail SMTP (port 25 external)", 60, MonitorType.PORT), mon(2, "Tuya-Bridge", 120)])
        self.assertEqual(run(api, keep={"Mail SMTP (port 25 external)", "Tuya-Bridge"})[0], 0)

    def test_skips_monitors_a_sync_owns(self):
        api = FakeApi([mon(1, "Redis", 60), mon(2, "[Internal] wealth worker", 300), mon(3, "[External] tv", 300)])
        self.assertEqual(run(api, owned={"Redis"})[0], 0)

    def test_second_run_changes_nothing(self):
        api = FakeApi([mon(1, "Grafana", 300), mon(2, "Tuya-Bridge", 120)])
        self.assertEqual(run(api, keep={"Tuya-Bridge"})[0], 1)
        self.assertEqual(run(api, keep={"Tuya-Bridge"})[0], 0)
        self.assertEqual(len(api.edits), 1)

    def test_warns_when_an_allowlisted_name_matches_no_monitor(self):
        api = FakeApi([mon(1, "Tuya Bridge (renamed)", 120)])
        raised, lines = run(api, keep={"Tuya-Bridge"})
        self.assertEqual(raised, 1)
        self.assertTrue(any(l.startswith("WARN") and "Tuya-Bridge" in l for l in lines))

    def test_ignores_monitor_without_interval(self):
        api = FakeApi([{"id": 1, "name": "odd", "type": "http", "active": True}])
        self.assertEqual(run(api)[0], 0)


if __name__ == "__main__":
    unittest.main()
