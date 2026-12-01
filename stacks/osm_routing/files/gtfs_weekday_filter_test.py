#!/usr/bin/env python3
"""Tests for gtfs_weekday_filter.py.

Run: cd stacks/osm_routing/files && python3 -m unittest gtfs_weekday_filter_test
"""
import csv
import datetime as dt
import io
import tempfile
import unittest
import zipfile
from pathlib import Path

import gtfs_weekday_filter as f

# 2026-12-01 is a Tuesday.
TUESDAY = dt.date(2026, 12, 1)

FEED: dict[str, str] = {
    "agency.txt": "agency_id,agency_name,agency_url,agency_timezone\nA,Agency,https://example.org,Europe/London\n",
    "feed_info.txt": "feed_publisher_name,feed_publisher_url,feed_lang\nBODS,https://example.org,EN\n",
    "calendar.txt": (
        "service_id,monday,tuesday,wednesday,thursday,friday,saturday,sunday,start_date,end_date\n"
        "weekday,1,1,1,1,1,0,0,20261101,20271101\n"
        "weekend,0,0,0,0,0,1,1,20261101,20271101\n"
        "cancelled,1,1,1,1,1,0,0,20261101,20271101\n"
        "expired,1,1,1,1,1,0,0,20250101,20251231\n"
    ),
    "calendar_dates.txt": (
        "service_id,date,exception_type\n"
        "cancelled,20261201,2\n"
        "extra,20261201,1\n"
        "weekend,20261205,2\n"
    ),
    "routes.txt": (
        "route_id,agency_id,route_short_name,route_type\n"
        "R1,A,Jubilee,1\n"
        "R2,A,N1,3\n"
    ),
    "trips.txt": (
        "route_id,service_id,trip_id,shape_id\n"
        "R1,weekday,T1,SH1\n"
        "R2,weekend,T2,SH2\n"
        "R2,cancelled,T3,SH2\n"
        "R2,expired,T4,SH2\n"
        "R1,extra,T5,\n"
    ),
    "stop_times.txt": (
        "trip_id,arrival_time,departure_time,stop_id,stop_sequence\n"
        "T1,08:00:00,08:00:00,P1,1\n"
        "T1,08:05:00,08:05:00,P2,2\n"
        "T2,09:00:00,09:00:00,P3,1\n"
        "T3,09:00:00,09:00:00,P3,1\n"
        "T4,09:00:00,09:00:00,P3,1\n"
        "T5,10:00:00,10:00:00,P2,1\n"
    ),
    "stops.txt": (
        "stop_id,stop_name,stop_lat,stop_lon,location_type,parent_station\n"
        "S1,Bank,51.51,-0.09,1,\n"
        "P1,Bank platform,51.51,-0.09,0,S1\n"
        "P2,Westminster platform,51.50,-0.12,0,\n"
        "P3,Night bus stop,51.52,-0.10,0,\n"
        "E1,Bank entrance,51.51,-0.09,2,S1\n"
        "B1,Bank boarding area,51.51,-0.09,4,P1\n"
        "B3,Night bus boarding area,51.52,-0.10,4,P3\n"
    ),
    "pathways.txt": (
        "pathway_id,from_stop_id,to_stop_id,pathway_mode,is_bidirectional\n"
        "W1,E1,P1,1,1\n"
        "W2,P1,B1,1,1\n"
        "W3,P3,B3,1,1\n"
    ),
    "shapes.txt": (
        "shape_id,shape_pt_lat,shape_pt_lon,shape_pt_sequence\n"
        "SH1,51.51,-0.09,1\n"
        "SH2,51.52,-0.10,1\n"
    ),
    "transfers.txt": (
        "from_stop_id,to_stop_id,from_trip_id,to_trip_id,transfer_type\n"
        "P1,P2,,,2\n"
        "P1,P3,,,2\n"
        "P2,P2,T1,T5,1\n"
        "P2,P2,T1,T3,1\n"
    ),
    "frequencies.txt": (
        "trip_id,start_time,end_time,headway_secs\n"
        "T1,07:00:00,10:00:00,300\n"
        "T2,07:00:00,10:00:00,600\n"
    ),
}


def write_feed(path: Path, files: dict[str, str], bom: bool = False) -> None:
    with zipfile.ZipFile(path, "w") as z:
        for name, text in files.items():
            z.writestr(name, ("﻿" if bom else "") + text)


def column(path: Path, name: str, col: str) -> list[str]:
    with zipfile.ZipFile(path) as z:
        rows = csv.DictReader(io.StringIO(z.read(name).decode("utf-8")))
        return [row[col] for row in rows]


