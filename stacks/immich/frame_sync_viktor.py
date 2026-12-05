#!/usr/bin/env python3
"""Keep Viktor's photo frame to photos of Viktor, Anca, or nobody.

The frame (frame.tf) shows his whole library minus one exclusion album. This job
keeps that album equal to "photos with faces, none of them Viktor's or Anca's":
a photo with either of them stays, a photo with no faces (a landscape) stays,
a photo of only other people goes.

Two sources of faces, because neither is complete on its own:

  - POST /api/search/metadata with withPeople lists the faces assigned to a
    person, for the whole library in ~70 requests. It omits unassigned faces:
    a face Immich has seen fewer than three times is not clustered into anyone,
    and on 2026-11-25 that left 2,038 photos with a stranger looking like
    landscapes.
  - GET /api/faces?id= lists every face, one request per photo. It is asked
    only for photos added in the last WINDOW_DAYS that have no assigned person.

Older photos with no assigned person keep the membership they have. The album
was seeded from the database on 2026-11-25 with the exact classification, so
that membership is right, and Immich only adds faces to a photo when it first
processes it.

The job both adds and removes. It removes when recognition later clusters a
face into Viktor or Anca, so a photo hidden as a stranger comes back. The album
is the job's own: a photo added to it by hand is removed on the next run if it
shows Viktor or Anca.

Every API call is retried on a dropped or refused connection and on a 502, 503
or 504. On 2026-12-05 the kubelet restarted two of the three immich-api pods
mid-run, and each restart dropped one request and failed the whole job, both
attempts (infra#257). The Service has three pods, so a retry a few seconds
later reaches a healthy one. Every call is safe to repeat: searches only read,
and adding an id the album already has, or removing one it lacks, is answered
per id and changes nothing.

Pure stdlib on a stock python image; never pip/apk install in a CronJob.
"""
import http.client
import json
import os
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone


def plan(assets, in_album, us, has_faces, now, window_days):
    """Return (ids to add to the exclusion album, ids to remove from it)."""
    since = now - timedelta(days=window_days)
    add, remove = set(), set()
    for a in assets:
        people = {p["id"] for p in a.get("people") or []}
        if people & us:
            hide = False
        elif people:
            hide = True
        elif _parse(a["createdAt"]) >= since:
            hide = has_faces(a["id"])
        else:
            continue
        if hide and a["id"] not in in_album:
            add.add(a["id"])
        elif not hide and a["id"] in in_album:
            remove.add(a["id"])
    return add, remove


# Seconds to wait before each retry: about 2.5 minutes in all, longer than an
# immich-api container takes to restart, though another pod usually answers
# on the first retry.
RETRY_DELAYS = (5, 10, 20, 40, 60)
RETRY_HTTP = (502, 503, 504)


def _request(url, key, method, body):
    req = urllib.request.Request(
        url,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"x-api-key": key, "Content-Type": "application/json"},
        method=method)
    with urllib.request.urlopen(req, timeout=120) as resp:
        return json.loads(resp.read() or b"null")


def call_with_retry(fn, what, delays=RETRY_DELAYS, sleep=time.sleep):
    """Run fn(), retrying transient connection failures; SystemExit otherwise."""
    for attempt in range(len(delays) + 1):
        try:
            return fn()
        except urllib.error.HTTPError as e:
            detail = e.read()[:200].decode("utf8", "replace")
            if e.code not in RETRY_HTTP or attempt == len(delays):
                raise SystemExit("%s -> HTTP %s %s" % (what, e.code, detail))
            err = "HTTP %s" % e.code
        except (urllib.error.URLError, http.client.HTTPException,
                ConnectionError, TimeoutError) as e:
            if attempt == len(delays):
                raise SystemExit("%s -> %r, gave up after %d tries"
                                 % (what, e, attempt + 1))
            err = repr(e)
        print("%s -> %s, retrying in %ss" % (what, err, delays[attempt]),
              file=sys.stderr, flush=True)
        sleep(delays[attempt])


def _parse(ts):
    return datetime.fromisoformat(ts.replace("Z", "+00:00"))


def main():
    immich = os.environ["IMMICH_URL"].rstrip("/")
    key = os.environ["IMMICH_API_KEY"]
    album = os.environ["DROP_ALBUM"]
    us = set(os.environ["KEEP_PEOPLE"].split(","))
    window_days = int(os.environ.get("WINDOW_DAYS", "14"))
    dry_run = os.environ.get("DRY_RUN", "false").lower() in ("1", "true", "yes")

    def api(path, method="GET", body=None):
        return call_with_retry(
            lambda: _request(immich + path, key, method, body),
            "%s %s" % (method, path))

    def search(body):
        out, page = [], 1
        while page:
            res = api("/api/search/metadata", "POST", dict(body, size=1000, page=page))
            out += res["assets"]["items"]
            page = int(res["assets"]["nextPage"] or 0)
        return out

    # Same pool as the frame: images on the timeline, not archived or trashed.
    assets = search({"type": "IMAGE", "visibility": "timeline", "withPeople": True})
    in_album = {a["id"] for a in search({"albumIds": [album]})}
    lookups = []

    def has_faces(aid):
        lookups.append(aid)
        return bool(api("/api/faces?id=" + aid))

    add, remove = plan(assets, in_album, us, has_faces,
                       datetime.now(timezone.utc), window_days)
    print("library=%d hidden=%d faces-lookups=%d add=%d remove=%d"
          % (len(assets), len(in_album), len(lookups), len(add), len(remove)))
    if dry_run:
        print("DRY_RUN: album untouched")
        return
    for method, ids in (("PUT", sorted(add)), ("DELETE", sorted(remove))):
        for i in range(0, len(ids), 500):
            api("/api/albums/%s/assets" % album, method, {"ids": ids[i:i + 500]})


if __name__ == "__main__":
    sys.exit(main())
