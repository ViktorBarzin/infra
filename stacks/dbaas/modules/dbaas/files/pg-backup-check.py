#!/usr/bin/env python3
"""Read-only check of pg-cluster-v18's off-host backup copy.

Init container "check" of CronJob dbaas/pg-restore-test (restore_test.tf), in
the Barman Cloud sidecar image (Python with zstandard). It runs every
Thursday; the full restore runs only on the first Thursday of a month, so the
other weeks prove the copy without writing the ~30 GB a restore writes:

  1. Target: 30 min before the newest successful garage-backup run started
     (Pushgateway), the point the full restore recovers to. TARGET_TIME
     (ISO 8601) overrides it.
  2. Base: the newest DONE base whose end_time is at or before the target,
     the one a recovery to the target starts from. Its data.tar.zst must
     decompress (zstd frame checksums) and read as a whole tar holding
     PG_VERSION and global/pg_control.
  3. WAL: every segment from the base's begin_wal on, each on the timeline
     the newest .history file gives for it, must be in the copy and
     decompress to 16 MiB, up to at least the base's end_wal and the first
     segment archived at or after the target. A missing one is where a
     recovery would stop short of the target.

Writes $WORK_DIR/check.log, check.rc (0 pass, 1 fail) and target (epoch, empty
when unknown) for the main container, and always exits 0: the main container
fails the run and pushes pg_restore_test_success 0. Tests:
tests/pg-backup-check.test.py.
"""
import datetime as dt
import json
import os
import sys
import tarfile
import time
import urllib.request
from pathlib import Path

import zstandard

SEG = 16 * 1024 * 1024
SEGS_PER_XLOGID = 0x100000000 // SEG
REQUIRED = ("PG_VERSION", "global/pg_control")


class Failed(Exception):
    pass


def segno(name):
    return int(name[8:16], 16) * SEGS_PER_XLOGID + int(name[16:24], 16)


def seg_name(tli, s):
    return f"{tli:08X}{s // SEGS_PER_XLOGID:08X}{s % SEGS_PER_XLOGID:08X}"


def lsn_segno(lsn):
    hi, lo = lsn.split("/")
    return ((int(hi, 16) << 32) | int(lo, 16)) // SEG


def parse_history(text):
    """[(parent timeline, first segment of the next timeline)], oldest first."""
    out = []
    for line in text.splitlines():
        fields = line.split()
        if fields and not line.startswith("#"):
            out.append((int(fields[0]), lsn_segno(fields[1])))
    return out


def timeline_for(s, history, newest):
    """The timeline a recovery to the newest timeline reads segment s from.
    The segment holding a switch point exists on both; Postgres reads the
    newer one."""
    for tli, switch in history:
        if s < switch:
            return tli
    return newest


def target_from_pushgateway(doc):
    for group in doc.get("data", []):
        if group.get("labels", {}).get("job") != "garage-backup":
            continue
        try:
            end = float(group["backup_last_success_timestamp"]["metrics"][0]["value"])
            dur = float(group["garage_backup_duration_seconds"]["metrics"][0]["value"])
        except (KeyError, IndexError):
            return None
        return int(end - dur - 1800)
    return None


def parse_backup_info(text):
    info = {}
    for line in text.splitlines():
        key, sep, value = line.partition("=")
        if sep:
            info[key] = value
    return info


def end_epoch(info):
    return dt.datetime.fromisoformat(info["end_time"]).timestamp()


def pick_base(root, target):
    best = None
    for p in sorted((root / "base").glob("*/backup.info")):
        info = parse_backup_info(p.read_text())
        if info.get("status") == "DONE" and end_epoch(info) <= target:
            if best is None or end_epoch(info) > end_epoch(best[1]):
                best = (p.parent, info)
    if best is None:
        raise Failed(f"no DONE base ends at or before the target in {root / 'base'}")
    return best


