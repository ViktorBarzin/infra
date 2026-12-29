#!/usr/bin/env python3
"""Expire cached manifests that the pull-through registry no longer has an expiry for.

Each pull-through registry deletes a cached manifest proxy.ttl after it fetched
it from upstream. The schedule is <cache>/scheduler-state.json, one entry per
cached object. The registry holds it in memory and saves it every few seconds.
When it stops while it cannot save (a full disk), the entries added since the
last good save are lost, and those manifests, with every layer they reference,
then stay forever: garbage-collect keeps whatever a manifest references.

This removes the revision link of each manifest that is older than proxy.ttl
and has no schedule entry. That is the registry's own expiry action
(OnManifestExpire deletes the revision link). A manifest fetched within the
TTL has a newer link, so it is never touched. The next pull fetches the
manifest from upstream again, and garbage-collect deletes the blobs that
nothing references any more.

Usage: expire-unscheduled.py [--root /opt/registry] [--dry-run] <cache>...
"""

import argparse
import json
import os
import re
import sys
import time

sys.stdout.reconfigure(line_buffering=True)

DEFAULT_TTL = 7 * 24 * 3600  # distribution's default when proxy.ttl is not set
UNITS = {"h": 3600, "m": 60, "s": 1}

parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
parser.add_argument("--root", default="/opt/registry", help="holds config-<cache>.yml and data/<cache>")
parser.add_argument("--dry-run", action="store_true", help="report, remove nothing")
parser.add_argument("caches", nargs="+")
args = parser.parse_args()


def proxy_ttl(config_path):
    """proxy.ttl of a registry config in seconds; 0 means the registry never expires."""
    section = None
    with open(config_path) as f:
        for line in f:
            if line[:1].isalpha():
                section = line.split(":", 1)[0]
            elif section == "proxy" and line.strip().startswith("ttl:"):
                value = line.split(":", 1)[1].split("#", 1)[0].strip().strip("'\"")
                if value == "0":
                    return 0
                if not re.fullmatch(r"(\d+[hms])+", value):
                    raise ValueError(f"{config_path}: cannot read proxy.ttl {value!r}")
                return sum(int(n) * UNITS[u] for n, u in re.findall(r"(\d+)([hms])", value))
    return DEFAULT_TTL


now = time.time()
total = 0
for cache in args.caches:
    ttl = proxy_ttl(os.path.join(args.root, f"config-{cache}.yml"))
    if ttl == 0:
        print(f"[{cache}] proxy.ttl is 0, the registry keeps everything here; skipped")
        continue
    data = os.path.join(args.root, "data", cache)
    try:
        with open(os.path.join(data, "scheduler-state.json")) as f:
            scheduled = {e["Key"] for e in json.load(f).values() if e["EntryType"] == 1}
    except FileNotFoundError:
        scheduled = set()

    repos = os.path.join(data, "docker/registry/v2/repositories")
    expired = 0
    for dirpath, dirnames, _ in os.walk(repos):
        if dirpath.endswith(("/_layers", "/_uploads", "/_manifests/tags")):
            dirnames[:] = []
            continue
        if not dirpath.endswith("/_manifests/revisions/sha256"):
            continue
        dirnames[:] = []
        repo = dirpath[len(repos) + 1 : -len("/_manifests/revisions/sha256")]
        for hexdigest in os.listdir(dirpath):
            link = os.path.join(dirpath, hexdigest, "link")
            try:
                age = now - os.stat(link).st_mtime
            except FileNotFoundError:
                continue  # already expired by the registry
            key = f"{repo}@sha256:{hexdigest}"
            if age <= ttl or key in scheduled:
                continue
            print(f"[{cache}] {'would expire' if args.dry_run else 'expiring'} {key} ({age / 86400:.0f} days old, no schedule entry)")
            if not args.dry_run:
                os.remove(link)
            expired += 1
    print(f"[{cache}] {expired} unscheduled manifests older than {ttl // 3600}h")
    total += expired

print(f"{total} manifests expired{' (dry run)' if args.dry_run else ''}; garbage-collect reclaims their blobs")
