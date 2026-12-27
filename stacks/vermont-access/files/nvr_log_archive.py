#!/usr/bin/env python3
"""Daily archive of the Vermont NVR's own log (infra#176).

The NVR (DS-7632NXI-K2, 10.77.1.150, ISAPI on port 81) keeps its log in a ring
buffer of about two weeks. Emil asked to keep two of its types next to the
access events: Operation (logins, logouts, playback per channel, with the
viewer's address) and Exception (failed logins from outside, camera
disconnects, disk errors), about 320 entries a day. Motion (Alarm) and
recording status (Information) stay out. This job only searches the log; it
changes nothing on the NVR.

Usage:
  nvr_log_archive.py run          pull both log types and insert the new entries

Environment: PGHOST/PGPORT/PGDATABASE/PGUSER/PGPASSWORD (psql), NVR_USER
("admin"; the Viewer account owners cannot read the log), NVR_PASSWORD, and
optionally NVR_URL ("http://10.77.1.150:81"), OVERLAP_DAYS (1), INITIAL_DAYS
(31), RETENTION ("2 years"), PUSHGATEWAY_URL.

The NVR answers a search over several days with no entries, so each run
searches one calendar day at a time, from OVERLAP_DAYS before the day of the
newest archived entry to today, 64 entries per page. Its times are local wall
clock written with a "Z"; they are stored as Europe/Sofia.

Deduplication and gap detection are the panel archive's (acs_archive.py), with
the NVR as device 150: the key is sha256("150" | canonical JSON of the entry |
index among identical entries in this pull). Whole days are pulled, so
identical entries (same second) are always pulled together.
"""
import datetime
import os
import sys
import time
import uuid
import xml.etree.ElementTree as ET

import acs_archive as aa

DEVICE = 150
LOG_TYPES = ("Operation", "Exception")
PAGE = 64  # the NVR's own page size, whatever maxResults says

SCHEMA = r"""
CREATE TABLE IF NOT EXISTS nvr_log (
  key          text PRIMARY KEY,
  event_time   timestamptz NOT NULL,
  log_type     text NOT NULL,
  kind         text NOT NULL,
  channel      smallint,
  user_name    text,
  ip_address   text,
  entry        jsonb NOT NULL,
  archived_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS nvr_log_type_time ON nvr_log (log_type, event_time);
CREATE INDEX IF NOT EXISTS nvr_log_time ON nvr_log (event_time);
CREATE INDEX IF NOT EXISTS nvr_log_ip ON nvr_log (ip_address, event_time) WHERE ip_address IS NOT NULL;
"""

INSERT_SQL = """
WITH ins AS (
  INSERT INTO nvr_log (key, event_time, log_type, kind, channel, user_name, ip_address, entry)
  SELECT j->>'key', (j->>'time')::timestamp AT TIME ZONE 'Europe/Sofia',
         j->>'log_type', j->>'kind', (j->>'channel')::smallint,
         j->>'user', j->>'ip', j->'entry'
  FROM (SELECT line::jsonb AS j FROM staging) s
  ON CONFLICT (key) DO NOTHING
  RETURNING 1)
SELECT count(*) FROM ins;
"""


# --- pure parts (tested in test_nvr_log_archive.py) -------------------------

def _local(tag):
    return tag.rsplit("}", 1)[-1]


def parse_search(text):
    """(entries, more) from a logSearch answer; an entry is its logDescriptor's fields."""
    root = ET.fromstring(text)
    entries = [{_local(f.tag): (f.text or "") for f in d}
               for d in root.iter() if _local(d.tag) == "logDescriptor"]
    status = next((e.text for e in root.iter() if _local(e.tag) == "responseStatusStrg"), "")
    return entries, status == "MORE"


def log_rows(entries):
    """Staging rows: the panel archive's key plus the columns of nvr_log."""
    rows = []
    for keyed in aa.keyed_rows(DEVICE, entries):
        e = keyed["event"]
        # log.hikvision.com/<type>/<kind>[/<channel>]
        parts = e.get("metaId", "").split("/")
        channel = parts[3] if len(parts) > 3 and parts[3].isdigit() else None
        rows.append({
            "key": keyed["key"],
            "time": e.get("StartDateTime", "").rstrip("Z").replace("T", " "),
            "log_type": parts[1] if len(parts) > 1 else "",
            "kind": parts[2] if len(parts) > 2 else "",
            "channel": int(channel) if channel else None,
            "user": e.get("userName") or None,
            "ip": e.get("ipAddress") or None,
            "entry": e,
        })
    return rows


def search_body(search_id, log_type, day, pos):
    return ('<?xml version="1.0" encoding="UTF-8"?><CMSearchDescription>'
            f"<searchID>{search_id}</searchID><metaId>log.std-cgi.com/{log_type}</metaId>"
            f"<timeSpanList><timeSpan><startTime>{day}T00:00:00Z</startTime>"
            f"<endTime>{day}T23:59:59Z</endTime></timeSpan></timeSpanList>"
            f"<maxResults>{PAGE}</maxResults><searchResultPostion>{pos}</searchResultPostion>"
            "</CMSearchDescription>")