def check_base(base_dir, say):
    seen, size = set(), 0
    path = base_dir / "data.tar.zst"
    try:
        with path.open("rb") as f, zstandard.ZstdDecompressor().stream_reader(f) as z, \
                tarfile.open(fileobj=z, mode="r|") as tar:
            for m in tar:
                name = m.name[2:] if m.name.startswith("./") else m.name
                seen.add(name)
                size += m.size
                if m.isfile():
                    body = tar.extractfile(m)
                    while body.read(1 << 20):
                        pass
    except (zstandard.ZstdError, tarfile.TarError, EOFError, OSError) as e:
        raise Failed(f"{path} does not read as a whole tar: {type(e).__name__}: {e}") from e
    missing = [r for r in REQUIRED if r not in seen]
    if missing:
        raise Failed(f"{path} has no {', '.join(missing)}")
    say(f"base {base_dir.name}: {len(seen)} entries, {size / 1e9:.1f} GB unpacked, reads whole")


def read_segment(path):
    with path.open("rb") as f, zstandard.ZstdDecompressor().stream_reader(f) as z:
        n = 0
        while chunk := z.read(1 << 20):
            n += len(chunk)
    return n


def check_wal(root, info, target, say):
    wals = root / "wals"
    tlis = [int(p.name[:8], 16) for p in wals.glob("*.history.zst")]
    newest = max(tlis + [int(info["timeline"])])
    hist_file = wals / f"{newest:08X}.history.zst"
    history = []
    if hist_file.exists():
        history = parse_history(zstandard.ZstdDecompressor().decompressobj()
                                .decompress(hist_file.read_bytes()).decode())
    s, end = segno(info["begin_wal"]), segno(info["end_wal"])
    count = 0
    while True:
        name = seg_name(timeline_for(s, history, newest), s)
        path = wals / name[:16] / f"{name}.zst"
        if not path.exists():
            if s <= end:
                raise Failed(f"WAL segment {name} is missing; the base needs it to be consistent")
            raise Failed(f"WAL segment {name} is missing: the copy's WAL stops before the target "
                         f"{dt.datetime.fromtimestamp(target, dt.timezone.utc):%FT%TZ}")
        try:
            n = read_segment(path)
        except (zstandard.ZstdError, OSError) as e:
            raise Failed(f"WAL segment {name} does not decompress: {e}") from e
        if n != SEG:
            raise Failed(f"WAL segment {name} decompresses to {n} bytes, not {SEG}")
        count += 1
        if s >= end and path.stat().st_mtime >= target:
            say(f"WAL: {count} segments unbroken from {info['begin_wal']} to {name} "
                f"(archived {dt.datetime.fromtimestamp(path.stat().st_mtime, dt.timezone.utc):%FT%TZ}), "
                f"timeline {newest}")
            return
        s += 1


def check(root, target, say):
    say(f"target {dt.datetime.fromtimestamp(target, dt.timezone.utc):%FT%TZ}")
    base_dir, info = pick_base(root, target)
    say(f"base {base_dir.name}: begin {info['begin_wal']}, end {info['end_wal']}, "
        f"ended {info['end_time']}")
    check_wal(root, info, target, say)
    check_base(base_dir, say)


def resolve_target():
    if os.environ.get("TARGET_TIME"):
        t = dt.datetime.fromisoformat(os.environ["TARGET_TIME"].replace("Z", "+00:00"))
        return int(t.timestamp())
    pgw = os.environ.get("PUSHGATEWAY", "http://prometheus-prometheus-pushgateway.monitoring:9091")
    with urllib.request.urlopen(f"{pgw}/api/v1/metrics", timeout=30) as r:
        target = target_from_pushgateway(json.load(r))
    if target is None:
        raise Failed("no successful garage-backup run in the Pushgateway; nothing to check against")
    return target


def main():
    work = Path(os.environ.get("WORK_DIR", "/work"))
    root = Path(os.environ.get("COPY_DIR", "/copy/pg-cluster-v18"))
    rc, target = 1, ""
    with (work / "check.log").open("w") as log:
        def say(msg):
            line = f"{time.strftime('%H:%M:%S', time.gmtime())} {msg}"
            print(line, flush=True)
            log.write(line + "\n")
        try:
            t = resolve_target()
            target = str(t)
            check(root, t, say)
            say("copy PASS")
            rc = 0
        except Failed as e:
            say(f"FAIL: {e}")
        except Exception as e:  # recorded as a failed run by the main container
            say(f"FAIL: {type(e).__name__}: {e}")
    (work / "target").write_text(target)
    (work / "check.rc").write_text(f"{rc}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
