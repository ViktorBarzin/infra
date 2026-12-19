#!/usr/bin/env python3
"""Keep Milka's photo frame free of Viber clutter as new images arrive.

Her library reaches Immich mostly through Viber, so alongside the photographs it
collects forwarded greeting cards, icons with blessings, memes, chess-puzzle
screenshots and captures of conversations. She wants only photos of people and
places on the frame. The frame excludes one album (see frame-milka.tf); this job
files the *new* arrivals of that kind into it.

How a new image is judged, per CLIP query (QUERIES below):

  Rank her whole library for the query and walk down it. Skip what the album
  already holds. The first image still on the frame is the boundary: a new
  arrival ranked above it looks more like a card than every photo she keeps, so
  it is filed; anything below it is left alone.

The boundary is what makes this safe. The job it replaces (2026-08 to
2026-12) ranked only the 14-day window and filed the top 60 per query; a window
holds about 25 images, so every query returned all of them and the job hid
every new photo she received: 209 photos of grandchildren, trips and family
were restored on 2026-12-19. Backtested on her Sep-Dec 2026 arrivals against
labels checked by eye: 74 clutter images filed, 0 real photos filed, about 5
clutter images missed. Real photos of food, flowers and objects stay on
the frame; this job does not judge those.

Deliberately NOT the shared frame_sync.py, which serves Emo's frame: his job
looks for equipment and documents, which on her library also matched
grandchildren on playground trucks and people holding diplomas (2026-08-22).

Conservative by construction: it only ever ADDS to the exclusion album, and its
key cannot remove from an album or delete an asset. A mistake hides a photo until
someone takes it out of the album; it never loses one.

Pure stdlib on a stock python image: never pip/apk install in a CronJob.
"""
import json
import os
import re
import ssl
import sys
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone

# Checked on contact sheets of her library on 2026-12-19, including the tail of
# each ranking. A query earns its place by ranking clutter above her photos; a
# vague one only stops early at its boundary and files nothing.
#
# Left out: "cartoon illustration". In the backtest it was the only query that
# filed a real photo (children holding their drawings) and it caught nothing the
# others missed.
QUERIES = [
    "greeting card with text",
    "birthday greeting card",
    "name day greeting card with flowers",
    "Christmas greeting card",
    "Easter greeting card",
    "New Year greeting card",
    "good morning image with text",
    "coffee cup with good morning text",
    "religious orthodox icon of a saint",
    "meme with text caption",
    "chess board",
    "screenshot of a phone screen",
    "screenshot of a chat conversation",
    "text on a white background",
    "photo of a computer screen",
    "photo of a paper document",
]

# A photo the device's camera produced is hers, and never chat clutter. This is a
# floor under the content rule: whatever a query claims, these are never filed.
# Samsung writes 20260504_095315.jpg; other Androids IMG_20240428_114647.jpg.
CAMERA_NAME = re.compile(r"^(\d{8}_\d{6}|IMG_\d{8}|PXL_\d{8}|DSC[NF]?\d)", re.I)

PAGE = 250
# How deep one query may go. The album holds about 800 images, so the boundary
# normally sits within the first 1,000.
MAX_PAGES = 8


def select(rankings, candidates, excluded, names):
    """Ids of new arrivals to file into the exclusion album.

    rankings: query -> iterable of her asset ids, most similar first. Read
    lazily and only up to the boundary, so a ranking can fetch pages on demand.
    candidates: new arrivals not yet in the album.
    excluded: what the album already holds.
    names: asset id -> original file name, for the candidates.
    """
    drop = {aid for aid in candidates
            if names.get(aid, "").lower().startswith("screenshot")}
    for ranking in rankings.values():
        for aid in ranking:
            if aid in excluded:
                continue
            if aid in candidates:
                if not CAMERA_NAME.match(names.get(aid, "")):
                    drop.add(aid)
                continue
            break
    return drop


class Immich:
    def __init__(self, url, key):
        self.url = url.rstrip("/")
        self.key = key
        self.ctx = None if self.url.startswith("http://") else ssl.create_default_context()

    def call(self, path, method="GET", body=None):
        req = urllib.request.Request(
            self.url + path,
            data=json.dumps(body).encode() if body is not None else None,
            headers={"x-api-key": self.key, "Content-Type": "application/json"},
            method=method)
        try:
            with urllib.request.urlopen(req, timeout=60, context=self.ctx) as resp:
                return json.loads(resp.read() or b"null")
        except urllib.error.HTTPError as e:
            detail = e.read()[:200].decode("utf8", "replace")
            raise SystemExit("%s %s -> HTTP %s %s" % (method, path, e.code, detail))

    def metadata(self, body):
        """Every asset matching a metadata search, following pagination."""
        out, page = [], 1
        while page:
            assets = self.call("/api/search/metadata", "POST",
                               dict(body, page=page, size=1000))["assets"]
            out += assets["items"]
            page = int(assets["nextPage"]) if assets.get("nextPage") else None
        return out

    def ranking(self, query, owner):
        """Her images ranked for a query over the whole library, fetched a page
        at a time as the caller reads on. Not windowed on purpose: the rank among
        everything she keeps is the measure."""
        for page in range(1, MAX_PAGES + 1):
            assets = self.call("/api/search/smart", "POST",
                               {"query": query, "size": PAGE, "page": page,
                                "type": "IMAGE"})["assets"]
            for a in assets["items"]:
                if a["ownerId"] == owner:
                    yield a["id"]
            if not assets.get("nextPage"):
                return


def main():
    immich = Immich(os.environ["IMMICH_URL"], os.environ["IMMICH_API_KEY"])
    album = os.environ["DROP_ALBUM"]
    days = int(os.environ.get("DAYS", "14"))
    dry_run = os.environ.get("DRY_RUN", "false").lower() in ("1", "true", "yes")

    # createdAfter (not takenAfter): a forward received today can carry an old
    # capture date, and it is the arrival that makes it new to us.
    since = (datetime.now(timezone.utc) - timedelta(days=days)).date().isoformat()
    recent = immich.metadata({"type": "IMAGE",
                              "createdAfter": since + "T00:00:00.000Z"})
    excluded = {a["id"] for a in immich.metadata({"albumIds": [album]})}
    candidates = {a["id"] for a in recent} - excluded
    print("added in last %dd=%d already excluded=%d to classify=%d"
          % (days, len(recent), len(recent) - len(candidates), len(candidates)))
    if not candidates:
        print("nothing new")
        return

    owner = recent[0]["ownerId"]
    names = {a["id"]: a.get("originalFileName") or "" for a in recent}
    rankings = {q: immich.ranking(q, owner) for q in QUERIES}
    drop = select(rankings, candidates, excluded, names)
    print("to exclude: %d of %d" % (len(drop), len(candidates)))
    for aid in sorted(drop):
        print("  %s %s" % (aid, names.get(aid, "")))

    if not drop:
        return
    if dry_run:
        print("DRY_RUN: album untouched")
        return
    ids = sorted(drop)
    for i in range(0, len(ids), 200):
        immich.call("/api/albums/%s/assets" % album, "PUT", {"ids": ids[i:i + 200]})
    print("filed %d into the exclusion album" % len(ids))


if __name__ == "__main__":
    sys.exit(main())
