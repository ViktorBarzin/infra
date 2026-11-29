#!/usr/bin/env python3
"""Cut a GTFS feed down to the trips that run on one reference day.

The full BODS London feed (19M stop times) does not fit in an OTP 2.10 build
under the 4Gi container ceiling, and OTP's transitServiceStart/End do not help
because its GTFS reader loads every stop time first. Keeping only the trips
whose service runs on one weekday leaves about 23% of the stop times, and the
graph then answers for every day those services run. Measured in
realestate-crawler docs/research/2026-11-29-otp-london-graph.md.

usage: gtfs_weekday_filter.py IN.zip OUT.zip [--weekday tuesday | --date YYYYMMDD]

Without --date the reference day is the next --weekday on or after today.
OUT.zip appears only when the filter succeeds and kept at least one trip.
"""
import argparse
import csv
import datetime as dt
import io
import os
import sys
import zipfile
from collections.abc import Callable, Iterator
from pathlib import Path

WEEKDAYS = ("monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday")

Row = list[str]
Header = dict[str, int]
Keep = Callable[[Row, Header], bool]


def next_reference_date(today: dt.date, weekday: str) -> dt.date:
    """The first date on or after today that falls on weekday."""
    if weekday not in WEEKDAYS:
        raise ValueError(f"unknown weekday {weekday!r}, expected one of {', '.join(WEEKDAYS)}")
    return today + dt.timedelta(days=(WEEKDAYS.index(weekday) - today.weekday()) % 7)


def _rows(z: zipfile.ZipFile, name: str) -> Iterator[Row]:
    with z.open(name) as raw:
        yield from csv.reader(io.TextIOWrapper(raw, encoding="utf-8-sig", newline=""))


def _header(rows: Iterator[Row]) -> Header:
    return {col: i for i, col in enumerate(next(rows))}


def active_services(z: zipfile.ZipFile, day: dt.date) -> set[str]:
    """service_ids that run on day, from calendar.txt and calendar_dates.txt."""
    ymd = day.strftime("%Y%m%d")
    names = set(z.namelist())
    active: set[str] = set()
    if "calendar.txt" in names:
        rows = _rows(z, "calendar.txt")
        ix = _header(rows)
        wd = WEEKDAYS[day.weekday()]
        for row in rows:
            if row[ix[wd]] == "1" and row[ix["start_date"]] <= ymd <= row[ix["end_date"]]:
                active.add(row[ix["service_id"]])
    if "calendar_dates.txt" in names:
        rows = _rows(z, "calendar_dates.txt")
        ix = _header(rows)
        for row in rows:
            if row[ix["date"]] != ymd:
                continue
            if row[ix["exception_type"]] == "1":
                active.add(row[ix["service_id"]])
            else:
                active.discard(row[ix["service_id"]])
    return active


def _copy_filtered(zin: zipfile.ZipFile, zout: zipfile.ZipFile, name: str, keep: Keep) -> int:
    rows = _rows(zin, name)
    header = next(rows)
    ix = {col: i for i, col in enumerate(header)}
    kept = 0
    with zout.open(name, "w") as raw:
        out = io.TextIOWrapper(raw, encoding="utf-8", newline="")
        writer = csv.writer(out, lineterminator="\n")
        writer.writerow(header)
        for row in rows:
            if keep(row, ix):
                writer.writerow(row)
                kept += 1
        out.flush()
        out.detach()
    return kept


def filter_feed(src: Path, dst: Path, day: dt.date) -> dict[str, int]:
    """Write to dst the part of the feed at src that runs on day.

    Returns the number of rows kept per filtered file.
    """
    counts: dict[str, int] = {}
    with zipfile.ZipFile(src) as zin, zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED) as zout:
        names = zin.namelist()
        services = active_services(zin, day)
        trips: set[str] = set()
        routes: set[str] = set()
        shapes: set[str] = set()
        stops: set[str] = set()

        def keep_trip(row: Row, ix: Header) -> bool:
            if row[ix["service_id"]] not in services:
                return False
            trips.add(row[ix["trip_id"]])
            routes.add(row[ix["route_id"]])
            if "shape_id" in ix:
                shapes.add(row[ix["shape_id"]])
            return True

        def keep_stop_time(row: Row, ix: Header) -> bool:
            if row[ix["trip_id"]] not in trips:
                return False
            stops.add(row[ix["stop_id"]])
            return True

        def keep_stop(row: Row, ix: Header) -> bool:
            # Stations stay whole, so a kept platform never loses its parent.
            is_station = "location_type" in ix and row[ix["location_type"]] == "1"
            return is_station or row[ix["stop_id"]] in stops

        # Order matters: each step reads the ids the one before it collected.
        filters: list[tuple[str, Keep]] = [
            ("trips.txt", keep_trip),
            ("stop_times.txt", keep_stop_time),
            ("routes.txt", lambda row, ix: row[ix["route_id"]] in routes),
            ("shapes.txt", lambda row, ix: row[ix["shape_id"]] in shapes),
            ("calendar.txt", lambda row, ix: row[ix["service_id"]] in services),
            ("calendar_dates.txt", lambda row, ix: row[ix["service_id"]] in services),
            ("stops.txt", keep_stop),
        ]
        for name, keep in filters:
            if name in names:
                counts[name] = _copy_filtered(zin, zout, name, keep)
        filtered = {name for name, _ in filters}
        for name in names:
            if name not in filtered:
                zout.writestr(name, zin.read(name))
    return counts


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("src", type=Path)
    parser.add_argument("dst", type=Path)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--weekday", default="tuesday", choices=WEEKDAYS)
    group.add_argument("--date", type=lambda s: dt.datetime.strptime(s, "%Y%m%d").date())
    args = parser.parse_args(argv)

    day: dt.date = args.date or next_reference_date(dt.date.today(), args.weekday)
    tmp = args.dst.with_name(args.dst.name + ".tmp")
    try:
        counts = filter_feed(args.src, tmp, day)
        for name, kept in counts.items():
            print(f"{name}: {kept} rows", flush=True)
        if counts.get("trips.txt", 0) == 0:
            print(f"no trips run on {day.isoformat()}; refusing to write an empty feed", file=sys.stderr)
            return 1
        os.replace(tmp, args.dst)
    finally:
        tmp.unlink(missing_ok=True)
    print(f"kept the trips running on {day.isoformat()} in {args.dst}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
