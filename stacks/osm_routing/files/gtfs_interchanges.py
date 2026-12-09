#!/usr/bin/env python3
"""Add transfers between TfL's same-level platforms to a GTFS feed.

The BODS London feed has no transfers.txt or pathways.txt, so OTP walks from
one platform of a station to another over OpenStreetMap's paths, stairs and
lifts. Between two platforms on one level that walk comes out at several
minutes, so OTP plans a change elsewhere: Finsbury Park to Bank by the Victoria
line changed at King's Cross with a 367 s walk, where TfL's Journey Planner
changes across the platform at Euston (realestate-crawler bead wm-2bhk).

TfL's station topology (api.tfl.gov.uk/stationdata/tfl-stationdata-detailed.zip,
Open Government Licence) lists the same-level paths between the platforms of a
station, and gives each tube and DLR platform the NaPTAN code that BODS uses as
its stop_id. A same-level path joins a cross-platform interchange between two
lines, and also two platforms of one line: the 2 directions of the Victoria line
at Green Park, or the 2 Northern line branches at Euston. In the file of
December 2026, 40 of the 102 pairs with a code at both ends join two lines and
62 join two platforms of one line. This writes a transfers.txt row each way for
each such pair whose two stops the feed has: transfer_type 2 with
min_transfer_time CROSS_PLATFORM_SECONDS. OTP adds its transferSlack to that, and takes it as the
transfer's time only when the OTP feature MinimumTransferTimeIsDefinitive is on
(otherwise a minimum time can only make a transfer longer).

usage: gtfs_interchanges.py FEED.zip STATIONDATA.zip OUT.zip

OUT.zip appears only when at least one same-level pair was found.
"""
import csv
import io
import os
import shutil
import sys
import zipfile
from collections.abc import Iterator
from pathlib import Path

# Added to OTP's transferSlack (2 min by default) for the time of the change.
CROSS_PLATFORM_SECONDS = 0

TRANSFERS = "transfers.txt"


def _dicts(z: zipfile.ZipFile, name: str) -> Iterator[dict[str, str]]:
    with z.open(name) as raw:
        yield from csv.DictReader(io.TextIOWrapper(raw, encoding="utf-8-sig", newline=""))


def cross_platform_pairs(stationdata: zipfile.ZipFile) -> set[tuple[str, str]]:
    """(from, to) NaPTAN codes of two platforms of one station on one level.

    The two platforms may serve two lines or one line.
    """
    platforms = {
        row["UniqueId"]: (row["StationUniqueId"], row["PlatformNaptanCode"])
        for row in _dicts(stationdata, "Platforms.csv")
    }
    pairs: set[tuple[str, str]] = set()
    for row in _dicts(stationdata, "SameLevelPaths.csv"):
        a, b = platforms.get(row["From"]), platforms.get(row["To"])
        if a is None or b is None or a[0] != b[0]:
            continue
        # A platform without a code is not in BODS (National Rail, Overground,
        # Elizabeth line); two platforms with one code are one stop.
        if a[1] and b[1] and a[1] != b[1]:
            pairs.add((a[1], b[1]))
    return pairs


def _platform_stops(feed: zipfile.ZipFile) -> set[str]:
    return {row["stop_id"] for row in _dicts(feed, "stops.txt") if row.get("location_type", "") in ("", "0")}


def add_interchanges(src: Path, stationdata: Path, dst: Path) -> int:
    """Write to dst the feed at src with its same-level transfers added.

    A transfer the feed already has between the same two stops is kept as it
    is. Returns the number of rows added.
    """
    with zipfile.ZipFile(src) as zin, zipfile.ZipFile(stationdata) as zdata:
        stops = _platform_stops(zin)
        pairs = {p for p in cross_platform_pairs(zdata) if p[0] in stops and p[1] in stops}
        existing: list[dict[str, str]] = []
        header = ["from_stop_id", "to_stop_id", "transfer_type", "min_transfer_time"]
        if TRANSFERS in zin.namelist():
            with zin.open(TRANSFERS) as raw:
                reader = csv.DictReader(io.TextIOWrapper(raw, encoding="utf-8-sig", newline=""))
                existing = list(reader)
                fields = list(reader.fieldnames or [])
            header = fields + [col for col in header if col not in fields]
        taken = {(r.get("from_stop_id", ""), r.get("to_stop_id", "")) for r in existing}
        added = [
            {"from_stop_id": a, "to_stop_id": b, "transfer_type": "2", "min_transfer_time": str(CROSS_PLATFORM_SECONDS)}
            for a, b in sorted(pairs - taken)
        ]
        with zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED) as zout:
            for name in zin.namelist():
                if name != TRANSFERS:
                    # Streamed: stop_times.txt alone is hundreds of MB. A
                    # streamed member gets ZIP64 sizes, so one past 2 GiB
                    # still writes.
                    with zin.open(name) as fin, zout.open(name, "w", force_zip64=True) as fout:
                        shutil.copyfileobj(fin, fout, 1 << 20)
            with zout.open(TRANSFERS, "w", force_zip64=True) as raw:
                out = io.TextIOWrapper(raw, encoding="utf-8", newline="")
                writer = csv.DictWriter(out, fieldnames=header, restval="", lineterminator="\n")
                writer.writeheader()
                writer.writerows(existing + added)
                out.flush()
                out.detach()
    return len(added)


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    src, stationdata, dst = (Path(a) for a in argv)
    tmp = dst.with_name(dst.name + ".tmp")
    try:
        added = add_interchanges(src, stationdata, tmp)
        if added == 0:
            print(f"no same-level platform pair of {stationdata} matches a stop of {src}; refusing to write", file=sys.stderr)
            return 1
        os.replace(tmp, dst)
    finally:
        tmp.unlink(missing_ok=True)
    print(f"{TRANSFERS}: added {added} same-level transfers in {dst}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
