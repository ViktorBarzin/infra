#!/usr/bin/env python3
"""Tests for gtfs_interchanges.py.

Run: cd stacks/osm_routing/files && python3 -m unittest gtfs_interchanges_test
"""
import csv
import io
import tempfile
import unittest
import zipfile
from pathlib import Path

import gtfs_interchanges as g

FEED: dict[str, str] = {
    "agency.txt": "agency_id,agency_name,agency_url,agency_timezone\nA,Agency,https://example.org,Europe/London\n",
    "stops.txt": (
        "stop_id,stop_name,stop_lat,stop_lon,location_type,parent_station\n"
        "940GZZLUEUS,Euston,51.528,-0.133,1,\n"
        "9400ZZLUEUS1,Euston Victoria NB,51.528,-0.133,0,940GZZLUEUS\n"
        "9400ZZLUEUS2,Euston Northern NB,51.528,-0.133,0,940GZZLUEUS\n"
        "9400ZZLUEUS6,Euston Victoria SB,51.528,-0.133,0,940GZZLUEUS\n"
        "9400ZZLUEUS3,Euston Northern SB,51.528,-0.133,0,940GZZLUEUS\n"
        "9400ZZLUKSX2,King's Cross Victoria SB,51.530,-0.124,0,940GZZLUKSX\n"
        "9400ZZLUKSX5,King's Cross Northern SB,51.530,-0.124,0,940GZZLUKSX\n"
    ),
    "trips.txt": "route_id,service_id,trip_id\nR1,weekday,T1\n",
}

# TfL's station topology, cut down to the columns the script reads.
STATIONDATA: dict[str, str] = {
    "Platforms.csv": (
        "UniqueId,StationUniqueId,PlatformNumber,CardinalDirection,PlatformNaptanCode,FriendlyName\n"
        "HUBEUS-Plat03-NB-northern,HUBEUS,3,Northbound,9400ZZLUEUS2,Northbound Platform 3\n"
        "HUBEUS-Plat04-NB-victoria,HUBEUS,4,Northbound,9400ZZLUEUS1,Northbound Platform 4\n"
        "HUBEUS-Plat05-SB-victoria,HUBEUS,5,Southbound,9400ZZLUEUS6,Southbound Platform 5\n"
        "HUBEUS-Plat06-SB-northern,HUBEUS,6,Southbound,9400ZZLUEUS3,Southbound Platform 6\n"
        "HUBEUS-Plat09-NB-national-rail,HUBEUS,9,Northbound,,Northbound Platform 9\n"
        "HUBEUS-Plat10-NB-national-rail,HUBEUS,10,Northbound,,Northbound Platform 10\n"
        "HUBKGX-Plat01-WB-circle,HUBKGX,1,Westbound,9400ZZLUKSX3,Westbound Platform 1\n"
        "HUBKGX-Plat02-EB-circle,HUBKGX,2,Eastbound,9400ZZLUKSX3,Eastbound Platform 2\n"
        "HUBKGX-Plat04-SB-victoria,HUBKGX,4,Southbound,9400ZZLUKSX2,Southbound Platform 4\n"
        "HUBKGX-Plat08-SB-northern,HUBKGX,8,Southbound,9400ZZLUKSX5,Southbound Platform 8\n"
        "940GZZLUCKS-Plat01-WB-piccadilly,940GZZLUCKS,1,Westbound,9400ZZLUCKS1,Westbound Platform 1\n"
        "940GZZLUCKS-Plat03-WB-piccadilly,940GZZLUCKS,3,Westbound,9400ZZLUCKS2,Westbound Platform 3\n"
    ),
    "SameLevelPaths.csv": (
        "From,To\n"
        # Two cross-platform interchanges at Euston, each listed both ways.
        "HUBEUS-Plat03-NB-northern,HUBEUS-Plat04-NB-victoria\n"
        "HUBEUS-Plat04-NB-victoria,HUBEUS-Plat03-NB-northern\n"
        "HUBEUS-Plat05-SB-victoria,HUBEUS-Plat06-SB-northern\n"
        "HUBEUS-Plat06-SB-northern,HUBEUS-Plat05-SB-victoria\n"
        # Platforms with no NaPTAN code are not in the BODS feed.
        "HUBEUS-Plat09-NB-national-rail,HUBEUS-Plat10-NB-national-rail\n"
        # Two platforms that share one NaPTAN code are one GTFS stop.
        "HUBKGX-Plat01-WB-circle,HUBKGX-Plat02-EB-circle\n"
        # Platforms the feed does not have.
        "940GZZLUCKS-Plat01-WB-piccadilly,940GZZLUCKS-Plat03-WB-piccadilly\n"
        # A path to a point that is not a platform, such as a ticket hall.
        "HUBEUS-Plat04-NB-victoria,HUBEUS-1000077-BookH-11\n"
    ),
}


def write_zip(path: Path, files: dict[str, str], bom: bool = False) -> None:
    with zipfile.ZipFile(path, "w") as z:
        for name, text in files.items():
            z.writestr(name, ("﻿" if bom else "") + text)


def transfers(path: Path) -> list[dict[str, str]]:
    with zipfile.ZipFile(path) as z:
        return list(csv.DictReader(io.StringIO(z.read("transfers.txt").decode("utf-8"))))


class AddInterchangesTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.feed = self.dir / "weekday.zip"
        self.stationdata = self.dir / "tfl-stationdata.zip"
        self.dst = self.dir / "london-gtfs.zip"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_adds_a_transfer_each_way_for_each_cross_platform_interchange(self) -> None:
        write_zip(self.feed, FEED)
        write_zip(self.stationdata, STATIONDATA)
        added = g.add_interchanges(self.feed, self.stationdata, self.dst)
        rows = transfers(self.dst)
        self.assertEqual(
            sorted((r["from_stop_id"], r["to_stop_id"]) for r in rows),
            [
                ("9400ZZLUEUS1", "9400ZZLUEUS2"),
                ("9400ZZLUEUS2", "9400ZZLUEUS1"),
                ("9400ZZLUEUS3", "9400ZZLUEUS6"),
                ("9400ZZLUEUS6", "9400ZZLUEUS3"),
            ],
        )
        self.assertEqual(added, 4)

    def test_a_transfer_takes_the_cross_platform_time(self) -> None:
        write_zip(self.feed, FEED)
        write_zip(self.stationdata, STATIONDATA)
        g.add_interchanges(self.feed, self.stationdata, self.dst)
        for row in transfers(self.dst):
            # transfer_type 2: a minimum transfer time, which OTP uses as the
            # transfer's time when MinimumTransferTimeIsDefinitive is on.
            self.assertEqual(row["transfer_type"], "2")
            self.assertEqual(row["min_transfer_time"], str(g.CROSS_PLATFORM_SECONDS))

    def test_copies_the_other_files_unchanged(self) -> None:
        write_zip(self.feed, FEED)
        write_zip(self.stationdata, STATIONDATA)
        g.add_interchanges(self.feed, self.stationdata, self.dst)
        with zipfile.ZipFile(self.dst) as z:
            self.assertEqual(sorted(z.namelist()), ["agency.txt", "stops.txt", "transfers.txt", "trips.txt"])
            for name, text in FEED.items():
                self.assertEqual(z.read(name).decode("utf-8"), text)

    def test_keeps_the_feed_s_own_transfers_and_their_columns(self) -> None:
        feed = dict(FEED)
        feed["transfers.txt"] = (
            "from_stop_id,to_stop_id,transfer_type,min_transfer_time,from_route_id\n"
            "9400ZZLUEUS1,9400ZZLUEUS2,2,240,\n"
            "9400ZZLUKSX2,9400ZZLUKSX5,0,,R1\n"
        )
        write_zip(self.feed, feed)
        write_zip(self.stationdata, STATIONDATA)
        added = g.add_interchanges(self.feed, self.stationdata, self.dst)
        rows = transfers(self.dst)
        # The feed's own Euston row wins over TfL's for the same two stops.
        self.assertEqual(added, 3)
        self.assertEqual(rows[0], {
            "from_stop_id": "9400ZZLUEUS1",
            "to_stop_id": "9400ZZLUEUS2",
            "transfer_type": "2",
            "min_transfer_time": "240",
            "from_route_id": "",
        })
        self.assertEqual(rows[1]["from_route_id"], "R1")
        self.assertEqual(
            sorted((r["from_stop_id"], r["to_stop_id"], r["from_route_id"]) for r in rows[2:]),
            [
                ("9400ZZLUEUS2", "9400ZZLUEUS1", ""),
                ("9400ZZLUEUS3", "9400ZZLUEUS6", ""),
                ("9400ZZLUEUS6", "9400ZZLUEUS3", ""),
            ],
        )

    def test_reads_files_with_a_byte_order_mark(self) -> None:
        write_zip(self.feed, FEED, bom=True)
        write_zip(self.stationdata, STATIONDATA, bom=True)
        self.assertEqual(g.add_interchanges(self.feed, self.stationdata, self.dst), 4)


class MainTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.feed = self.dir / "weekday.zip"
        self.stationdata = self.dir / "tfl-stationdata.zip"
        self.dst = self.dir / "london-gtfs.zip"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_writes_the_feed_with_its_interchanges(self) -> None:
        write_zip(self.feed, FEED)
        write_zip(self.stationdata, STATIONDATA)
        self.assertEqual(g.main([str(self.feed), str(self.stationdata), str(self.dst)]), 0)
        self.assertEqual(len(transfers(self.dst)), 4)

    def test_no_interchange_found_fails_and_writes_nothing(self) -> None:
        # A TfL file with no platform the feed knows means its format or the
        # feed's stop codes changed: a build without interchanges would make
        # every change at Euston and its kind slower again without a word.
        write_zip(self.feed, FEED)
        data = dict(STATIONDATA)
        data["SameLevelPaths.csv"] = "From,To\nHUBEUS-Plat09-NB-national-rail,HUBEUS-Plat10-NB-national-rail\n"
        write_zip(self.stationdata, data)
        self.assertEqual(g.main([str(self.feed), str(self.stationdata), str(self.dst)]), 1)
        self.assertFalse(self.dst.exists())
        self.assertEqual(sorted(p.name for p in self.dir.iterdir()), ["tfl-stationdata.zip", "weekday.zip"])


if __name__ == "__main__":
    unittest.main()
