#!/usr/bin/env python3
"""Checks stacks/dbaas/modules/dbaas/files/pg-backup-check.py, the weekly
read-only check of pg-cluster-v18's off-host backup copy, against a fake copy
laid out as barman-cloud writes it (base/<id>/backup.info and data.tar.zst,
wals/<tli+log>/<segment>.zst, wals/<tli>.history.zst).
Needs python3 with zstandard. Run: python3 tests/pg-backup-check.test.py
"""
import importlib.util
import io
import os
import tarfile
import tempfile
import unittest
from pathlib import Path

import zstandard

HERE = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location(
    "check", HERE / "stacks/dbaas/modules/dbaas/files/pg-backup-check.py")
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

SEG = 16 * 1024 * 1024
T0 = 1798600000  # base end time (epoch)


def zst(data):
    return zstandard.ZstdCompressor().compress(data)


class FakeCopy:
    """A copy with one DONE base on timeline 27, beginning in segment 64/87."""

    def __init__(self, root):
        self.root = Path(root)
        (self.root / "wals").mkdir(parents=True)

    def base(self, bid, begin_wal, end_wal, end_time, status="DONE", members=None, corrupt=False):
        d = self.root / "base" / bid
        d.mkdir(parents=True)
        end_iso = check.dt.datetime.fromtimestamp(end_time, check.dt.timezone.utc)
        (d / "backup.info").write_text(
            f"backup_label='START WAL LOCATION: x'\nbegin_wal={begin_wal}\n"
            f"end_time={end_iso.strftime('%Y-%m-%d %H:%M:%S.%f+00:00')}\n"
            f"end_wal={end_wal}\nstatus={status}\ntimeline=27\ncluster_size=100\n")
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w") as tar:
            for name in members or ["./PG_VERSION", "./global/pg_control", "./base/1/1259"]:
                body = b"18\n" if name.endswith("PG_VERSION") else b"x" * 50
                info = tarfile.TarInfo(name)
                info.size = len(body)
                tar.addfile(info, io.BytesIO(body))
        blob = zst(buf.getvalue())
        if corrupt:
            blob = blob[: len(blob) // 2]
        (d / "data.tar.zst").write_bytes(blob)

    def wal(self, name, mtime, size=SEG):
        d = self.root / "wals" / name[:16]
        d.mkdir(exist_ok=True)
        p = d / f"{name}.zst"
        p.write_bytes(zst(b"\0" * size))
        os.utime(p, (mtime, mtime))

    def history(self, tli, text):
        (self.root / "wals" / f"{tli:08X}.history.zst").write_bytes(zst(text.encode()))


def run(root, target):
    lines = []
    try:
        check.check(Path(root), target, lines.append)
        return "pass", lines
    except check.Failed as e:
        return str(e), lines


class Names(unittest.TestCase):
    def test_segment_numbers(self):
        self.assertEqual(check.segno("0000001B0000006400000087"), 0x64 * 256 + 0x87)
        self.assertEqual(check.seg_name(27, 0x64 * 256 + 0x87), "0000001B0000006400000087")
        self.assertEqual(check.lsn_segno("63/EE0000A0"), 0x63 * 256 + 0xEE)

    def test_timeline_per_segment(self):
        hist = check.parse_history("25\t63/7A0000A0\tno recovery target specified\n\n"
                                   "26\t63/EE0000A0\tno recovery target specified\n")
        # Before the first switch: 25; from the switch segment on: the next.
        self.assertEqual(check.timeline_for(0x63 * 256 + 0x79, hist, 27), 25)
        self.assertEqual(check.timeline_for(0x63 * 256 + 0x7A, hist, 27), 26)
        self.assertEqual(check.timeline_for(0x63 * 256 + 0xEE, hist, 27), 27)

    def test_target_from_pushgateway(self):
        doc = {"data": [{"labels": {"job": "mysql-backup"}},
                        {"labels": {"job": "garage-backup"},
                         "backup_last_success_timestamp": {"metrics": [{"value": "1.798282085e+09"}]},
                         "garage_backup_duration_seconds": {"metrics": [{"value": "3545"}]}}]}
        self.assertEqual(check.target_from_pushgateway(doc), 1798282085 - 3545 - 1800)
        self.assertIsNone(check.target_from_pushgateway({"data": [{"labels": {"job": "x"}}]}))
        self.assertIsNone(check.target_from_pushgateway(
            {"data": [{"labels": {"job": "garage-backup"},
                       "garage_backup_duration_seconds": {"metrics": [{"value": "5"}]}}]}))


class Copy(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.c = FakeCopy(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def healthy(self, segs=6):
        self.c.base("20261230T130002", "0000001B0000006400000087", "0000001B0000006400000089", T0)
        for i in range(segs):
            self.c.wal(check.seg_name(27, 0x6487 + i), T0 + 300 * i)

    def test_healthy_copy_passes(self):
        self.healthy()
        verdict, lines = run(self.tmp.name, T0 + 1000)
        self.assertEqual(verdict, "pass")
        self.assertTrue(any("20261230T130002" in l for l in lines), lines)

    def test_wal_gap_before_target_fails(self):
        self.healthy()
        (self.c.root / "wals/0000001B00000064/0000001B000000640000008A.zst").unlink()
        verdict, _ = run(self.tmp.name, T0 + 1000)
        self.assertIn("0000001B000000640000008A", verdict)

    def test_copy_older_than_target_fails(self):
        self.healthy(segs=3)
        verdict, _ = run(self.tmp.name, T0 + 5000)
        self.assertIn("before the target", verdict)

    def test_wal_ending_before_base_end_fails(self):
        self.c.base("b1", "0000001B0000006400000087", "0000001B0000006400000089", T0)
        self.c.wal("0000001B0000006400000087", T0 + 9999)
        verdict, _ = run(self.tmp.name, T0)
        self.assertIn("0000001B0000006400000088", verdict)

    def test_truncated_segment_fails(self):
        self.healthy()
        self.c.wal("0000001B0000006400000088", T0 + 300, size=SEG // 2)
        verdict, _ = run(self.tmp.name, T0 + 1000)
        self.assertIn("0000001B0000006400000088", verdict)

    def test_truncated_base_fails(self):
        self.c.base("b1", "0000001B0000006400000087", "0000001B0000006400000087", T0, corrupt=True)
        self.c.wal("0000001B0000006400000087", T0 + 9999)
        verdict, _ = run(self.tmp.name, T0)
        self.assertIn("data.tar.zst", verdict)

    def test_base_without_pg_control_fails(self):
        self.c.base("b1", "0000001B0000006400000087", "0000001B0000006400000087", T0,
                    members=["./PG_VERSION"])
        self.c.wal("0000001B0000006400000087", T0 + 9999)
        verdict, _ = run(self.tmp.name, T0)
        self.assertIn("global/pg_control", verdict)

    def test_picks_newest_done_base_before_target(self):
        self.healthy()
        self.c.base("failed", "0000001B000000640000008B", "0000001B000000640000008B", T0 + 100,
                    status="FAILED")
        self.c.base("later", "0000001B000000650000000A", "0000001B000000650000000A", T0 + 99999)
        verdict, lines = run(self.tmp.name, T0 + 1000)
        self.assertEqual(verdict, "pass")
        self.assertTrue(any("base 20261230T130002" in l for l in lines), lines)

    def test_no_base_before_target_fails(self):
        self.healthy()
        verdict, _ = run(self.tmp.name, T0 - 10)
        self.assertIn("no DONE base", verdict)

    def test_chain_crosses_a_timeline_switch(self):
        # Base on 26; the switch to 27 is in segment 64/89, which exists on 27.
        self.c.base("b1", "0000001A0000006400000087", "0000001A0000006400000087", T0)
        self.c.history(27, "26\t64/890000A0\tno recovery target specified\n")
        self.c.wal("0000001A0000006400000087", T0)
        self.c.wal("0000001A0000006400000088", T0 + 300)
        self.c.wal("0000001A0000006400000089", T0 + 400)  # the old timeline's partial copy
        self.c.wal("0000001B0000006400000089", T0 + 600)
        self.c.wal("0000001B000000640000008A", T0 + 900)
        self.assertEqual(run(self.tmp.name, T0 + 800)[0], "pass")
        (self.c.root / "wals/0000001B00000064/0000001B0000006400000089.zst").unlink()
        self.assertIn("0000001B0000006400000089", run(self.tmp.name, T0 + 800)[0])


if __name__ == "__main__":
    unittest.main()
