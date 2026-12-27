"""Unit tests for nvr_log_archive.py.

Run with: cd infra/stacks/vermont-access/files && python3 -m unittest test_nvr_log_archive
"""
import datetime
import importlib.util
import re
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).parent
sys.path.insert(0, str(HERE))
_spec = importlib.util.spec_from_file_location("nvr_log_archive", HERE / "nvr_log_archive.py")
nla = importlib.util.module_from_spec(_spec)
sys.modules["nvr_log_archive"] = nla
_spec.loader.exec_module(nla)

# Trimmed from a live answer of the NVR (DS-7632NXI-K2, 2026-12-27).
ANSWER = """<?xml version="1.0" encoding="UTF-8" ?>
<CMSearchResult version="1.0" xmlns="http://www.hikvision.com/ver20/XMLSchema">
<searchID>{a168041a-fe9a-4532-af04-a1bafcbe9b21}</searchID>
<responseStatus>true</responseStatus>
<responseStatusStrg>{status}</responseStatusStrg>
<numOfMatches>2</numOfMatches>
<matchList>
<searchMatchItem>
<logDescriptor>
<metaId>log.hikvision.com/Operation/remoteLogin</metaId>
<StartDateTime>2026-12-26T12:36:25Z</StartDateTime>
<paraType></paraType>
<userName>owners</userName>
<ipAddress>62.176.70.190</ipAddress>
</logDescriptor>
</searchMatchItem>
<searchMatchItem>
<logDescriptor>
<metaId>log.hikvision.com/Operation/remotePlayByTime/7</metaId>
<StartDateTime>2026-12-26T13:29:54Z</StartDateTime>
<localID>D7</localID>
<localId>D7</localId>
<paraType></paraType>
<userName>owners</userName>
<ipAddress>149.62.209.77</ipAddress>
<additionInformation>Playback mode: By Time</additionInformation>
</logDescriptor>
</searchMatchItem>
</matchList>
</CMSearchResult>
"""

EMPTY = """<?xml version="1.0" encoding="UTF-8" ?>
<CMSearchResult version="1.0" xmlns="http://www.hikvision.com/ver20/XMLSchema">
<searchID>{x}</searchID><responseStatus>true</responseStatus>
<responseStatusStrg>NO MATCHES</responseStatusStrg><numOfMatches>0</numOfMatches>
</CMSearchResult>
"""


class ParseTests(unittest.TestCase):
    def test_entries_keep_every_field_and_the_more_flag(self):
        entries, more = nla.parse_search(ANSWER.replace("{status}", "MORE"))
        self.assertTrue(more)
        self.assertEqual(len(entries), 2)
        self.assertEqual(entries[0], {
            "metaId": "log.hikvision.com/Operation/remoteLogin",
            "StartDateTime": "2026-12-26T12:36:25Z", "paraType": "",
            "userName": "owners", "ipAddress": "62.176.70.190"})
        self.assertEqual(entries[1]["additionInformation"], "Playback mode: By Time")

    def test_last_page(self):
        self.assertFalse(nla.parse_search(ANSWER.replace("{status}", "OK"))[1])

    def test_no_matches(self):
        self.assertEqual(nla.parse_search(EMPTY), ([], False))


class RowTests(unittest.TestCase):
    def test_columns_come_from_the_entry(self):
        entries, _ = nla.parse_search(ANSWER.replace("{status}", "OK"))
        login, play = nla.log_rows(entries)
        self.assertEqual(
            {k: login[k] for k in ("time", "log_type", "kind", "channel", "user", "ip")},
            {"time": "2026-12-26 12:36:25", "log_type": "Operation", "kind": "remoteLogin",
             "channel": None, "user": "owners", "ip": "62.176.70.190"})
        self.assertEqual((play["kind"], play["channel"]), ("remotePlayByTime", 7))
        self.assertEqual(login["entry"], entries[0])

    def test_key_is_the_panel_archive_key_on_device_150(self):
        entries, _ = nla.parse_search(ANSWER.replace("{status}", "OK"))
        same = dict(entries[0])
        rows = nla.log_rows([entries[0], same])
        expected = nla.aa.keyed_rows(150, [entries[0], same])
        self.assertEqual([r["key"] for r in rows], [r["key"] for r in expected])
        self.assertNotEqual(rows[0]["key"], rows[1]["key"])

    def test_empty_fields_become_null(self):
        row = nla.log_rows([{"metaId": "log.hikvision.com/Exception/diskError",
                             "StartDateTime": "2026-12-26T01:02:03Z", "userName": "", "ipAddress": ""}])[0]
        self.assertEqual((row["log_type"], row["kind"], row["user"], row["ip"]),
                         ("Exception", "diskError", None, None))