def pull_log(post, log_type, day_list, max_pages=200):
    """Every entry of log_type on the given days. post(body) returns the answer text."""
    entries = []
    for day in day_list:
        search_id, pos = uuid.uuid4(), 0  # the NVR wants a UUID here
        for _ in range(max_pages):
            chunk, more = parse_search(post(search_body(search_id, log_type, day, pos)))
            entries += chunk
            pos += len(chunk)
            if not chunk or not more:
                break
        else:
            raise RuntimeError(f"{log_type} {day}: still MORE after {max_pages} pages ({pos} entries)")
    return entries


def days(first, last):
    d, end = datetime.date.fromisoformat(str(first)), datetime.date.fromisoformat(str(last))
    out = []
    while d <= end:
        out.append(d.isoformat())
        d += datetime.timedelta(days=1)
    return out


def first_day(newest_day, today, overlap_days=1, initial_days=31):
    """Day to start the pull from: before the newest archived entry, or far enough back to get all the NVR holds."""
    if newest_day is None:
        return (datetime.date.fromisoformat(today) - datetime.timedelta(days=initial_days)).isoformat()
    return (newest_day - datetime.timedelta(days=overlap_days)).isoformat()


def metrics_text(results, now):
    out = []

    def gauge(name, help_text, field):
        out.append(f"# HELP {name} {help_text}")
        out.append(f"# TYPE {name} gauge")
        for t in sorted(results):
            v = results[t].get(field)
            if v is not None:
                out.append(f'{name}{{log_type="{t}"}} {v}')

    gauge("vermont_nvr_log_up", "1 if the NVR answered the log search for this type this run.", "up")
    gauge("vermont_nvr_log_pulled_entries", "Entries the NVR returned for the pull window.", "pulled")
    gauge("vermont_nvr_log_inserted_entries", "Entries new to the archive this run.", "inserted")
    gauge("vermont_nvr_log_gap", "1 if the NVR had already overwritten entries the archive never saw.", "gap")
    gauge("vermont_nvr_log_newest_entry_timestamp_seconds", "Time of the newest archived entry.", "newest")
    out.append("# HELP vermont_nvr_log_last_run_timestamp_seconds When the NVR log archive job last finished.")
    out.append("# TYPE vermont_nvr_log_last_run_timestamp_seconds gauge")
    out.append(f"vermont_nvr_log_last_run_timestamp_seconds {int(now)}")
    return "\n".join(out) + "\n"


# --- database and NVR ---------------------------------------------------------

def newest(log_type):
    """(Sofia date of the newest archived entry, its epoch), or (None, None)."""
    out = aa.psql(
        "SELECT (max(event_time) AT TIME ZONE 'Europe/Sofia')::date, extract(epoch FROM max(event_time))::bigint "
        f"FROM nvr_log WHERE log_type = '{log_type}'")
    day, epoch = (out.splitlines()[-1].split("|") + ["", ""])[:2]
    return (datetime.date.fromisoformat(day), int(epoch)) if day else (None, None)


def make_post():
    import requests
    from requests.auth import HTTPDigestAuth
    user, password = os.environ.get("NVR_USER", "admin"), os.environ["NVR_PASSWORD"]
    url = os.environ.get("NVR_URL", "http://10.77.1.150:81") + "/ISAPI/ContentMgmt/logSearch"

    def post(body):
        # A fresh digest handshake per request, as in acs_archive.py.
        r = requests.post(url, data=body.encode(), auth=HTTPDigestAuth(user, password), timeout=90)
        if r.status_code != 200:
            raise RuntimeError(f"NVR: HTTP {r.status_code} {r.text[:200]}")
        return r.text
    return post


def run():
    aa.psql(SCHEMA)
    today = aa.psql("SELECT (now() AT TIME ZONE 'Europe/Sofia')::date").splitlines()[-1]
    overlap = int(os.environ.get("OVERLAP_DAYS", "1"))
    initial = int(os.environ.get("INITIAL_DAYS", "31"))
    post = make_post()
    results, failed = {}, None
    for log_type in LOG_TYPES:
        res = {"up": 0, "pulled": 0, "inserted": 0, "gap": 0, "newest": None}
        results[log_type] = res
        if failed:  # one refused or failed search is enough: no more logins this run
            continue
        try:
            newest_day, _ = newest(log_type)
            start = first_day(newest_day, today, overlap, initial)
            rows = log_rows(pull_log(post, log_type, days(start, today)))
            res["up"], res["pulled"] = 1, len(rows)
            res["inserted"] = aa.insert_rows(rows, INSERT_SQL)
            res["gap"] = int(aa.is_gap(newest_day is not None, res["pulled"], res["inserted"]))
            res["newest"] = newest(log_type)[1]
            print(f"{log_type}: from {start}: pulled {res['pulled']}, new {res['inserted']}"
                  f"{', GAP: the NVR no longer holds the newest archived entry' if res['gap'] else ''}", flush=True)
        except Exception as exc:  # still push the metrics, then fail the run
            failed = f"{log_type}: {exc}"
            print(f"{log_type}: FAILED: {exc}", file=sys.stderr, flush=True)
    retention = os.environ.get("RETENTION", "2 years")
    deleted = aa.psql(f"WITH d AS (DELETE FROM nvr_log WHERE event_time < now() - interval '{retention}' "
                      "RETURNING 1) SELECT count(*) FROM d")
    print(f"retention {retention}: deleted {deleted}", flush=True)
    aa.push(metrics_text(results, time.time()))
    if failed:
        sys.exit(f"failed: {failed}")


if __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1] == "run":
        run()
    else:
        sys.exit(__doc__)