class NextReferenceDateTest(unittest.TestCase):
    def test_sunday_moves_to_the_coming_tuesday(self) -> None:
        self.assertEqual(f.next_reference_date(dt.date(2026, 11, 29), "tuesday"), TUESDAY)

    def test_the_reference_weekday_itself_is_kept(self) -> None:
        self.assertEqual(f.next_reference_date(TUESDAY, "tuesday"), TUESDAY)

    def test_wednesday_moves_to_the_next_week(self) -> None:
        self.assertEqual(f.next_reference_date(dt.date(2026, 12, 2), "tuesday"), dt.date(2026, 12, 8))

    def test_unknown_weekday_is_refused(self) -> None:
        with self.assertRaises(ValueError):
            f.next_reference_date(TUESDAY, "tues")


class FilterFeedTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.src = self.dir / "in.zip"
        self.dst = self.dir / "out-gtfs.zip"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_keeps_only_trips_running_on_the_date(self) -> None:
        write_feed(self.src, FEED)
        f.filter_feed(self.src, self.dst, TUESDAY)
        # weekday runs; extra is added by calendar_dates; cancelled is removed
        # by calendar_dates; weekend and expired do not run on the date.
        self.assertEqual(column(self.dst, "trips.txt", "trip_id"), ["T1", "T5"])
        self.assertEqual(column(self.dst, "stop_times.txt", "trip_id"), ["T1", "T1", "T5"])

    def test_drops_rows_only_dropped_trips_used(self) -> None:
        write_feed(self.src, FEED)
        f.filter_feed(self.src, self.dst, TUESDAY)
        self.assertEqual(column(self.dst, "routes.txt", "route_id"), ["R1"])
        self.assertEqual(column(self.dst, "shapes.txt", "shape_id"), ["SH1"])
        self.assertEqual(column(self.dst, "calendar.txt", "service_id"), ["weekday"])
        self.assertEqual(column(self.dst, "calendar_dates.txt", "service_id"), ["extra"])
        # Stations and their entrances stay whole, so platforms keep their
        # parent and pathways keep their ends. A boarding area goes with its
        # platform.
        self.assertEqual(column(self.dst, "stops.txt", "stop_id"), ["S1", "P1", "P2", "E1", "B1"])

    def test_drops_transfers_frequencies_and_pathways_to_dropped_rows(self) -> None:
        write_feed(self.src, FEED)
        f.filter_feed(self.src, self.dst, TUESDAY)
        # P3 and T3 are gone, so are the transfers that name them.
        self.assertEqual(column(self.dst, "transfers.txt", "to_stop_id"), ["P2", "P2"])
        self.assertEqual(column(self.dst, "transfers.txt", "to_trip_id"), ["", "T5"])
        self.assertEqual(column(self.dst, "frequencies.txt", "trip_id"), ["T1"])
        self.assertEqual(column(self.dst, "pathways.txt", "pathway_id"), ["W1", "W2"])

    def test_copies_other_files_unchanged(self) -> None:
        write_feed(self.src, FEED)
        f.filter_feed(self.src, self.dst, TUESDAY)
        with zipfile.ZipFile(self.dst) as z:
            for name in ("agency.txt", "feed_info.txt"):
                self.assertEqual(z.read(name).decode("utf-8"), FEED[name])

    def test_returns_the_counts(self) -> None:
        write_feed(self.src, FEED)
        counts = f.filter_feed(self.src, self.dst, TUESDAY)
        self.assertEqual(counts["trips.txt"], 2)
        self.assertEqual(counts["stop_times.txt"], 3)

    def test_reads_files_with_a_byte_order_mark(self) -> None:
        write_feed(self.src, FEED, bom=True)
        f.filter_feed(self.src, self.dst, TUESDAY)
        self.assertEqual(column(self.dst, "trips.txt", "trip_id"), ["T1", "T5"])

    def test_works_without_calendar_or_shapes(self) -> None:
        feed = {k: v for k, v in FEED.items() if k not in ("calendar.txt", "shapes.txt")}
        feed["trips.txt"] = "route_id,service_id,trip_id\nR1,extra,T5\nR2,weekday,T1\n"
        write_feed(self.src, feed)
        f.filter_feed(self.src, self.dst, TUESDAY)
        self.assertEqual(column(self.dst, "trips.txt", "trip_id"), ["T5"])
        with zipfile.ZipFile(self.dst) as z:
            self.assertNotIn("shapes.txt", z.namelist())


class MainTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.src = self.dir / "in.zip"
        self.dst = self.dir / "out-gtfs.zip"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_filters_for_an_explicit_date(self) -> None:
        write_feed(self.src, FEED)
        self.assertEqual(f.main([str(self.src), str(self.dst), "--date", "20261201"]), 0)
        self.assertEqual(column(self.dst, "trips.txt", "trip_id"), ["T1", "T5"])

    def test_no_trips_on_the_date_fails_and_writes_nothing(self) -> None:
        write_feed(self.src, FEED)
        # 2028: every calendar has ended.
        self.assertEqual(f.main([str(self.src), str(self.dst), "--date", "20280104"]), 1)
        self.assertFalse(self.dst.exists())
        self.assertEqual(list(self.dir.iterdir()), [self.src])


if __name__ == "__main__":
    unittest.main()