class PagingTests(unittest.TestCase):
    def fake_nvr(self, per_day):
        """per_day: {date string: number of entries}; pages of 64 like the NVR."""
        calls = []

        def post(body):
            day = re.search(r"<startTime>(\d{4}-\d\d-\d\d)T00:00:00Z</startTime>", body).group(1)
            self.assertIn(f"<endTime>{day}T23:59:59Z</endTime>", body)
            sid = re.search(r"<searchID>([^<]+)</searchID>", body).group(1)
            pos = int(re.search(r"<searchResultPostion>(\d+)</searchResultPostion>", body).group(1))
            meta = re.search(r"<metaId>([^<]+)</metaId>", body).group(1)
            calls.append((day, pos, sid, meta))
            n = per_day.get(day, 0)
            items = "".join(
                f"<searchMatchItem><logDescriptor><metaId>log.hikvision.com/Exception/illlegealAccess</metaId>"
                f"<StartDateTime>{day}T00:00:{i % 60:02d}Z</StartDateTime><ipAddress>1.2.3.{i}</ipAddress>"
                f"</logDescriptor></searchMatchItem>" for i in range(pos, min(pos + 64, n)))
            status = "MORE" if pos + 64 < n else ("OK" if n else "NO MATCHES")
            return (f'<CMSearchResult xmlns="http://www.hikvision.com/ver20/XMLSchema">'
                    f"<responseStatusStrg>{status}</responseStatusStrg><matchList>{items}</matchList>"
                    f"</CMSearchResult>")
        return post, calls

    def test_one_day_per_search_paged_by_position(self):
        post, calls = self.fake_nvr({"2026-12-25": 130, "2026-12-26": 3})
        got = nla.pull_log(post, "Exception", nla.days("2026-12-25", "2026-12-27"))
        self.assertEqual(len(got), 133)
        self.assertEqual([(c[0], c[1]) for c in calls],
                         [("2026-12-25", 0), ("2026-12-25", 64), ("2026-12-25", 128),
                          ("2026-12-26", 0), ("2026-12-27", 0)])
        self.assertTrue(all(c[3] == "log.std-cgi.com/Exception" for c in calls))
        # One search per day, kept across its pages.
        self.assertEqual(len({c[2] for c in calls[:3]}), 1)
        self.assertNotEqual(calls[0][2], calls[3][2])

    def test_runaway_paging_raises(self):
        def post(body):
            return ('<CMSearchResult><responseStatusStrg>MORE</responseStatusStrg><matchList>'
                    '<searchMatchItem><logDescriptor><metaId>a/b/c</metaId></logDescriptor>'
                    '</searchMatchItem></matchList></CMSearchResult>')
        with self.assertRaises(RuntimeError):
            nla.pull_log(post, "Operation", ["2026-12-26"], max_pages=5)


class DaysTests(unittest.TestCase):
    def test_inclusive_range(self):
        self.assertEqual(nla.days("2026-12-30", "2027-01-01"), ["2026-12-30", "2026-12-31", "2027-01-01"])

    def test_first_run_start(self):
        self.assertEqual(nla.first_day(None, "2026-12-27", initial_days=31), "2026-11-26")

    def test_later_runs_start_overlap_days_before_the_newest_entry(self):
        self.assertEqual(nla.first_day(datetime.date(2026, 12, 26), "2026-12-27", overlap_days=1), "2026-12-25")


class MetricsTests(unittest.TestCase):
    def test_metrics_text(self):
        results = {
            "Operation": {"up": 1, "pulled": 300, "inserted": 120, "gap": 0, "newest": 1766800000},
            "Exception": {"up": 0, "pulled": 0, "inserted": 0, "gap": 0, "newest": None},
        }
        text = nla.metrics_text(results, now=1766810000)
        self.assertIn('vermont_nvr_log_up{log_type="Operation"} 1\n', text)
        self.assertIn('vermont_nvr_log_up{log_type="Exception"} 0\n', text)
        self.assertIn('vermont_nvr_log_inserted_entries{log_type="Operation"} 120\n', text)
        self.assertIn('vermont_nvr_log_gap{log_type="Operation"} 0\n', text)
        self.assertIn('vermont_nvr_log_newest_entry_timestamp_seconds{log_type="Operation"} 1766800000\n', text)
        self.assertNotIn('vermont_nvr_log_newest_entry_timestamp_seconds{log_type="Exception"}', text)
        self.assertIn("vermont_nvr_log_last_run_timestamp_seconds 1766810000\n", text)
        self.assertTrue(text.endswith("\n"))


if __name__ == "__main__":
    unittest.main()
