"""Tests for saves.py and the account routes in library.py.

Fakes stand in for AIOStreams, Real-Debrid, qBittorrent and Cinemeta, so no
test touches the network. Run: cd stacks/stremio/files && python3 -m unittest test_saves
"""
import collections
import http.client
import io
import json
import os
import re
import socket
import tempfile
import threading
import unittest
import urllib.parse
from http.server import ThreadingHTTPServer

import library
import saves

DAY = 86400
T0 = 1_800_000_000.0  # 2027-01-15
TOKEN = "t0ken"
HASH_A = "a" * 40
HASH_B = "b" * 40
HASH_C = "c" * 40
UNDERCOVER = "tt1909015"
INCEPTION = "tt1375666"


def p2p(name, res, size, infohash, filename, audio=None, file_idx=0):
    """A P2P row as AIOStreams sends it (shape of a 2026-11-23 response)."""
    s = {
        "name": f"🚨 P2P · VPN-ONLY 🚨 Comet {res}",
        "infoHash": infohash,
        "fileIdx": file_idx,
        "sources": [f"dht:{infohash}", "tracker:udp://tracker.example:1337/announce"],
        "description": f"🚨 P2P — VPN ONLY 🚨 {name}\n📦 size 👥 12" + (f"\n🌎 {audio}" if audio else ""),
        "behaviorHints": {"bingeGroup": f"com.aiostreams.viren070|{res}|WEB-DL", "videoSize": size, "filename": filename},
    }
    return s


def cached(res, size, url, filename, audio=None):
    """A Real-Debrid cached row (⚡): a link and no info hash."""
    return {
        "name": f"🕵️ [RD⚡] Comet {res}",
        "url": url,
        "description": "🎥 BluRay\n📦 size" + (f"\n🌎 {audio}" if audio else ""),
        "behaviorHints": {"bingeGroup": f"com.aiostreams.viren070|{res}|BluRay", "videoSize": size, "filename": filename},
    }


class FakeAio:
    def __init__(self):
        self.streams: dict[tuple[str | None, str], list] = {}
        self.calls: list[tuple[str | None, str]] = []
        self.fail: set[str | None] = set()  # variants that answer 503

    def handle(self, method, path, form, headers):
        if path == "/api/v1/user":
            if headers.get("Authorization") != "Basic dXVpZDpwdw==":  # uuid:pw
                return 401, {}
            return 200, {"data": {"encryptedPassword": "enc/+="}}
        m = re.match(r"^/stremio/uuid/([^/]+)(?:/v/([^/]+))?/stream/(movie|series)/([^/]+)\.json$", path)
        if not m or urllib.parse.unquote(m.group(1)) != "enc/+=":
            return 404, {}
        vid = urllib.parse.unquote(m.group(4))
        self.calls.append((m.group(2), vid))
        if m.group(2) in self.fail:
            return 503, {}
        return 200, {"streams": self.streams.get((m.group(2), vid), [])}


class FakeRD:
    """Torrents keyed by id. A hash in `refuse` gets 451; in `stalled` it never
    leaves magnet_conversion; otherwise it downloads at `step` percent per info call."""

    def __init__(self):
        self.torrents: dict[str, dict] = {}
        self.refuse: set[str] = set()
        self.stalled: set[str] = set()
        self.files: dict[str, list[tuple[str, int]]] = {}
        self.step = 50
        self.calls: list[tuple[str, str]] = []
        self.fail_with: int | None = None
        self.unrestricted: list[str] = []

    def handle(self, method, path, form, headers):
        self.calls.append((method, path))
        if headers.get("Authorization") != "Bearer rdkey":
            return 401, {"error": "bad_token"}
        if self.fail_with:
            return self.fail_with, {"error": "too_many_requests"}
        if path == "/torrents/addMagnet":
            h = re.search(r"btih:([0-9a-f]{40})", form["magnet"]).group(1)
            if h in self.refuse:
                return 451, {"error": "infringing_file", "error_code": 35}
            tid = f"RD{len(self.torrents) + 1}"
            files = [{"id": i + 1, "path": "/" + n, "bytes": b, "selected": 0} for i, (n, b) in enumerate(self.files[h])]
            self.torrents[tid] = {"id": tid, "hash": h, "status": "waiting_files_selection", "progress": 0, "files": files, "links": []}
            return 201, {"id": tid, "uri": f"https://api.real-debrid.com/rest/1.0/torrents/info/{tid}"}
        m = re.match(r"^/torrents/selectFiles/(\w+)$", path)
        if m:
            t = self.torrents[m.group(1)]
            for f in t["files"]:
                f["selected"] = 1 if str(f["id"]) in form["files"].split(",") else 0
            t["status"] = "magnet_conversion" if t["hash"] in self.stalled else "downloading"
            return 204, None
        m = re.match(r"^/torrents/info/(\w+)$", path)
        if m:
            t = self.torrents[m.group(1)]
            if t["status"] == "downloading":
                t["progress"] = min(100, t["progress"] + self.step)
                if t["progress"] >= 100:
                    t["status"] = "downloaded"
                    t["links"] = [f"https://real-debrid.com/d/{t['id']}{f['id']}" for f in t["files"] if f["selected"]]
            return 200, t
        m = re.match(r"^/torrents/delete/(\w+)$", path)
        if m:
            self.torrents.pop(m.group(1), None)
            return 204, None
        if path == "/unrestrict/link":
            self.unrestricted.append(form["link"])
            return 200, {"download": "https://dl.real-debrid.example/" + form["link"].rsplit("/", 1)[1] + "/file.mkv", "filesize": 1000}
        return 404, {"error": "unknown"}


class FakeQB:
    PIECE = 100  # piece size of every fake torrent

    def __init__(self, root: str):
        self.root = root
        self.torrents: dict[str, dict] = {}
        self.contents: dict[str, list[tuple[str, int]]] = {}
        self.calls: list[tuple[str, dict]] = []
        self.url_hashes: dict[str, str] = {}  # .torrent URL -> the info hash inside
        self.added_urls: list[str] = []

    def adopt(self, infohash, imdb, name, files):
        """A torrent added by hand before the saves database existed."""
        self.torrents[infohash] = self.torrent(infohash, "stremio", f"/downloads/stremio/{imdb}", f"/downloads/stremio/{imdb}/{name}", files, done=True)

    def torrent(self, h, category, save_path, content_path, files, done=False):
        """qBittorrent's view of a torrent: files laid end to end in pieces of PIECE bytes."""
        rows, at = [], 0
        for i, (n, s) in enumerate(files):
            rows.append({"index": i, "name": n, "size": s, "progress": 1 if done else 0, "priority": 1,
                         "piece_range": [at // self.PIECE, max(at, at + s - 1) // self.PIECE]})
            at += s
        return {
            "hash": h, "infohash_v1": h, "category": category, "progress": 1 if done else 0,
            "save_path": save_path, "content_path": content_path, "seq_dl": False, "f_l_piece_prio": False,
            "dlspeed": 0, "eta": 8640000, "num_seeds": 0, "num_complete": 0, "num_leechs": 0, "num_incomplete": 0,
            "ratio": 0, "seeding_time": 0, "downloaded": 0,
            "files": rows, "pieces": [2 if done else 0] * max(1, -(-at // self.PIECE)),
        }

    def have(self, infohash, *pieces):
        """Pieces qBittorrent has finished (state 2)."""
        for i in pieces:
            self.torrents[infohash]["pieces"][i] = 2

    def complete(self, infohash):
        t = self.torrents[infohash]
        t["progress"] = 1
        t["pieces"] = [2] * len(t["pieces"])
        imdb = t["save_path"].rsplit("/", 1)[1]
        for f in t["files"]:
            if f["priority"] == 0:
                continue
            f["progress"] = 1
            full = os.path.join(self.root, imdb, f["name"])
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "wb") as fh:
                fh.write(b"v" * f["size"])

    def handle(self, method, path, form, headers):
        self.calls.append((path, dict(form or {})))
        query = {}
        if "?" in path:
            path, q = path.split("?", 1)
            query = dict(urllib.parse.parse_qsl(q))
        if path == "/torrents/add" and getattr(self, "drop_adds", False):
            return 200, "Ok."
        if path == "/torrents/add":
            if form["urls"].startswith("http"):
                self.added_urls.append(form["urls"])
                h = self.url_hashes[dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(form["urls"]).query))["link"]]
            else:
                h = re.search(r"btih:([0-9a-f]{40})", form["urls"]).group(1)
            if h in self.torrents:
                return 409, "Conflict"
            files = self.contents.get(h, [("file.mkv", 100)])
            self.torrents[h] = self.torrent(h, form["category"], form["savepath"], form["savepath"] + "/" + files[0][0], files)
            # qBittorrent 5.2+: a .torrent URL it still has to fetch is pending, 202.
            return (202 if form["urls"].startswith("http") else 200), "Ok."
        if path == "/torrents/info":
            rows = list(self.torrents.values())
            if "hashes" in query:
                rows = [t for t in rows if t["hash"] == query["hashes"]]
            if "category" in query:
                rows = [t for t in rows if t["category"] == query["category"]]
            return 200, [{k: v for k, v in t.items() if k not in ("files", "pieces")} for t in rows]
        if path == "/torrents/files":
            t = self.torrents.get(query["hash"])
            return (200, t["files"]) if t else (404, "Not Found")
        if path == "/torrents/properties":
            return (200, {"piece_size": self.PIECE}) if query["hash"] in self.torrents else (404, "Not Found")
        if path == "/torrents/pieceStates":
            t = self.torrents.get(query["hash"])
            return (200, t["pieces"]) if t else (404, "Not Found")
        if path in ("/torrents/toggleSequentialDownload", "/torrents/toggleFirstLastPiecePrio"):
            key = "seq_dl" if "Sequential" in path else "f_l_piece_prio"
            t = self.torrents[form["hashes"]]
            t[key] = not t[key]
            if key == "f_l_piece_prio":
                t["ends_first"] = t[key]
            return 200, ""
        if path == "/torrents/setShareLimits":
            if "shareLimitAction" not in form or "shareLimitsMode" not in form:
                return 400, "Missing required parameters: shareLimitAction, shareLimitsMode"  # qBittorrent 5.3
            self.torrents[form["hashes"]]["ratio_limit"] = form["ratioLimit"]
            self.torrents[form["hashes"]]["seeding_time_limit"] = form["seedingTimeLimit"]
            return 200, ""
        if path == "/torrents/filePrio":
            t = self.torrents[form["hash"]]
            for i in form["id"].split("|"):
                t["files"][int(i)]["priority"] = int(form["priority"])
            # qBittorrent 5.3: a file priority change drops the first and last
            # pieces' boost while f_l_piece_prio still reads true (memory #15129).
            t["ends_first"] = False
            return 200, ""
        if path == "/torrents/delete":
            t = self.torrents.pop(form["hashes"])
            if form["deleteFiles"] == "true":
                imdb = t["save_path"].rsplit("/", 1)[1]
                for f in t["files"]:
                    full = os.path.join(self.root, imdb, f["name"])
                    if os.path.exists(full):
                        os.remove(full)
            return 200, ""
        return 404, "Not Found"


class FakeProwlarr:
    """Prowlarr's API with the AlaBala (id 67), Internet Archive (id 68) and
    Zamunda (id 34) indexers, answering by query text."""

    def __init__(self):
        self.results: dict[str, list] = {}  # AlaBala's
        self.queries: list[str] = []
        self.ia_results: dict[str, list] = {}
        self.ia_queries: list[str] = []
        self.searched: list[str] = []  # indexer ids, every search

    def handle(self, method, path, form, headers):
        if headers.get("X-Api-Key") != "pkey":
            return 401, {}
        path, _, q = path.partition("?")
        query = dict(urllib.parse.parse_qsl(q))
        if path == "/api/v1/indexer":
            return 200, [{"id": 34, "definitionName": "zamundalife", "enable": True},
                         {"id": 67, "definitionName": "alabala-api", "enable": True},
                         {"id": 68, "definitionName": "internetarchive", "enable": True}]
        if path == "/api/v1/search":
            self.searched.append(query.get("indexerIds"))
            if query.get("indexerIds") == "67":
                self.queries.append(query["query"])
                return 200, self.results.get(query["query"], [])
            if query.get("indexerIds") == "68":
                self.ia_queries.append(query["query"])
                return 200, self.ia_results.get(query["query"], [])
        return 404, {}


def alabala(name, size, infohash, seeders=30, bg=True):
    """A Prowlarr search result from AlaBala (shape of a 2026-12-29 response)."""
    return {
        "title": name + (" (BG audio)" if bg else ""), "size": size, "infoHash": infohash.upper(),
        "seeders": seeders, "indexer": "AlaBala", "indexerId": 67, "protocol": "torrent",
        "downloadUrl": f"http://prowlarr/67/download?apikey=pkey&link=L{infohash[:6]}&file={urllib.parse.quote(name)}",
    }


def archive(name, size, infohash, seeders=0):
    """A Prowlarr search result from Internet Archive: web-seeded, often 0 seeders."""
    return {
        "title": name, "size": size, "infoHash": infohash.upper(), "seeders": seeders,
        "indexer": "Internet Archive", "indexerId": 68, "protocol": "torrent",
        "downloadUrl": f"http://prowlarr/68/download?apikey=pkey&link=L{infohash[:6]}&file={urllib.parse.quote(name)}",
    }


class FakeStremio:
    """The streaming server: a torrent's file list once /create started it."""

    def __init__(self):
        self.files: dict[str, list[tuple[str, int]]] = {}
        self.started: list[str] = []

    def handle(self, method, path, form, headers):
        m = re.match(r"^/([0-9a-f]{40})/(create|stats\.json)$", path)
        if m and m.group(2) == "create" and method == "POST":
            self.started.append(m.group(1))
            return 200, {}
        if m and method == "GET":
            if m.group(1) not in self.started or m.group(1) not in self.files:
                return 200, "null"
            return 200, {"files": [{"name": n, "path": f"t/{n}", "length": size} for n, size in self.files[m.group(1)]]}
        return 404, {}


class FakeWeb:
    """fetch(method, url, form, headers): routes by base URL to a fake."""

    def __init__(self, root):
        self.aio, self.rd, self.qb = FakeAio(), FakeRD(), FakeQB(root)
        self.prowlarr = FakeProwlarr()
        self.stremio = FakeStremio()
        self.metas: dict[tuple[str, str], dict] = {}
        self.bg_metas: dict[tuple[str, str], dict] = {}
        self.down: set[str] = set()

    def __call__(self, method, url, form=None, headers=None, timeout=60):
        headers = headers or {}
        for base, fake in (
            ("http://aio", self.aio),
            ("https://api.real-debrid.com/rest/1.0", self.rd),
            ("http://qb/api/v2", self.qb),
            ("http://prowlarr", self.prowlarr),
            ("http://stremio", self.stremio),
        ):
            if url.startswith(base + "/"):
                if base in self.down:
                    raise OSError("connection refused")
                status, body = fake.handle(method, url[len(base):], form, headers)
                return status, (body if isinstance(body, str) else json.dumps(body) if body is not None else "").encode()
        m = re.match(r"^http://cinemeta(-bg)?/meta/(movie|series)/(tt\d+)\.json$", url)
        if m:
            meta = (self.bg_metas if m.group(1) else self.metas).get((m.group(2), m.group(3)))
            return (200, json.dumps({"meta": meta}).encode()) if meta else (404, b"{}")
        raise AssertionError(f"unexpected URL {url}")


class FakeUpstream:
    """What urllib.request.urlopen returns, for the Real-Debrid proxy."""

    def __init__(self, data: bytes, rng: str | None):
        start, end = 0, len(data) - 1
        self.status = 200
        self.headers = {"Content-Type": "video/x-matroska", "Accept-Ranges": "bytes"}
        if rng:
            a, _, b = rng[6:].partition("-")
            start, end = int(a), int(b) if b else len(data) - 1
            self.status = 206
            self.headers["Content-Range"] = f"bytes {start}-{end}/{len(data)}"
        self.headers["Content-Length"] = str(end - start + 1)
        self.body = io.BytesIO(data[start : end + 1])

    def read(self, n=-1):
        return self.body.read(n)

    def close(self):
        pass


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = os.path.join(self.tmp.name, "media")
        os.makedirs(self.root)
        self.clips = os.path.join(self.tmp.name, "clips")
        os.makedirs(self.clips)
        for kind in saves.CLIPS:
            for lang in ("en", "bg"):
                with open(os.path.join(self.clips, f"{kind}-{lang}.mp4"), "wb") as f:
                    f.write(f"clip {kind} {lang}".encode())
        self.web = FakeWeb(self.root)
        self.now = T0
        self.opened: list[tuple[str, str | None]] = []
        self.upstream_bytes = bytes(range(250)) * 4  # 1000 bytes
        self.logs: list[str] = []
        self.web.metas[("series", UNDERCOVER)] = {"name": "Undercover", "videos": []}
        self.web.metas[("movie", INCEPTION)] = {"name": "Inception", "year": 2010}
        self.saves = self.make()

    def make(self, **overrides):
        cfg = saves.Config(
            db_path=os.path.join(self.tmp.name, "saves.db"),
            root=self.root,
            clips_dir=self.clips,
            accounts={
                "viktor": saves.Account("viktor", "en", "original", None, "https://lib.example"),
                "emo": saves.Account("emo", "bg", "Bulgarian", "sofia", "https://lib-lan.example"),
            },
            aio_base="http://aio",
            aio_uuid="uuid",
            aio_password="pw",
            rd_key="rdkey",
            qb_base="http://qb/api/v2",
            cinemeta_base="http://cinemeta",
            token=TOKEN,
            **{"prowlarr_base": "http://prowlarr", "prowlarr_key": "pkey", "bg_meta_base": "http://cinemeta-bg", "stremio_base": "http://stremio", **overrides},
        )
        return saves.Saves(cfg, fetch=self.web, opener=self.open, clock=lambda: self.now, log=self.logs.append, wait=self.wait)

    # A tap waits up to 20 s for a playable copy. The fake wait moves the
    # clock; with self.worker on, it also lets the worker serve the tapped save.
    worker = False

    def wait(self, seconds):
        self.now += seconds
        if self.worker:
            self.saves.serve_urgent()

    def open(self, url, rng):
        self.opened.append((url, rng))
        up = FakeUpstream(self.upstream_bytes, rng)
        up.headers["Content-Type"] = getattr(self, "upstream_type", up.headers["Content-Type"])
        return up

    def tearDown(self):
        self.saves.close()
        self.tmp.cleanup()

    def all_rows(self, account, kind, vid):
        top, end = self.saves.rows(account, kind, vid)
        return top + end

    def labels(self, account, kind, vid):
        return [r["title"].split("\n")[0] for r in self.all_rows(account, kind, vid)]

    def row(self, account, kind, vid, label):
        for r in self.all_rows(account, kind, vid):
            if r["title"].split("\n")[0] == label:
                return r
        raise AssertionError(f"no row {label!r} in {self.labels(account, kind, vid)}")

    def tap(self, account, url):
        """What a player gets for a row's URL: ('clip', kind) or ('play', ...)."""
        path = urllib.parse.urlsplit(url).path
        _, token, _, acct, action, vid = path.split("/", 5)
        self.assertEqual((token, acct), (TOKEN, account))
        return self.saves.tap(account, action, urllib.parse.unquote(vid))

    def episode(self, n, res="1080p", size=1000, infohash=None, audio="Bulgarian", group="BULTOR"):
        name = f"Undercover 2011 s06e{n:02d} {res} WEB-DL BULGARIAN AVC AAC-{group}.mp4"
        return p2p(name, res, size, infohash or f"{n:040x}", name, audio)


class AlaBalaTests(Base):
    """AlaBala is a private tracker: every torrent from it is downloaded by
    qBittorrent (never Real-Debrid) and seeded 72 hours or to ratio 1."""

    E8 = "Под Прикритие.S06E08.1080p.HDTVRip.x265-DEViSE.mkv"

    def setUp(self):
        super().setUp()
        self.web.bg_metas[("series", UNDERCOVER)] = {"name": "Под прикритие", "videos": []}
        self.h = "d" * 40
        row = alabala(self.E8, 2000, self.h)
        self.web.prowlarr.results["Под прикритие S06E08"] = [row]
        self.web.qb.url_hashes["Ldddddd"] = self.h
        self.web.qb.contents[self.h] = [(self.E8, 2000)]
        self.vid = f"{UNDERCOVER}:6:8"

    def saved_by_emo(self):
        # AIOStreams has only an English-audio copy; emo puts Bulgarian first.
        self.web.aio.streams[("sofia", self.vid)] = [self.episode(8, audio="English", infohash=HASH_A)]
        self.saves.tap("emo", "v", self.vid)
        self.saves.run_cycle()

    def test_a_bulgarian_copy_comes_from_alabala_through_qbittorrent(self):
        self.saved_by_emo()
        self.assertIn("Под прикритие S06E08", self.web.prowlarr.queries)
        self.assertEqual(self.web.rd.calls, [])
        added = self.web.qb.added_urls
        self.assertEqual(len(added), 1)
        self.assertIn("apikey=pkey", added[0])
        t = self.web.qb.torrents[self.h]
        self.assertEqual((t["category"], t["save_path"]), ("stremio", f"/downloads/stremio/{UNDERCOVER}"))
        # The site's rule: seed 72 hours within a week, or to ratio 1.
        self.assertEqual((t.get("ratio_limit"), t.get("seeding_time_limit")), ("1", "4320"))
        self.web.qb.complete(self.h)
        self.saves.run_cycle()
        self.now += 180
        self.assertEqual(self.saves.tap("emo", "v", self.vid)[0], "server")
        # The database keeps no Prowlarr key.
        dump = "\n".join(self.saves.db.iterdump())
        self.assertNotIn("pkey", dump)

    def test_sources_all_alabala_and_internet_archive_are_asked_every_try_and_zamunda_never(self):
        # Zamunda reaches saves through AIOStreams, so Prowlarr is not asked for it.
        ep = self.episode(8, infohash=HASH_A)
        self.web.aio.streams[(None, self.vid)] = [ep]
        self.web.rd.files[HASH_A] = [(ep["behaviorHints"]["filename"], 1000)]
        self.saves.tap("viktor", "v", self.vid)
        self.saves.run_cycle()
        self.assertEqual(sorted(self.web.prowlarr.queries), ["Undercover S06E08", "Под прикритие S06E08"])
        self.assertEqual(sorted(self.web.prowlarr.ia_queries), ["Undercover S06E08", "Под прикритие S06E08"])
        self.assertNotIn("34", self.web.prowlarr.searched)

    def test_sources_all_an_alabala_release_wins_over_aiostreams_when_it_ranks_higher(self):
        # Viktor's account, no Bulgarian preference: AlaBala's 2000-byte file beats AIOStreams' 1000.
        ep = self.episode(8, infohash=HASH_A)
        self.web.aio.streams[(None, self.vid)] = [ep]
        self.web.rd.files[HASH_A] = [(ep["behaviorHints"]["filename"], 1000)]
        self.saves.tap("viktor", "v", self.vid)
        self.saves.run_cycle()
        self.assertEqual(self.web.rd.calls, [])
        self.assertEqual(list(self.web.qb.torrents), [self.h])

    def test_sources_all_alabala_still_counts_while_aiostreams_fails(self):
        # A tap has a viewer waiting: it picks from the sources that answered.
        self.web.down.add("http://aio")
        self.worker = True
        self.saves.tap("emo", "v", self.vid)
        self.assertEqual(list(self.web.qb.torrents), [self.h])
        self.assertTrue(any("AIOStreams failed" in line for line in self.logs))

    def test_a_release_of_another_title_is_not_taken(self):
        other = alabala("Тед Ласо.S06E08.1080p.WEB.mkv", 2000, "e" * 40)
        self.web.prowlarr.results["Под прикритие S06E08"] = [other]
        self.saves.tap("emo", "v", self.vid)
        self.saves.run_cycle()
        self.assertEqual(self.web.qb.added_urls, [])

    def test_a_season_pack_is_not_taken(self):
        # A pack owes seeding for every episode in it, so only single episodes come from AlaBala.
        pack = alabala("Под Прикритие.S06.1080p.HDTVRip.x265-DEViSE", 20000, "f" * 40)
        self.web.prowlarr.results["Под прикритие S06E08"] = [pack]
        self.saves.tap("emo", "v", self.vid)
        self.saves.run_cycle()
        self.assertEqual(self.web.qb.added_urls, [])

    def test_a_copy_is_kept_seeding_until_72_hours_or_ratio_1(self):
        self.saved_by_emo()
        self.web.qb.complete(self.h)
        self.saves.run_cycle()
        t = self.web.qb.torrents[self.h]
        t.update({"ratio": 0.2, "seeding_time": 3600})
        self.saves.tap("emo", "remove", self.vid)
        self.saves.run_cycle()
        self.assertIn(self.h, self.web.qb.torrents)
        t["seeding_time"] = 72 * 3600
        self.now += 72 * 3600
        self.saves.run_cycle()
        self.assertNotIn(self.h, self.web.qb.torrents)

    def test_rows_state_where_an_alabala_copy_shows_its_seeding_duty_until_it_is_met(self):
        self.saved_by_emo()
        copy_id = self.saves.copy_of("emo", self.vid)["id"]
        self.saves.put_save("viktor", self.vid, self.now)
        self.saves.attach(copy_id, "viktor")
        self.web.qb.complete(self.h)
        self.saves.run_cycle()
        t = self.web.qb.torrents[self.h]
        t.update({"ratio": 0.31, "seeding_time": 14 * 3600 + 100})
        lines = self.saves.rows("viktor", "series", self.vid)[0][0]["title"].split("\n")
        self.assertEqual(lines[:3], ["▶ Plays now", "✅ On our server (AlaBala)", "🌱 Seeding for AlaBala: 14 of 72 h · ratio 0.31"])
        t["seeding_time"] = 72 * 3600
        self.now += 16
        lines = self.saves.rows("viktor", "series", self.vid)[0][0]["title"].split("\n")
        self.assertEqual(lines[:2], ["▶ Plays now", "✅ On our server (AlaBala)"])
        self.assertFalse([line for line in lines if line.startswith("🌱")])

    def test_server_stall_repick_an_alabala_copy_that_downloaded_bytes_stays(self):
        # Dropping it would leave its seeding duty unmet.
        self.saved_by_emo()
        self.web.qb.torrents[self.h]["downloaded"] = 500
        self.now += saves.SERVER_STALL + 1
        self.saves.run_cycle()
        (copy,) = self.saves.q("SELECT * FROM copies WHERE place='server'")
        self.assertEqual(copy["status"], "downloading")
        self.assertIn(self.h, self.web.qb.torrents)

    def test_server_stall_repick_an_alabala_copy_with_no_bytes_is_dropped(self):
        self.saved_by_emo()
        self.now += saves.SERVER_STALL + 1
        self.saves.run_cycle()
        copy = self.saves.one("SELECT * FROM copies WHERE release_key=?", (self.h,))
        self.assertEqual(copy["status"], "dead")
        self.assertNotIn(self.h, self.web.qb.torrents)

    def test_the_server_cap_does_not_delete_a_copy_still_owing_seed_time(self):
        self.saved_by_emo()
        self.web.qb.complete(self.h)
        self.saves.run_cycle()
        self.web.qb.torrents[self.h].update({"ratio": 0.0, "seeding_time": 60})
        self.saves.close()
        self.saves = self.make(cap_bytes=1000)
        self.saves.run_cycle()
        self.assertIn(self.h, self.web.qb.torrents)


class WordsTests(unittest.TestCase):
    def test_cyrillic_titles_match_by_their_words(self):
        self.assertTrue(saves.title_matches("Под прикритие", "Под Прикритие.S06E08.1080p.mkv"))
        self.assertFalse(saves.title_matches("Под прикритие", "Тед Ласо.S04E10.1080p.mkv"))
        self.assertTrue(saves.title_matches("Amélie", "Amelie.2001.1080p.mkv"))


class PickTests(unittest.TestCase):
    GB = 1_000_000_000

    def test_largest_1080p_up_to_6_gb_first(self):
        small = p2p("s", "1080p", 2 * self.GB, HASH_A, "Inception.2010.1080p.small.mkv")
        mid = cached("1080p", 5 * self.GB, "https://x/mid", "Inception.2010.1080p.mid.mkv")
        remux = cached("1080p", 30 * self.GB, "https://x/remux", "Inception.2010.1080p.REMUX.mkv")
        uhd = cached("2160p", 4 * self.GB, "https://x/uhd", "Inception.2010.2160p.mkv")
        self.assertIs(saves.choose([small, mid, remux, uhd], "original"), mid)

    def test_then_2160p_720p_480p(self):
        remux = cached("1080p", 30 * self.GB, "https://x/remux", "Inception.2010.1080p.REMUX.mkv")
        uhd = cached("2160p", 5 * self.GB, "https://x/uhd", "Inception.2010.2160p.mkv")
        hd = cached("720p", 1 * self.GB, "https://x/hd", "Inception.2010.720p.mkv")
        self.assertIs(saves.choose([remux, uhd, hd], "original"), uhd)
        self.assertIs(saves.choose([remux, hd], "original"), hd)
        self.assertIs(saves.choose([remux], "original"), remux)  # nothing fits: the smallest

    def test_uncached_rows_and_rows_of_unknown_size_are_left_out(self):
        uncached = cached("1080p", 2 * self.GB, "https://x/u", "Inception.2010.1080p.mkv")
        uncached["name"] = "🕵️ [RD⏳] Comet 1080p"
        unknown = p2p("u", "1080p", 0, HASH_B, "Inception.2010.1080p.mkv")
        external = {"name": "x", "externalUrl": "https://x", "behaviorHints": {"videoSize": 5}}
        self.assertEqual(saves.candidates([uncached, unknown, external], ["Inception"], INCEPTION), [])

    def test_files_named_after_another_title_or_episode_are_left_out(self):
        moreau = cached("720p", self.GB, "https://x/m", "The Island of Dr. Moreau (1996) 720p.mkv")
        right = cached("720p", self.GB, "https://x/r", "Inception.2010.720p.mkv")
        self.assertEqual(saves.candidates([moreau, right], ["Inception"], INCEPTION), [right])
        e2 = p2p("e", "1080p", self.GB, HASH_A, "Undercover 2011 s06e02 1080p.mp4")
        e3 = p2p("e", "1080p", self.GB, HASH_B, "Undercover 2011 s06e03 1080p.mp4")
        self.assertEqual(saves.candidates([e2, e3], ["Undercover"], f"{UNDERCOVER}:6:3"), [e3])

    def test_pick_title_names_the_bulgarian_name_in_latin_letters_counts(self):
        names = saves.title_names("Ivan and Alexandra", "1952: Иван и Александра")
        latin = p2p("l", "1080p", self.GB, HASH_A, "1952.Ivan.i.Aleksandra.2023.1080p.WEB-DL.mkv")
        cyrillic = p2p("c", "1080p", self.GB, HASH_B, "1952 Иван и Александра 2023 1080p.mkv")
        english = cached("1080p", self.GB, "https://x/e", "Ivan.and.Alexandra.2023.1080p.mkv")
        other = cached("1080p", self.GB, "https://x/o", "The.Island.of.Dr.Moreau.1996.1080p.mkv")
        self.assertEqual(saves.candidates([latin, cyrillic, english, other], names, "tt0000001"), [latin, cyrillic, english])

    def test_pick_title_names_transliterate_with_the_streamlined_system(self):
        self.assertEqual(saves.latin("Щастие Юлия Жоро Цеца Чичо Шопи Хъш Йоан Ябълка Синьо"),
                         "Shtastie Yuliya Zhoro Tsetsa Chicho Shopi Hash Yoan Yabalka Sinyo")
        self.assertEqual(saves.title_names("Inception", None), ["Inception"])
        self.assertEqual(saves.title_names("Inception", "Inception"), ["Inception"])

    def test_pick_skip_dead_a_torrent_with_0_seeders_is_left_out_and_an_unknown_count_stays(self):
        dead = p2p("d", "1080p", 5 * self.GB, HASH_A, "Inception.2010.1080p.d.mkv")
        dead["description"] = dead["description"].replace("👥 12", "👥 0")
        unknown = p2p("u", "1080p", self.GB, HASH_B, "Inception.2010.1080p.u.mkv")
        unknown["description"] = "no count"
        prowlarr_dead = {"infoHash": "d" * 40, "seeders": 0, "torrent": "http://p/1",
                         "behaviorHints": {"filename": "Inception.2010.1080p.p.mkv", "videoSize": 3 * self.GB}}
        self.assertIsNone(saves.seeders_of(unknown))
        dropped = collections.Counter()
        pool = saves.candidates([dead, unknown, prowlarr_dead], ["Inception"], INCEPTION, dropped=dropped)
        self.assertEqual(pool, [unknown])
        self.assertEqual(dropped["0 seeders"], 2)
        self.assertIs(saves.choose(pool, "original"), unknown)

    def test_emo_gets_bulgarian_audio_first_even_at_a_lower_resolution(self):
        english = cached("1080p", 4 * self.GB, "https://x/en", "Shrek.2.2004.1080p.mkv", audio="English")
        bulgarian = cached("720p", 2 * self.GB, "https://x/bg", "Shrek.2.2004.720p.BG.mkv", audio="Bulgarian | English")
        self.assertIs(saves.choose([english, bulgarian], "Bulgarian"), bulgarian)
        self.assertIs(saves.choose([english, bulgarian], "original"), english)

    def test_pick_seeders_a_torrent_with_5_seeders_beats_a_larger_one_with_fewer(self):
        big = p2p("b", "1080p", 5 * self.GB, HASH_A, "Inception.2010.1080p.big.mkv")
        big["description"] = big["description"].replace("👥 12", "👥 4")
        small = p2p("s", "1080p", 2 * self.GB, HASH_B, "Inception.2010.1080p.small.mkv")
        small["description"] = small["description"].replace("👥 12", "👥 5")
        self.assertIs(saves.choose([big, small], "original"), small)
        # Unknown seeders count as none; Prowlarr rows carry the number itself.
        unknown = p2p("u", "1080p", 5 * self.GB, HASH_C, "Inception.2010.1080p.u.mkv")
        unknown["description"] = "no count"
        prowlarr = {"infoHash": "d" * 40, "seeders": 7, "torrent": "http://p/1",
                    "behaviorHints": {"filename": "Inception.2010.1080p.p.mkv", "videoSize": self.GB}}
        self.assertIs(saves.choose([unknown, prowlarr], "original"), prowlarr)
        # Resolution still comes first: a poorly seeded 1080p beats a well seeded 720p.
        hd = p2p("h", "720p", self.GB, HASH_C, "Inception.2010.720p.mkv")
        self.assertIs(saves.choose([big, hd], "original"), big)

    def test_emo_without_a_bulgarian_copy_gets_the_usual_pick(self):
        english = cached("1080p", 4 * self.GB, "https://x/en", "Shrek.2.2004.1080p.mkv", audio="English")
        self.assertIs(saves.choose([english], "Bulgarian"), english)


class SaveFlowTests(Base):
    def test_save_then_status_then_play_on_the_same_url(self):
        vid = f"{UNDERCOVER}:6:8"
        self.web.aio.streams[(None, vid)] = [self.episode(8, infohash=HASH_A)]
        self.web.rd.files[HASH_A] = [(self.episode(8)["behaviorHints"]["filename"], 1000)]
        self.web.rd.step = 45
        save = self.row("viktor", "series", vid, "Save this episode")
        self.assertIn("Save the season from here", self.labels("viktor", "series", vid))
        url = save["url"]
        self.assertEqual(url, f"https://lib.example/{TOKEN}/a/viktor/v/{vid}")
        self.assertEqual(self.tap("viktor", url), ("clip", "saving"))
        self.saves.run_cycle()  # search, add to Real-Debrid, select files
        self.saves.run_cycle()  # 45%
        status = self.saves.rows("viktor", "series", vid)[0][0]  # its info call: 90%
        self.assertEqual(status["url"], url)
        lines = status["title"].split("\n")
        self.assertEqual(lines[0], "▶ Plays now, still saving")
        self.assertIn("⚡ Real-Debrid 90% · 0 KB/s", lines)
        self.assertIn("Remove save", self.labels("viktor", "series", vid))
        self.now += 300
        # The public torrent plays through the streaming server while it downloads.
        self.assertEqual(self.tap("viktor", url)[0], "stream")
        self.saves.run_cycle()  # downloaded
        saved = self.saves.rows("viktor", "series", vid)[0][0]
        self.assertEqual((saved["url"], saved["title"].split("\n")[:2]), (url, ["▶ Plays now", "✅ On Real-Debrid (torrent)"]))
        play = self.tap("viktor", url)
        self.assertEqual(play[0], "rd")

    def test_copy_rd_ready_first_a_cached_release_plays_on_the_first_tap(self):
        film = cached("1080p", 1000, "https://aiostreams-direct.viktorbarzin.me/api/v1/proxy/x/Inception.mkv", "Inception.2010.1080p.mkv")
        self.web.aio.streams[(None, INCEPTION)] = [film]
        self.worker = True
        url = self.row("viktor", "movie", INCEPTION, "Save this film")["url"]
        start = self.now
        kind, copy = self.tap("viktor", url)
        self.assertEqual((kind, copy["place"], copy["status"]), ("rd", "rd", "ready"))
        self.assertLessEqual(self.now - start, 1)
        self.assertEqual(self.web.qb.calls, [])  # a cached release needs no server copy

    def test_a_cached_copy_plays_through_aiostreams_inside_the_cluster(self):
        film = cached("1080p", 1000, "https://aiostreams-direct.viktorbarzin.me/api/v1/proxy/abc/Inception.mkv", "Inception.2010.1080p.mkv")
        self.web.aio.streams[(None, INCEPTION)] = [film]
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        self.now += 180
        _, copy = self.saves.tap("viktor", "v", INCEPTION)
        self.assertEqual(self.saves.upstream_url(copy), "http://aio/api/v1/proxy/abc/Inception.mkv")
        self.assertEqual(self.web.rd.calls, [])

    def test_emo_searches_his_variant_and_uses_his_own_host(self):
        vid = f"{UNDERCOVER}:6:8"
        url = self.row("emo", "series", vid, "Запази този епизод")["url"]
        self.assertTrue(url.startswith(f"https://lib-lan.example/{TOKEN}/a/emo/v/"))
        self.saves.tap("emo", "v", vid)
        self.saves.run_cycle()
        self.assertEqual(self.web.aio.calls, [("sofia", vid)])

    def test_bulgarian_labels_for_emo(self):
        vid = f"{UNDERCOVER}:6:8"
        self.assertEqual(self.labels("emo", "series", vid), ["Запази този епизод", "Запази сезона оттук"])
        self.assertEqual(self.labels("emo", "movie", INCEPTION), ["Запази този филм"])
        self.saves.tap("emo", "v", vid)
        self.assertEqual(self.labels("emo", "series", vid), ["Запазва се", "Премахни"])
        self.assertEqual(self.saves.tap("emo", "v", vid), ("clip", "saving"))
        self.assertEqual(self.saves.clip_path("emo", "saved"), os.path.join(self.clips, "saved-bg.mp4"))
        self.assertEqual(saves.manifest(self.saves.accounts["emo"])["catalogs"][0]["name"], "Запазени")

    def test_save_and_remove_rows_go_last_and_the_status_stays_on_top(self):
        vid = f"{UNDERCOVER}:6:8"
        top, end = self.saves.rows("viktor", "series", vid)
        self.assertEqual(([r["title"] for r in top], [r["title"] for r in end]), ([], ["Save this episode", "Save the season from here"]))
        self.saves.tap("viktor", "v", vid)
        top, end = self.saves.rows("viktor", "series", vid)
        self.assertEqual(([r["title"] for r in top], [r["title"] for r in end]), (["Saving"], ["Remove save"]))

    def test_emo_sees_a_short_stream_row_for_a_saved_copy(self):
        # Quality on the left; language and size, then how it plays as a green light; no file name.
        film = cached("2160p", 23_400_000_000, "https://x/bg", "Inception.2010.2160p.BGAUDIO.mkv", audio="Bulgarian | English")
        self.web.aio.streams[("sofia", INCEPTION)] = [film]
        self.saves.tap("emo", "v", INCEPTION)
        self.saves.run_cycle()
        saved = self.saves.rows("emo", "movie", INCEPTION)[0][0]
        self.assertEqual((saved["name"], saved["title"]), ("4K", "🇧🇬 БГ аудио · 23.4 GB\n🟢 Запазено"))

    def test_emo_sees_the_first_language_when_the_copy_has_no_bulgarian(self):
        film = cached("720p", 1_490_000_000, "https://x/en", "Inception.2010.720p.mkv", audio="English | French")
        self.web.aio.streams[("sofia", INCEPTION)] = [film]
        self.saves.tap("emo", "v", INCEPTION)
        self.saves.run_cycle()
        saved = self.saves.rows("emo", "movie", INCEPTION)[0][0]
        self.assertEqual((saved["name"], saved["title"]), ("720p", "Английски · 1.49 GB\n🟢 Запазено"))

    def test_emo_sees_an_unknown_language_and_sd_when_neither_is_known(self):
        film = cached("480p", 700_000_000, "https://x/dvd", "Inception.DVDRip.XviD.mkv")
        film["behaviorHints"]["bingeGroup"] = "com.aiostreams.viren070|DVDRip"
        self.web.aio.streams[("sofia", INCEPTION)] = [film]
        self.saves.tap("emo", "v", INCEPTION)
        self.saves.run_cycle()
        saved = self.saves.rows("emo", "movie", INCEPTION)[0][0]
        self.assertEqual((saved["name"], saved["title"]), ("SD", "❔ Неизвестен език · 700 MB\n🟢 Запазено"))

    def test_viktor_keeps_the_long_rows(self):
        film = cached("1080p", 1000, "https://x/en", "Inception.2010.1080p.mkv", audio="English")
        self.web.aio.streams[(None, INCEPTION)] = [film]
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        saved = self.saves.rows("viktor", "movie", INCEPTION)[0][0]
        self.assertEqual(saved["name"], "Our server\n1080p")
        self.assertEqual(saved["title"].split("\n"), ["▶ Plays now", "✅ On Real-Debrid (Real-Debrid cached)", "English · Inception.2010.1080p.mkv · 💾 0.00 GB"])

    def test_torrent_rows_come_from_the_torrent_variant(self):
        # Since 2026-11-24 Viktor's main AIOStreams config returns no torrent
        # rows; its "p2p" variant does. A save asks both and picks from all.
        self.saves.close()
        self.saves = self.make(torrent_variant="p2p")
        vid = f"{UNDERCOVER}:6:8"
        ep = self.episode(8, infohash=HASH_A)
        self.web.aio.streams[("p2p", vid)] = [ep]
        self.web.rd.files[HASH_A] = [(ep["behaviorHints"]["filename"], 1000)]
        self.saves.tap("viktor", "v", vid)
        self.saves.run_cycle()
        self.assertIn((None, vid), self.web.aio.calls)
        self.assertIn(("p2p", vid), self.web.aio.calls)
        self.assertIn(("POST", "/torrents/addMagnet"), self.web.rd.calls)

    def test_rd_refusal_falls_back_to_qbittorrent(self):
        vid = f"{UNDERCOVER}:6:8"
        ep = self.episode(8, infohash=HASH_A)
        name = ep["behaviorHints"]["filename"]
        self.web.aio.streams[(None, vid)] = [ep]
        self.web.rd.refuse.add(HASH_A)
        self.web.qb.contents[HASH_A] = [(name, 1000)]
        self.saves.tap("viktor", "v", vid)
        self.saves.run_cycle()
        add = [f for p, f in self.web.qb.calls if p == "/torrents/add"]
        self.assertEqual(len(add), 1)
        self.assertEqual((add[0]["category"], add[0]["savepath"]), ("stremio", f"/downloads/stremio/{UNDERCOVER}"))
        self.assertIn(f"btih:{HASH_A}", add[0]["urls"])
        self.saves.run_cycle()
        self.assertEqual(self.web.qb.torrents[HASH_A]["ratio_limit"], "1")
        self.web.qb.complete(HASH_A)
        self.saves.run_cycle()
        self.now += 180
        play = self.saves.tap("viktor", "v", vid)
        self.assertEqual(play[0], "server")
        self.assertEqual(play[1], os.path.join(self.root, UNDERCOVER, name))

    def test_rd_without_progress_for_two_hours_falls_back(self):
        vid = f"{UNDERCOVER}:6:8"
        self.web.aio.streams[(None, vid)] = [self.episode(8, infohash=HASH_A)]
        self.web.rd.files[HASH_A] = [("Undercover 2011 s06e08 1080p.mp4", 1000)]
        self.web.rd.stalled.add(HASH_A)
        self.saves.tap("viktor", "v", vid)
        self.saves.run_cycle()
        self.now += 3600
        self.saves.run_cycle()
        self.assertEqual(len(self.web.rd.torrents), 1)
        self.now += 3601
        self.saves.run_cycle()
        self.assertEqual(self.web.rd.torrents, {})  # deleted on Real-Debrid
        self.assertIn(HASH_A, self.web.qb.torrents)

    def test_a_429_stops_the_cycle(self):
        self.web.aio.streams[(None, INCEPTION)] = [p2p("i", "1080p", 1000, HASH_A, "Inception.2010.1080p.mkv")]
        self.web.aio.streams[(None, f"{UNDERCOVER}:6:8")] = [self.episode(8, infohash=HASH_B)]
        self.web.rd.fail_with = 429
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.tap("viktor", "v", f"{UNDERCOVER}:6:8")
        self.saves.run_cycle()
        self.assertEqual(len(self.web.rd.calls), 1)
        self.assertTrue(any("429" in line for line in self.logs))
        # The first save's server copy started before Real-Debrid answered; the second save waits.
        self.assertEqual(list(self.web.qb.torrents), [HASH_A])

    def test_remove_and_try_again_are_their_own_urls(self):
        vid = f"{UNDERCOVER}:6:8"
        self.saves.tap("viktor", "v", vid)
        remove = self.row("viktor", "series", vid, "Remove save")["url"]
        self.assertTrue(remove.endswith(f"/a/viktor/remove/{vid}"))
        self.assertEqual(self.tap("viktor", remove), ("clip", "removed"))
        self.assertEqual(self.labels("viktor", "series", vid), ["Save this episode", "Save the season from here"])


class TitleNamesTests(Base):
    IVAN = "tt0000001"

    def setUp(self):
        super().setUp()
        self.web.metas[("movie", self.IVAN)] = {"name": "Ivan and Alexandra", "year": 2023}
        self.web.bg_metas[("movie", self.IVAN)] = {"name": "1952: Иван и Александра"}

    def test_pick_title_names_a_file_named_in_latin_letters_is_saved(self):
        name = "1952.Ivan.i.Aleksandra.2023.1080p.WEB-DL.mkv"
        self.web.aio.streams[(None, self.IVAN)] = [p2p("i", "1080p", 1000, HASH_A, name)]
        self.web.rd.files[HASH_A] = [(name, 1000)]
        self.saves.put_save("viktor", self.IVAN, self.now)
        self.saves.run_cycle()
        self.assertEqual({c["release"] for c in self.saves.q("SELECT * FROM copies")}, {name})

    def test_why_nothing_a_try_that_places_nothing_says_why_in_one_line(self):
        other = p2p("o", "1080p", 1000, HASH_A, "The.Island.of.Dr.Moreau.1996.1080p.mkv")
        empty = p2p("e", "1080p", 0, HASH_B, "1952.Ivan.i.Aleksandra.2023.1080p.mkv")
        dead = p2p("d", "1080p", 1000, HASH_C, "1952.Ivan.i.Aleksandra.2023.720p.mkv")
        dead["description"] = dead["description"].replace("👥 12", "👥 0")
        self.web.aio.streams[(None, self.IVAN)] = [other, empty, dead]
        self.saves.put_save("viktor", self.IVAN, self.now)
        self.saves.run_cycle()
        self.assertEqual([line for line in self.logs if line.startswith("no copy")],
                         [f"no copy of {self.IVAN} for viktor yet: 3 rows; dropped: title 1, size 1, 0 seeders 1"])
        self.assertEqual(self.saves.q("SELECT * FROM copies"), [])


class FollowTests(Base):
    def test_unaired_episodes_wait_and_their_14_days_start_on_the_air_date(self):
        self.web.metas[("series", UNDERCOVER)]["videos"] = [
            {"season": 6, "episode": 1, "released": "2027-01-10T20:00:00.000Z"},
            {"season": 6, "episode": 2, "released": "2027-01-25T20:00:00.000Z"},
        ]
        e1 = f"{UNDERCOVER}:6:1"
        e2 = f"{UNDERCOVER}:6:2"
        self.web.aio.streams[(None, e1)] = [cached("1080p", 1000, "https://x/e1", "Undercover.S06E01.1080p.mkv")]
        follow = self.row("viktor", "series", e1, "Save the season from here")["url"]
        self.assertEqual(self.tap("viktor", follow), ("clip", "season"))
        self.saves.run_cycle()
        self.assertEqual(self.labels("viktor", "series", e1)[0], "▶ Plays now")
        self.assertEqual(self.labels("viktor", "series", e2)[0], "Saving when it comes out")
        self.assertNotIn((None, e2), self.web.aio.calls)
        air = saves.parse_time("2027-01-25T20:00:00.000Z")
        self.now = air + 60
        self.saves.run_cycle()
        self.assertIn((None, e2), self.web.aio.calls)
        self.assertEqual(self.labels("viktor", "series", e2)[0], "Saving")
        self.now = air + 14 * DAY - 60
        self.saves.run_cycle()
        self.assertEqual(self.labels("viktor", "series", e2)[0], "Saving")
        self.now = air + 14 * DAY + 60
        self.saves.run_cycle()
        self.assertEqual(self.labels("viktor", "series", e2), ["No copy found", "Try again", "Remove save"])
        retry = self.row("viktor", "series", e2, "Try again")["url"]
        self.web.aio.streams[(None, e2)] = [cached("1080p", 1000, "https://x/e2", "Undercover.S06E02.1080p.mkv")]
        self.assertEqual(self.tap("viktor", retry), ("clip", "saving"))
        self.saves.run_cycle()
        self.assertEqual(self.labels("viktor", "series", e2)[0], "▶ Plays now")

    def test_episode_lists_are_fetched_at_most_every_6_hours(self):
        # The episode list comes from a public addon (TMDB on elfhosted); a
        # follow must not ask it on every 5-minute cycle.
        asked, asked_bg = [], []
        web = self.web

        def counting(method, url, form=None, headers=None, timeout=60):
            if url.startswith("http://cinemeta/meta/"):
                asked.append(url)
            elif "/meta/" in url:
                asked_bg.append(url)
            return web(method, url, form=form, headers=headers, timeout=timeout)

        self.saves.fetch = counting
        self.web.metas[("series", UNDERCOVER)]["videos"] = [
            {"season": 6, "episode": 1, "released": "2027-01-10T20:00:00.000Z"},
        ]
        self.saves.tap("viktor", "follow", f"{UNDERCOVER}:6:1")
        for _ in range(10):
            self.saves.run_cycle()
            self.now += 5 * 60
        self.assertEqual(len(asked), 1)
        self.assertLessEqual(len(asked_bg), 1)  # the Bulgarian title, for AlaBala, is cached the same way
        self.now += 6 * 3600
        self.saves.run_cycle()
        self.assertEqual(len(asked), 2)

    def test_episodes_cinemeta_does_not_list_are_looked_for_one_after_another(self):
        # Cinemeta lists no season 6 of Undercover (seen 2026-11-23), so the
        # follow asks AIOStreams for the next episode number every 6 hours.
        e3 = f"{UNDERCOVER}:6:3"
        self.saves.tap("viktor", "follow", f"{UNDERCOVER}:6:1")
        self.web.aio.streams[(None, f"{UNDERCOVER}:6:1")] = [cached("1080p", 1000, "https://x/1", "Undercover.S06E01.1080p.mkv")]
        self.web.aio.streams[(None, f"{UNDERCOVER}:6:2")] = [cached("1080p", 1000, "https://x/2", "Undercover.S06E02.1080p.mkv")]
        self.saves.run_cycle()
        self.assertEqual(self.labels("viktor", "series", f"{UNDERCOVER}:6:2")[0], "▶ Plays now")
        self.assertEqual(self.labels("viktor", "series", e3)[0], "Saving when it comes out")
        self.now += 7 * DAY
        self.web.aio.streams[(None, e3)] = [cached("1080p", 1000, "https://x/3", "Undercover.S06E03.1080p.mkv")]
        self.saves.run_cycle()
        self.assertEqual(self.labels("viktor", "series", e3)[0], "▶ Plays now")
        self.now += 15 * DAY  # no episode 4 for 14 days: the season has ended
        self.saves.run_cycle()
        self.saves.run_cycle()
        self.assertEqual(self.labels("viktor", "series", f"{UNDERCOVER}:6:4")[0], "Save this episode")
        calls = len(self.web.aio.calls)
        self.now += 7 * DAY
        self.saves.run_cycle()
        self.assertEqual(len(self.web.aio.calls), calls)


class WatchedAndCleanupTests(Base):
    def server_copy(self, n, size=1000, accounts=("viktor",), infohash=None):
        vid = f"{UNDERCOVER}:6:{n}"
        ep = self.episode(n, size=size, infohash=infohash)
        h = ep["infoHash"]
        self.web.aio.streams[(None, vid)] = [ep]
        self.web.aio.streams[("sofia", vid)] = [ep]
        self.web.rd.refuse.add(h)
        self.web.qb.contents[h] = [(ep["behaviorHints"]["filename"], size)]
        for a in accounts:
            self.saves.tap(a, "v", vid)
        self.saves.run_cycle()
        self.web.qb.complete(h)
        self.saves.run_cycle()
        self.now += 180
        play = self.saves.tap(accounts[0], "v", vid)
        self.assertEqual(play[0], "server")
        return vid, play[2], h

    def test_watched_means_bytes_past_90_percent_through_the_account_url(self):
        vid, copy_id, _ = self.server_copy(8)
        self.saves.delivered("viktor", copy_id, 0, 500, 1000)
        self.assertFalse(self.saves.watched("viktor", copy_id))
        self.saves.delivered("viktor", copy_id, 985, 1000, 1000)  # the player reading the index at the end
        self.assertFalse(self.saves.watched("viktor", copy_id))
        self.saves.delivered("viktor", copy_id, 500, 920, 1000)
        self.assertTrue(self.saves.watched("viktor", copy_id))

    def test_watched_is_recorded_from_a_real_request(self):
        vid, copy_id, _ = self.server_copy(8)
        server = ThreadingHTTPServer(("127.0.0.1", 0), library.make_handler(self.root, TOKEN, "https://lib.example", self.saves))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            conn = http.client.HTTPConnection("127.0.0.1", server.server_port)
            conn.request("GET", f"/{TOKEN}/a/viktor/v/{vid}", headers={"Range": "bytes=800-"})
            resp = conn.getresponse()
            self.assertEqual((resp.status, len(resp.read())), (206, 200))
            conn.close()
        finally:
            server.shutdown()
            server.server_close()
        self.assertTrue(self.saves.watched("viktor", copy_id))
        self.assertFalse(self.saves.watched("emo", copy_id))

    def test_a_copy_goes_7_days_after_every_saver_watched_it(self):
        vid, copy_id, h = self.server_copy(8, accounts=("viktor", "emo"))
        self.assertEqual(self.saves.tap("emo", "v", vid)[2], copy_id)  # one copy, two savers
        self.saves.delivered("viktor", copy_id, 0, 1000, 1000)
        self.now += 8 * DAY
        self.saves.run_cycle()
        self.assertIn(h, self.web.qb.torrents)  # emo has not watched it
        self.saves.delivered("emo", copy_id, 0, 1000, 1000)
        self.now += 7 * DAY - 60
        self.saves.run_cycle()
        self.assertIn(h, self.web.qb.torrents)
        self.now += 120
        self.saves.run_cycle()
        self.assertNotIn(h, self.web.qb.torrents)
        delete = [f for p, f in self.web.qb.calls if p == "/torrents/delete"]
        self.assertEqual(delete, [{"hashes": h, "deleteFiles": "true"}])
        self.assertEqual(self.labels("viktor", "series", vid)[0], "Save this episode")

    def test_a_torrent_outside_the_stremio_category_is_never_deleted(self):
        # qBittorrent also holds MAM farming and the arr apps; cleanup may only
        # remove what this addon put in its own category.
        vid, copy_id, h = self.server_copy(8)
        self.web.qb.torrents[h]["category"] = "mam-farming"
        self.saves.delivered("viktor", copy_id, 0, 1000, 1000)
        self.now += 8 * DAY
        self.saves.run_cycle()
        self.assertIn(h, self.web.qb.torrents)
        self.assertNotIn("/torrents/delete", [p for p, _ in self.web.qb.calls])

    def test_the_300_gb_cap_deletes_the_oldest_unwatched_copies_first(self):
        old, _, h_old = self.server_copy(1, size=400)
        self.now += DAY
        mid, _, h_mid = self.server_copy(2, size=400)
        self.now += DAY
        self.saves.close()
        self.saves = self.make(cap_bytes=1000)
        new, _, h_new = self.server_copy(3, size=400)
        self.assertNotIn(h_old, self.web.qb.torrents)
        self.assertIn(h_mid, self.web.qb.torrents)
        self.assertIn(h_new, self.web.qb.torrents)

    def test_watched_copies_go_before_unwatched_ones_under_the_cap(self):
        old, _, h_old = self.server_copy(1, size=400)
        self.now += DAY
        mid, mid_copy, h_mid = self.server_copy(2, size=400)
        self.saves.delivered("viktor", mid_copy, 0, 400, 400)
        self.now += DAY
        self.saves.close()
        self.saves = self.make(cap_bytes=1000)
        self.server_copy(3, size=400)
        self.assertIn(h_old, self.web.qb.torrents)
        self.assertNotIn(h_mid, self.web.qb.torrents)

    def test_real_debrid_copies_are_never_deleted(self):
        film = cached("1080p", 1000, "https://x/inception", "Inception.2010.1080p.mkv")
        self.web.aio.streams[(None, INCEPTION)] = [film]
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        self.now += 180
        _, copy = self.saves.tap("viktor", "v", INCEPTION)
        self.saves.delivered("viktor", copy["id"], 0, 1000, 1000)
        self.now += 60 * DAY
        self.saves.close()
        self.saves = self.make(cap_bytes=1)
        self.saves.run_cycle()
        self.assertEqual(self.saves.tap("viktor", "v", INCEPTION)[0], "rd")
        self.assertFalse(any(m == "DELETE" for m, _ in self.web.rd.calls))

    def test_remove_on_a_real_debrid_copy_only_removes_the_save(self):
        vid = f"{UNDERCOVER}:6:8"
        self.web.aio.streams[(None, vid)] = [self.episode(8, infohash=HASH_A)]
        self.web.aio.streams[("sofia", vid)] = [self.episode(8, infohash=HASH_A)]
        self.web.rd.files[HASH_A] = [("Undercover 2011 s06e08 1080p.mp4", 1000)]
        self.web.rd.step = 100
        self.saves.tap("viktor", "v", vid)
        self.saves.tap("emo", "v", vid)
        for _ in range(3):
            self.saves.run_cycle()
        self.now += 180
        self.assertEqual(self.saves.tap("viktor", "v", vid)[0], "rd")
        self.assertEqual(self.saves.tap("viktor", "remove", vid), ("clip", "removed"))
        self.assertEqual(self.labels("viktor", "series", vid)[0], "Save this episode")
        self.assertEqual(self.saves.tap("emo", "v", vid)[0], "rd")
        self.assertEqual(self.saves.tap("emo", "remove", vid), ("clip", "removed"))
        self.assertFalse(any(m == "DELETE" for m, _ in self.web.rd.calls))
        self.assertEqual(len(self.web.rd.torrents), 1)
        self.assertEqual(self.saves.count_copies(), 1)  # kept for the next saver of this release

    def test_remove_by_the_last_saver_deletes_a_server_copy(self):
        vid, _, h = self.server_copy(8, accounts=("viktor", "emo"))
        self.saves.tap("viktor", "remove", vid)
        self.assertIn(h, self.web.qb.torrents)
        self.saves.tap("emo", "remove", vid)
        self.assertNotIn(h, self.web.qb.torrents)

    def test_savers_wanting_different_releases_get_different_copies(self):
        vid = f"{UNDERCOVER}:6:8"
        original = self.episode(8, infohash=HASH_A, audio=None, group="ORIG")
        dub = self.episode(8, infohash=HASH_B, size=900, audio="Bulgarian", group="BGAUDIO")
        self.web.aio.streams[(None, vid)] = [original, dub]
        self.web.aio.streams[("sofia", vid)] = [original, dub]
        self.web.rd.refuse.update({HASH_A, HASH_B})
        self.web.qb.contents[HASH_A] = [(original["behaviorHints"]["filename"], 1000)]
        self.web.qb.contents[HASH_B] = [(dub["behaviorHints"]["filename"], 900)]
        self.saves.tap("viktor", "v", vid)
        self.saves.tap("emo", "v", vid)
        self.saves.run_cycle()
        self.assertEqual(sorted(self.web.qb.torrents), [HASH_A, HASH_B])


class WatchWhileSavingTests(Base):
    """A tap saves and plays: Real-Debrid when ready, else our server while it downloads."""

    def film(self, size=1000, infohash=HASH_A, file_idx=0):
        row = p2p("i", "1080p", size, infohash, "Inception.2010.1080p.mkv", file_idx=file_idx)
        self.web.aio.streams[(None, INCEPTION)] = [row]
        self.web.rd.files[infohash] = [("Inception.2010.1080p.mkv", size)]
        self.web.qb.contents[infohash] = [("Inception.2010.1080p.mkv", size)]
        return row

    def copies(self):
        return self.saves.q("SELECT * FROM copies ORDER BY id")

    def test_copy_both_at_once_a_public_torrent_goes_to_real_debrid_and_our_server(self):
        self.film()
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        rd, server = self.copies()
        self.assertEqual((rd["place"], rd["status"], server["place"], server["status"]), ("rd", "adding", "server", "downloading"))
        self.assertEqual(rd["release_key"], server["release_key"])
        self.assertEqual((self.saves.savers_of(rd["id"]), self.saves.savers_of(server["id"])), (["viktor"], ["viktor"]))
        self.assertIn(("POST", "/torrents/addMagnet"), self.web.rd.calls)
        add = [f for p, f in self.web.qb.calls if p == "/torrents/add"]
        self.assertEqual(len(add), 1)
        self.assertIn(f"btih:{HASH_A}", add[0]["urls"])
        t = self.web.qb.torrents[HASH_A]
        self.assertEqual((t["seq_dl"], t["f_l_piece_prio"]), (True, True))
        self.assertEqual(self.saves.one("SELECT file_idx FROM copies WHERE id=?", (server["id"],))["file_idx"], 0)
        # A toggle flips: it is sent only while the setting is off.
        self.saves.run_cycle()
        toggles = [p for p, _ in self.web.qb.calls if p.startswith("/torrents/toggle")]
        self.assertEqual(sorted(toggles), ["/torrents/toggleFirstLastPiecePrio", "/torrents/toggleSequentialDownload"])

    def test_copy_both_at_once_a_second_saver_joins_both_copies(self):
        self.film()
        self.web.aio.streams[("sofia", INCEPTION)] = self.web.aio.streams[(None, INCEPTION)]
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        self.saves.tap("emo", "v", INCEPTION)
        self.saves.run_cycle()
        self.assertEqual([sorted(self.saves.savers_of(c["id"])) for c in self.copies()], [["emo", "viktor"], ["emo", "viktor"]])

    def test_copy_both_at_once_a_real_debrid_refusal_ends_only_its_copy(self):
        self.film()
        self.web.rd.refuse.add(HASH_A)
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        rd, server = self.copies()
        self.assertEqual((rd["status"], server["status"]), ("deleted", "downloading"))
        self.assertEqual(len([p for p, _ in self.web.qb.calls if p == "/torrents/add"]), 1)

    def test_copy_both_at_once_a_stalled_real_debrid_copy_ends_and_the_server_copy_stays(self):
        self.film()
        self.web.rd.stalled.add(HASH_A)
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        self.now += 2 * 3600 + 1
        self.saves.run_cycle()
        rd, server = self.copies()
        self.assertEqual((rd["status"], server["status"]), ("deleted", "downloading"))
        self.assertEqual(self.web.rd.torrents, {})

    def test_copy_both_at_once_an_old_real_debrid_copy_without_a_twin_moves_to_our_server(self):
        # Copies made before 2026-12-29 have no server twin: today's fallback stays for them.
        self.film()
        self.web.rd.refuse.add(HASH_A)
        self.saves.put_save("viktor", INCEPTION, self.now)
        copy_id = self.saves.x(
            "INSERT INTO copies (video_id, place, status, pref, release, release_key, infohash, magnet, size, created_at, progress_at) "
            "VALUES (?, 'rd', 'adding', 'original', 'Inception.2010.1080p.mkv', ?, ?, ?, 1000, ?, ?)",
            (INCEPTION, HASH_A, HASH_A, f"magnet:?xt=urn:btih:{HASH_A}", self.now, self.now))
        self.saves.attach(copy_id, "viktor")
        self.saves.run_cycle()
        (copy,) = self.copies()
        self.assertEqual((copy["place"], copy["status"]), ("server", "downloading"))
        self.assertIn(HASH_A, self.web.qb.torrents)

    def test_copy_prowlarr_server_only_internet_archive_goes_to_qbittorrent_in_order(self):
        self.web.prowlarr.ia_results["Inception"] = [archive("Inception 2010 1080p.mkv", 3000, "e" * 40)]
        self.web.qb.url_hashes["Leeeeee"] = "e" * 40
        self.web.qb.contents["e" * 40] = [("Inception 2010 1080p.mkv", 3000)]
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        self.assertEqual(self.web.rd.calls, [])
        (copy,) = self.copies()
        self.assertEqual((copy["place"], copy["flags"].split()[:1]), ("server", ["inorder"]))
        self.assertNotIn("private", copy["flags"])
        self.assertIn("apikey=pkey", self.web.qb.added_urls[0])
        self.assertEqual(len(self.web.qb.added_urls), 1, "qBittorrent's 202 (still fetching) is a taken torrent")
        self.assertFalse([line for line in self.logs if "did not take" in line])
        t = self.web.qb.torrents["e" * 40]
        self.assertEqual((t["seq_dl"], t["f_l_piece_prio"]), (True, True))
        self.assertNotIn("pkey", "\n".join(self.saves.db.iterdump()))

    def test_watch_prowlarr_in_order_a_multi_file_torrent_still_fetches_the_film_end_first(self):
        # An Internet Archive torrent carries a thumbnail and metadata beside the film.
        self.web.prowlarr.ia_results["Inception"] = [archive("Inception 2010 1080p.mkv", 3000, "e" * 40)]
        self.web.qb.url_hashes["Leeeeee"] = "e" * 40
        self.web.qb.contents["e" * 40] = [("Inception 2010 1080p.mkv", 3000), ("__ia_thumb.jpg", 5)]
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        t = self.web.qb.torrents["e" * 40]
        self.assertEqual([f["priority"] for f in t["files"]], [1, 0])
        self.assertEqual((t["seq_dl"], t["f_l_piece_prio"], t.get("ends_first")), (True, True, True))
        self.saves.run_cycle()  # nothing changes: no more toggles
        self.assertEqual(t.get("ends_first"), True)

    def test_tap_plays_a_public_torrent_from_the_streaming_server_while_it_downloads(self):
        self.film()
        self.worker = True
        start = self.now
        kind, info = self.saves.tap("viktor", "v", INCEPTION)
        server = self.copies()[1]
        self.assertEqual((kind, info), ("stream", {"hash": HASH_A, "file_idx": 0, "copy_id": server["id"], "name": "Inception.2010.1080p.mkv"}))
        self.assertLess(self.now - start, 20)

    def test_tap_plays_the_file_index_of_the_film_in_its_torrent(self):
        # The streaming server's index (AIOStreams' fileIdx), not qBittorrent's,
        # which leaves out padding files: here qBittorrent lists the film at 1.
        self.film(file_idx=2)
        self.web.qb.contents[HASH_A] = [("sample.mkv", 50), ("Inception.2010.1080p.mkv", 1000)]
        self.worker = True
        kind, info = self.saves.tap("viktor", "v", INCEPTION)
        self.assertEqual((kind, info["file_idx"]), ("stream", 2))

    def test_tap_plays_a_row_without_a_file_index_by_the_streaming_server_s_own_list(self):
        row = self.film()
        del row["fileIdx"]
        files = [("sample.mkv", 50), ("Inception.2010.1080p.mkv", 1000), ("info.nfo", 1)]
        self.web.qb.contents[HASH_A] = files
        self.web.stremio.files[HASH_A] = [("info.nfo", 1), ("Inception.2010.1080p.mkv", 1000), ("sample.mkv", 50)]
        self.worker = True
        start = self.now
        kind, info = self.saves.tap("viktor", "v", INCEPTION)
        self.assertEqual((kind, info["file_idx"]), ("stream", 1))
        self.assertLess(self.now - start, 20)
        self.assertEqual(self.web.stremio.started, [HASH_A])

    def test_tap_plays_an_in_order_copy_once_its_first_and_last_pieces_are_in(self):
        h = "e" * 40
        self.web.prowlarr.ia_results["Inception"] = [archive("Inception 2010 1080p.mkv", 350, h)]
        self.web.qb.url_hashes["Leeeeee"] = h
        self.web.qb.contents[h] = [("Inception 2010 1080p.mkv", 350)]
        self.worker = True
        self.assertEqual(self.saves.tap("viktor", "v", INCEPTION), ("clip", "saving"))
        self.web.qb.have(h, 0, 3)
        folder = os.path.join(self.root, INCEPTION)
        os.makedirs(folder)
        with open(os.path.join(folder, "Inception 2010 1080p.mkv.!qB"), "wb") as f:
            f.write(b"\0" * 350)
        copy_id = self.copies()[0]["id"]
        self.now += 3  # past the 2 s piece cache
        self.saves.run_cycle()  # the background cycle notes when pieces were done, before anyone taps
        self.now += saves.PIECE_SETTLE
        kind, info = self.saves.tap("viktor", "v", INCEPTION)
        self.assertEqual((kind, info), ("inorder", {"copy_id": copy_id, "path": os.path.join(folder, "Inception 2010 1080p.mkv.!qB"), "size": 350}))

    def test_sources_all_a_failed_aiostreams_variant_places_nothing_from_the_rest(self):
        # In the background a pick from a partial pool would be kept for good; retry instead.
        vid = f"{UNDERCOVER}:6:8"
        self.web.aio.fail.add("sofia")
        self.web.aio.streams[("p2p", vid)] = [self.episode(8, audio="English", infohash=HASH_A)]
        self.saves.close()
        self.saves = self.make(torrent_variant="p2p")
        self.saves.tap("emo", "v", vid)
        self.saves.run_cycle()
        self.assertEqual(self.copies(), [])
        self.web.aio.fail.clear()
        self.web.aio.streams[("sofia", vid)] = [self.episode(8, infohash=HASH_B)]
        self.saves.x("UPDATE saves SET last_try=NULL")
        self.web.qb.contents[HASH_B] = [(self.episode(8)["behaviorHints"]["filename"], 1000)]
        self.web.rd.files[HASH_B] = [(self.episode(8)["behaviorHints"]["filename"], 1000)]
        self.saves.run_cycle()
        self.assertEqual({c["infohash"] for c in self.copies()}, {HASH_B})

    def test_tap_plays_while_a_background_search_hangs(self):
        # Seen live 2026-12-29: a tap right after a restart waited behind the
        # first cycle's slow searches and got the clip. Taps run on their own thread.
        import time as real_time
        hang = threading.Event()
        web = self.web

        def fetch(method, url, form=None, headers=None, timeout=60):
            if "/stream/series/" in url:  # the background save's search never answers
                hang.wait(30)
            return web(method, url, form=form, headers=headers, timeout=timeout)

        self.saves.close()
        self.saves = self.make()
        self.saves.fetch = fetch
        self.saves.aio.fetch = fetch
        self.saves.clock = real_time.monotonic
        self.saves.wait = real_time.sleep
        self.saves.put_save("viktor", f"{UNDERCOVER}:6:8", real_time.monotonic())
        self.film()
        self.web.qb.contents[HASH_A] = [("Inception.2010.1080p.mkv", 1000)]
        try:
            self.saves.start()
            real_time.sleep(0.5)  # the cycle is now stuck in the series search
            started = real_time.monotonic()
            kind, _ = self.saves.tap("viktor", "v", INCEPTION)
            self.assertLess(real_time.monotonic() - started, 10)
            self.assertIn(kind, ("stream", "rd"))
        finally:
            hang.set()

    def test_tap_clip_after_20s_when_nothing_can_play(self):
        self.worker = True
        start = self.now
        self.assertEqual(self.saves.tap("viktor", "v", INCEPTION), ("clip", "saving"))
        self.assertGreaterEqual(self.now - start, 20)
        self.assertLess(self.now - start, 22)
        self.assertEqual(self.saves.save_of("viktor", INCEPTION)["state"], "wanted")
        self.saves.x("UPDATE saves SET state='gave_up'")
        self.assertEqual(self.saves.tap("viktor", "v", INCEPTION), ("clip", "no_copy"))

    def test_tap_clip_after_20s_a_follow_still_answers_with_the_season_clip(self):
        self.worker = True
        self.assertEqual(self.saves.tap("viktor", "follow", f"{UNDERCOVER}:6:8"), ("clip", "season"))

    def test_tap_plays_a_stream_before_qbittorrent_has_the_torrent(self):
        self.film(file_idx=3)
        self.web.qb.contents.pop(HASH_A)  # qBittorrent has no metadata yet
        self.worker = True
        kind, info = self.saves.tap("viktor", "v", INCEPTION)
        self.assertEqual((kind, info["file_idx"]), ("stream", 3))

    def test_tap_plays_an_old_alabala_copy_never_through_the_streaming_server(self):
        # AlaBala copies made before 2026-12-29 carry "private" without "inorder".
        self.saves.put_save("viktor", INCEPTION, self.now)
        copy_id = self.saves.x(
            "INSERT INTO copies (video_id, place, status, pref, release, release_key, infohash, flags, file_idx, stream_idx, "
            "size, created_at, progress_at) VALUES (?, 'server', 'downloading', 'original', 'Inception.2010.1080p.mkv', ?, ?, "
            "'private share', 0, 0, 1000, ?, ?)", (INCEPTION, HASH_A, HASH_A, self.now, self.now))
        self.saves.attach(copy_id, "viktor")
        self.assertNotEqual(self.saves.tap("viktor", "v", INCEPTION)[0], "stream")
        self.assertIsNone(self.saves.play_now("viktor", INCEPTION))

    def test_tap_clip_after_20s_the_clip_s_later_requests_get_the_clip_at_once(self):
        self.worker = True
        self.assertEqual(self.saves.tap("viktor", "v", INCEPTION), ("clip", "saving"))
        self.film()  # a copy could play now, but the player is still reading the clip
        start, searches = self.now, len(self.web.aio.calls)
        self.now += 1
        self.assertEqual(self.saves.tap("viktor", "v", INCEPTION), ("clip", "saving"))
        self.assertEqual((self.now - start, len(self.web.aio.calls)), (1, searches))
        self.now += saves.CLIP_HOLD  # the clip has played: a new tap plays the film
        self.assertEqual(self.saves.tap("viktor", "v", INCEPTION)[0], "stream")

    def test_tap_clip_after_20s_requests_during_one_wait_search_once(self):
        self.saves.put_save("viktor", INCEPTION, self.now)
        self.saves.hurry("viktor", INCEPTION)  # a tap waits; nothing is found
        self.saves.serve_urgent()
        self.now += 1
        self.saves.hurry("viktor", INCEPTION)  # another request while the first still waits
        self.saves.serve_urgent()
        self.assertEqual(len(self.web.aio.calls), 1)
        self.assertEqual(len(self.web.prowlarr.searched), 2)

    def test_tap_plays_sources_are_searched_side_by_side(self):
        # Each search waits until the others have started: one after another, it times out.
        started = threading.Barrier(3, timeout=5)
        handle = self.web.prowlarr.handle

        def slow(method, path, form, headers):
            if path.startswith("/api/v1/search"):
                started.wait()
            return handle(method, path, form, headers)

        self.web.prowlarr.handle = slow
        aio = self.web.aio.handle
        self.web.aio.handle = lambda *a: (started.wait(), aio(*a))[1] if "/stream/" in a[1] else aio(*a)
        self.film()
        self.saves.put_save("viktor", INCEPTION, self.now)
        self.saves.hurry("viktor", INCEPTION)
        self.saves.serve_urgent()
        self.assertEqual(len(self.copies()), 2)

    def test_tap_plays_a_tapped_save_is_tried_again_without_the_6_hour_wait(self):
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()  # nothing found yet
        self.now += 60
        self.film()
        self.saves.run_cycle()
        self.assertEqual(len(self.web.aio.calls), 1)  # the 6-hour wait holds for the worker
        self.worker = True
        self.assertEqual(self.saves.tap("viktor", "v", INCEPTION)[0], "stream")

    def test_tap_plays_the_tapped_save_is_handled_before_the_others(self):
        self.saves.put_save("viktor", f"{UNDERCOVER}:6:8", self.now)
        self.film()
        self.worker = True
        self.assertEqual(self.saves.tap("viktor", "v", INCEPTION)[0], "stream")
        self.assertEqual([vid for _, vid in self.web.aio.calls], [INCEPTION])

    def test_watch_while_saving_available_bytes_counts_finished_pieces_from_an_offset(self):
        self.film(size=1000)
        self.web.qb.contents[HASH_A] = [("sample.mkv", 150), ("Inception.2010.1080p.mkv", 1000)]
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        copy_id = self.copies()[1]["id"]
        # The film spans bytes 150-1149 of the torrent: pieces 1 to 11 of 100 bytes.
        self.assertEqual(self.saves.available_bytes(copy_id, 0), 0)
        self.assertFalse(self.saves.file_ready(copy_id))
        self.web.qb.have(HASH_A, 1, 2, 3, 11)
        self.assertEqual(self.saves.available_bytes(copy_id, 0), 0)  # cached for 2 s
        self.now += 3
        # Just seen done: qBittorrent's node may not have written the bytes to the NFS server yet.
        self.assertEqual(self.saves.available_bytes(copy_id, 0), 0)
        self.assertFalse(self.saves.file_ready(copy_id))
        self.now += saves.PIECE_SETTLE - 1
        self.assertEqual(self.saves.available_bytes(copy_id, 0), 0)
        self.now += 1
        self.assertEqual(self.saves.available_bytes(copy_id, 0), 250)  # up to torrent byte 400
        self.assertEqual(self.saves.available_bytes(copy_id, 100), 150)
        self.assertEqual(self.saves.available_bytes(copy_id, 300), 0)
        self.assertEqual(self.saves.available_bytes(copy_id, 960), 40)  # the tail, to the file's end
        self.assertEqual(self.saves.available_bytes(copy_id, 1000), 0)
        self.assertTrue(self.saves.file_ready(copy_id))

    def test_watch_while_saving_delivered_bytes_mark_a_copy_as_playing_for_10_minutes(self):
        self.film()
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        copy_id = self.copies()[1]["id"]
        self.assertFalse(self.saves.is_playing(copy_id))
        self.saves.delivered("viktor", copy_id, 0, 100, 1000)
        self.now += 599
        self.assertTrue(self.saves.is_playing(copy_id))
        self.now += 2
        self.assertFalse(self.saves.is_playing(copy_id))

    def ready_on_both(self):
        self.film()
        self.web.rd.step = 100
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()  # both copies; Real-Debrid selects files
        self.now += saves.CLIP_HOLD  # the tap's "Saving" clip has played
        return self.copies()

    def test_cleanup_rd_replaces_server_when_nobody_plays_the_server_copy(self):
        rd, server = self.ready_on_both()
        self.saves.run_cycle()  # Real-Debrid ready
        self.assertEqual(self.saves.one("SELECT status FROM copies WHERE id=?", (server["id"],))["status"], "deleted")
        self.assertEqual([f for p, f in self.web.qb.calls if p == "/torrents/delete"], [{"hashes": HASH_A, "deleteFiles": "true"}])
        self.assertEqual(self.saves.savers_of(rd["id"]), ["viktor"])
        self.assertEqual(self.saves.save_of("viktor", INCEPTION)["state"], "wanted")
        self.assertEqual(self.saves.tap("viktor", "v", INCEPTION)[0], "rd")

    def test_cleanup_rd_replaces_server_waits_while_the_server_copy_plays(self):
        rd, server = self.ready_on_both()
        self.saves.delivered("viktor", server["id"], 0, 100, 1000)
        self.saves.run_cycle()
        self.assertIn(HASH_A, self.web.qb.torrents)
        self.assertEqual(self.saves.tap("viktor", "v", INCEPTION)[0], "rd")  # later plays come from Real-Debrid
        self.now += 601
        self.saves.run_cycle()
        self.assertNotIn(HASH_A, self.web.qb.torrents)

    def test_cleanup_rd_replaces_server_a_finished_server_copy_goes_too(self):
        self.film()
        self.web.rd.stalled.add(HASH_A)
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        self.web.qb.complete(HASH_A)
        self.saves.run_cycle()
        self.now += 60
        self.assertEqual(self.saves.tap("viktor", "v", INCEPTION)[0], "server")  # finished before Real-Debrid
        rd = self.copies()[0]
        self.saves.x("UPDATE copies SET status='ready', path='https://real-debrid.com/d/X', ready_at=? WHERE id=?", (self.now, rd["id"]))
        self.now += 601
        self.saves.run_cycle()
        self.assertNotIn(HASH_A, self.web.qb.torrents)
        self.assertEqual(self.saves.tap("viktor", "v", INCEPTION)[0], "rd")


class ServerStallTests(Base):
    """copy.server-stall-repick: a server copy that gains no bytes for 6 hours
    is dropped, and its release is never picked again for that video."""

    BIG = "Inception.2010.1080p.mkv"
    SMALL = "Inception.2010.720p.mkv"

    def setUp(self):
        super().setUp()
        big = p2p("i", "1080p", 1000, HASH_A, self.BIG)
        small = p2p("i", "720p", 800, HASH_B, self.SMALL)
        self.web.aio.streams[(None, INCEPTION)] = [big, small]
        self.web.rd.files[HASH_A] = [(self.BIG, 1000)]
        self.web.rd.files[HASH_B] = [(self.SMALL, 800)]
        self.web.qb.contents[HASH_A] = [(self.BIG, 1000)]
        self.web.qb.contents[HASH_B] = [(self.SMALL, 800)]

    def copy(self, key, place="server"):
        return self.saves.one("SELECT * FROM copies WHERE release_key=? AND place=? ORDER BY id DESC", (key, place))

    def saved(self):
        self.web.rd.refuse.add(HASH_A)  # only our server holds the 1080p release
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_A)["status"], "downloading")

    def test_server_stall_repick_a_copy_without_bytes_for_6_hours_is_replaced_by_another_release(self):
        self.saved()
        self.now += saves.SERVER_STALL + 1
        self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_A)["status"], "dead")
        self.assertEqual(self.saves.savers_of(self.copy(HASH_A)["id"]), [])
        self.assertNotIn(HASH_A, self.web.qb.torrents)
        self.assertTrue([line for line in self.logs if self.BIG in line and "6 h" in line])
        self.saves.run_cycle()  # the next cycle, not 6 hours later
        # The dead release still ranks first in AIOStreams' answer; it is skipped.
        self.assertEqual(self.copy(HASH_B)["status"], "downloading")
        self.assertIn(HASH_B, self.web.qb.torrents)
        self.assertEqual(self.saves.copy_of("viktor", INCEPTION)["release_key"], HASH_B)

    def test_server_stall_repick_a_local_fault_is_not_a_dead_torrent(self):
        # A full disk or an NFS error stops qBittorrent: the release is fine.
        self.saved()
        self.web.qb.torrents[HASH_A]["state"] = "error"
        self.now += saves.SERVER_STALL + 1
        self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_A)["status"], "downloading")
        self.assertIn(HASH_A, self.web.qb.torrents)

    def test_server_stall_repick_a_finished_file_is_never_deleted(self):
        self.saved()
        t = self.web.qb.torrents[HASH_A]
        for f in t["files"]:
            f["progress"] = 1.0  # all bytes in, but the file is not where we look yet
        self.saves.run_cycle()  # 100% is recorded
        self.now += saves.SERVER_STALL + 1
        self.saves.run_cycle()
        self.assertNotEqual(self.copy(HASH_A)["status"], "dead")
        self.assertIn(HASH_A, self.web.qb.torrents)

    def test_server_stall_repick_a_torrent_qbittorrent_never_keeps_is_dropped_too(self):
        self.saved()
        del self.web.qb.torrents[HASH_A]
        self.web.qb.drop_adds = True  # qBittorrent answers the add but never lists the torrent
        for _ in range(40):  # 6 h 40 min of cycles, re-adding every 10 minutes
            self.now += 600
            self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_A)["status"], "dead")

    def test_server_stall_repick_a_copy_that_progressed_within_6_hours_stays(self):
        self.saved()
        self.now += 5 * 3600
        self.web.qb.torrents[HASH_A]["files"][0]["progress"] = 0.1
        self.saves.run_cycle()
        self.now += 2 * 3600
        self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_A)["status"], "downloading")
        self.assertIn(HASH_A, self.web.qb.torrents)
        self.assertIsNone(self.copy(HASH_B))

    def pack(self, *copies):
        """A season pack holding our server copies of s06e01 and s06e02: (status, progress_at) each."""
        pack = "e" * 40
        names = ["Undercover 2011 s06e01 1080p WEB-DL.mkv", "Undercover 2011 s06e02 1080p WEB-DL.mkv"]
        self.web.qb.torrents[pack] = self.web.qb.torrent(
            pack, "stremio", f"/downloads/stremio/{UNDERCOVER}", f"/downloads/stremio/{UNDERCOVER}/pack", [(n, 100) for n in names])
        ids = {}
        for n, (name, (status, at)) in enumerate(zip(names, copies), 1):
            vid = f"{UNDERCOVER}:6:{n}"
            self.saves.put_save("viktor", vid, self.now)
            self.saves.x("UPDATE saves SET last_try=? WHERE video_id=?", (self.now, vid))
            ids[n] = self.saves.x(
                "INSERT INTO copies (video_id, place, status, pref, release, release_key, infohash, magnet, flags, path, created_at, progress_at) "
                "VALUES (?, 'server', ?, 'original', ?, ?, ?, ?, 'share', ?, ?, ?)",
                (vid, status, name, pack, pack, f"magnet:?xt=urn:btih:{pack}", name if status == "ready" else None, at, at))
            self.saves.attach(ids[n], "viktor")
        return pack, ids

    def statuses(self, ids):
        return {n: self.saves.one("SELECT status FROM copies WHERE id=?", (i,))["status"] for n, i in ids.items()}

    def test_server_stall_repick_a_shared_torrent_only_switches_the_file_off(self):
        stale = self.now - saves.SERVER_STALL - 1
        pack, ids = self.pack(("downloading", stale), ("ready", stale))
        self.saves.run_cycle()
        self.assertEqual(self.statuses(ids), {1: "dead", 2: "ready"})
        self.assertIn(pack, self.web.qb.torrents)
        self.assertEqual([f["priority"] for f in self.web.qb.torrents[pack]["files"]], [0, 1])

    def test_server_stall_repick_a_later_file_of_a_pack_waits_for_the_earlier_one(self):
        # The pack downloads in order: e02 gains nothing while e01 is slowly fetched.
        pack, ids = self.pack(("downloading", self.now), ("downloading", self.now))
        for step in range(1, 9):
            self.now += 3600
            self.web.qb.torrents[pack]["files"][0]["progress"] = step / 10
            self.saves.run_cycle()
        self.assertEqual(self.statuses(ids), {1: "downloading", 2: "downloading"})
        self.assertEqual([f["priority"] for f in self.web.qb.torrents[pack]["files"]], [1, 1])

    def test_server_stall_repick_bytes_gained_while_we_were_away_count(self):
        # The saves pod was down for a day; qBittorrent kept downloading.
        self.saved()
        self.now += 24 * 3600
        self.web.qb.torrents[HASH_A]["files"][0]["progress"] = 0.5
        self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_A)["status"], "downloading")
        self.assertIn(HASH_A, self.web.qb.torrents)

    def test_server_stall_repick_a_queued_torrent_is_not_dropped(self):
        # qBittorrent queues it behind other apps' downloads: it is not trying yet.
        self.saved()
        self.web.qb.torrents[HASH_A]["state"] = "queuedDL"
        for _ in range(7):
            self.now += 3600
            self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_A)["status"], "downloading")
        self.assertIn(HASH_A, self.web.qb.torrents)
        # Once qBittorrent starts it, the 6 hours count from then.
        self.web.qb.torrents[HASH_A]["state"] = "stalledDL"
        self.now += saves.SERVER_STALL - 600
        self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_A)["status"], "downloading")
        self.now += 1200
        self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_A)["status"], "dead")

    def test_server_stall_repick_a_torrent_queued_past_the_give_up_window_is_dropped(self):
        # The queue never frees a slot: waiting is bounded by GIVE_UP_AFTER.
        self.saved()
        self.web.qb.torrents[HASH_A]["state"] = "queuedDL"
        self.now += saves.GIVE_UP_AFTER - 600
        self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_A)["status"], "downloading")
        self.now += saves.SERVER_STALL + 1200
        self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_A)["status"], "dead")

    def test_server_stall_repick_a_save_older_than_the_give_up_window_still_picks_again(self):
        # Stuck for 20 days on a dead copy: the 14-day window counts from the drop.
        self.saved()
        self.now += 20 * saves.DAY
        self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_A)["status"], "dead")
        self.saves.run_cycle()
        self.assertEqual(self.saves.save_of("viktor", INCEPTION)["state"], "wanted")
        self.assertEqual(self.saves.copy_of("viktor", INCEPTION)["release_key"], HASH_B)

    def test_server_stall_repick_a_real_debrid_copy_still_adding_holds_the_pick(self):
        self.web.rd.step = 1
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        for _ in range(6):  # Real-Debrid gains a little each cycle; our server nothing
            self.now += 3600 + 300
            self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_A)["status"], "dead")
        self.assertEqual(self.copy(HASH_A, "rd")["status"], "adding")
        self.saves.run_cycle()
        self.assertIsNone(self.copy(HASH_B))
        self.assertEqual(self.saves.copy_of("viktor", INCEPTION)["place"], "rd")
        # When Real-Debrid gives up too, the release does not go back to our server.
        self.web.rd.torrents[self.copy(HASH_A, "rd")["rd_id"]]["status"] = "dead"
        self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_A, "rd")["status"], "deleted")
        self.assertEqual(self.copy(HASH_A)["status"], "dead")
        self.assertNotIn(HASH_A, self.web.qb.torrents)
        self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_B)["status"], "downloading")

    def test_server_stall_repick_a_dead_copy_never_shows_on_the_rows(self):
        self.saved()
        self.web.aio.streams[(None, INCEPTION)] = self.web.aio.streams[(None, INCEPTION)][:1]  # nothing else to pick
        self.now += saves.SERVER_STALL + 1
        self.saves.run_cycle()
        self.saves.run_cycle()
        self.assertEqual(self.copy(HASH_A)["status"], "dead")
        self.assertEqual(self.saves.copies_of("viktor", INCEPTION), [])
        self.assertEqual(self.labels("viktor", "movie", INCEPTION)[0], "Saving")
        self.assertFalse([r for r in self.all_rows("viktor", "movie", INCEPTION) if self.BIG in r["title"]])


class LiveRowTests(Base):
    """The status row tells the state of each copy at the moment Stremio asks (User Story 5)."""

    GB49 = 4_900_000_000
    IA = "e" * 40
    IA_NAME = "Inception 2010 1080p.mkv"

    def server_saving(self, account="viktor", size=GB49):
        """A public torrent saving on our server only (Real-Debrid refuses it)."""
        self.web.qb.PIECE = 100_000_000
        row = p2p("i", "1080p", size, HASH_A, "Inception.2010.1080p.mkv")
        self.web.aio.streams[(None if account == "viktor" else "sofia", INCEPTION)] = [row]
        self.web.rd.refuse.add(HASH_A)
        self.web.qb.contents[HASH_A] = [("Inception.2010.1080p.mkv", size)]
        self.saves.tap(account, "v", INCEPTION)
        self.saves.run_cycle()
        t = self.web.qb.torrents[HASH_A]
        t["files"][0]["progress"] = 0.34
        t.update(dlspeed=5_200_000, eta=660, num_seeds=2, num_complete=14, num_leechs=5, num_incomplete=30)
        return t

    def in_order_saving(self, account="viktor", size=1000):
        """An Internet Archive copy downloading in order: 10 pieces of 100 bytes."""
        self.web.prowlarr.ia_results["Inception"] = [archive(self.IA_NAME, size, self.IA)]
        self.web.qb.url_hashes["Leeeeee"] = self.IA
        self.web.qb.contents[self.IA] = [(self.IA_NAME, size)]
        self.saves.tap(account, "v", INCEPTION)
        self.saves.run_cycle()
        return self.web.qb.torrents[self.IA]

    def status(self, account="viktor"):
        (row,) = self.saves.rows(account, "movie", INCEPTION)[0]
        return row

    def lines(self, account="viktor"):
        return self.status(account)["title"].split("\n")

    def test_rows_state_download_a_server_copy_shows_size_speed_time_left_and_the_swarm(self):
        t = self.server_saving()
        row = self.status()
        self.assertEqual(row["name"], "Our server\n1080p")
        self.assertEqual(row["url"], f"https://lib.example/{TOKEN}/a/viktor/v/{INCEPTION}")
        self.assertEqual(row["title"].split("\n"), [
            "▶ Plays now, still saving",
            "⬇ Our server 1.7 of 4.9 GB (34%) · 5.2 MB/s · ~11 min",
            "👥 2 seeds (of 14) · 5 peers (of 30)",
            "Inception.2010.1080p.mkv",
        ])
        t["eta"] = 8640000  # qBittorrent's "unknown"
        self.now += 16
        self.assertEqual(self.lines()[1], "⬇ Our server 1.7 of 4.9 GB (34%) · 5.2 MB/s")

    def test_rows_state_download_a_real_debrid_copy_shows_percent_and_speed(self):
        row = p2p("i", "1080p", 1000, HASH_A, "Inception.2010.1080p.mkv")
        self.web.aio.streams[(None, INCEPTION)] = [row]
        self.web.rd.files[HASH_A] = [("Inception.2010.1080p.mkv", 1000)]
        self.web.rd.step = 0
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        self.saves.run_cycle()
        (rd,) = self.web.rd.torrents.values()
        rd.update(progress=61, speed=40_000_000)
        self.assertIn("⚡ Real-Debrid 61% · 40 MB/s", self.lines())

    def test_rows_state_download_a_qbittorrent_error_leaves_the_rest_of_the_row(self):
        self.server_saving()
        self.web.down.add("http://qb/api/v2")
        self.logs.clear()
        self.assertEqual(self.lines(), ["▶ Plays now, still saving", "Inception.2010.1080p.mkv"])
        self.assertEqual(self.lines(), ["▶ Plays now, still saving", "Inception.2010.1080p.mkv"])
        self.assertEqual(len([line for line in self.logs if "live state" in line]), 1)

    def test_rows_state_fresh_the_live_state_is_asked_at_most_every_15_s(self):
        self.server_saving()
        calls = lambda: len([p for p, _ in self.web.qb.calls if p.startswith("/torrents/info")])
        before = calls()
        self.lines()
        self.now += 10
        self.lines()
        self.assertEqual(calls() - before, 1)
        self.now += 6
        self.lines()
        self.assertEqual(calls() - before, 2)

    def test_rows_state_in_order_ready_says_how_many_minutes_from_the_start_play(self):
        self.web.metas[("movie", INCEPTION)]["runtime"] = "100 min"
        self.in_order_saving()
        self.web.qb.have(self.IA, 0, 1, 2, 3, 9)
        self.now += 3  # past the 2 s piece cache
        self.saves.run_cycle()  # notes when the pieces were done
        self.now += saves.PIECE_SETTLE
        lines = self.lines()
        self.assertEqual(lines[0], "▶ Plays now, still saving")
        self.assertIn("▶ First 40 min ready to watch", lines)
        self.assertEqual(lines[-1], self.IA_NAME)

    def test_rows_state_playable_a_wait_says_when_play_can_start_if_known(self):
        t = self.in_order_saving()
        self.assertEqual(self.lines()[0], "⏳ Saving, not playable yet")  # no speed: no time
        t["dlspeed"] = 100  # the first and last pieces (200 bytes) in 2 s, readable 70 s later
        self.now += 16
        self.assertEqual(self.lines()[0], "⏳ Starts in ~2 min")

    def test_rows_state_where_a_ready_real_debrid_copy_says_where_and_its_source(self):
        film = cached("1080p", 5_070_000_000, "https://x/en", "Inception.2010.1080p.mkv", audio="English")
        self.web.aio.streams[(None, INCEPTION)] = [film]
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        row = self.status()
        self.assertEqual(row["name"], "Our server\n1080p")
        self.assertEqual(row["title"].split("\n"), [
            "▶ Plays now", "✅ On Real-Debrid (Real-Debrid cached)", "English · Inception.2010.1080p.mkv · 💾 5.07 GB"])

    def test_rows_state_where_a_ready_server_copy_says_where_and_its_source(self):
        self.server_saving(size=1000)
        self.web.qb.complete(HASH_A)
        self.saves.run_cycle()
        self.assertEqual(self.lines(), ["▶ Plays now", "✅ On our server (torrent)", "Inception.2010.1080p.mkv · 💾 0.00 GB"])

    def test_rows_state_emo_short_saving_lines_in_bulgarian(self):
        self.server_saving("emo")
        row = self.status("emo")
        self.assertEqual((row["name"], row["title"]), ("1080p", "❔ Неизвестен език · 4.9 GB\n🟡 Гледай, докато се запазва · 34%, ~11 мин"))

    def test_rows_state_emo_short_a_wait_is_red(self):
        t = self.in_order_saving("emo")
        t["files"][0]["progress"] = 0.34
        t["eta"] = 660
        row = self.status("emo")
        self.assertEqual((row["name"], row["title"]), ("1080p", "❔ Неизвестен език · 0.001 MB\n🔴 Запазва се · 34%, ~11 мин"))

    def test_rows_state_emo_short_a_red_wait_is_until_play_can_start(self):
        t = self.in_order_saving("emo")
        t["files"][0]["progress"] = 0.02
        t.update(eta=7800, dlspeed=100)  # the whole file in ~2 h 10 min; the first and last pieces in 2 s
        self.assertEqual(self.status("emo")["title"].split("\n")[1], "🔴 Запазва се · 2%, ~2 мин")

    def test_rows_state_download_a_hung_qbittorrent_costs_the_row_a_short_wait(self):
        self.server_saving()
        waits = []

        def hung(method, url, form=None, headers=None, timeout=60):
            waits.append(timeout)
            raise socket.timeout("timed out")

        self.saves.qb.fetch = hung
        self.assertEqual(self.lines(), ["▶ Plays now, still saving", "Inception.2010.1080p.mkv"])
        self.assertEqual(waits, [saves.LIVE_TIMEOUT])

    def test_rows_state_download_a_hung_qbittorrent_costs_an_in_order_row_one_short_wait(self):
        self.in_order_saving()
        self.lines()  # qBittorrent answered once: the copy's piece layout is known
        waits = []

        def hung(method, url, form=None, headers=None, timeout=60):
            waits.append(timeout)
            raise socket.timeout("timed out")

        self.saves.qb.fetch = hung
        self.now += saves.LIVE_TTL
        self.assertEqual(self.lines()[0], "⏳ Saving, not playable yet")
        self.assertEqual(waits, [saves.LIVE_TIMEOUT])

    def test_rows_state_download_a_busy_real_debrid_leaves_its_line_out_at_once(self):
        self.web.aio.streams[(None, INCEPTION)] = [p2p("i", "1080p", 1000, HASH_A, "Inception.2010.1080p.mkv")]
        self.web.rd.files[HASH_A] = [("Inception.2010.1080p.mkv", 1000)]
        self.web.rd.step = 0
        self.saves.tap("viktor", "v", INCEPTION)
        self.saves.run_cycle()
        calls = len(self.web.rd.calls)
        with self.saves.rd.lock:  # the save cycle is in a slow Real-Debrid call
            lines = self.lines()
        self.assertFalse([line for line in lines if "Real-Debrid" in line])
        self.assertEqual(len(self.web.rd.calls), calls)

    def test_rows_state_emo_short_a_saved_copy_is_green(self):
        self.server_saving("emo", size=1000)
        self.web.qb.complete(HASH_A)
        self.saves.run_cycle()
        self.assertEqual(self.status("emo")["title"].split("\n")[1], "🟢 Запазено")


class AdoptionTests(Base):
    def put(self, n):
        name = f"Undercover 2011 s06e{n:02d} 1080p WEB-DL BULGARIAN AVC AAC-BULTOR"
        folder = os.path.join(self.root, UNDERCOVER, name)
        os.makedirs(folder, exist_ok=True)
        with open(os.path.join(folder, name + ".mp4"), "wb") as f:
            f.write(b"u" * 100)
        with open(os.path.join(folder, name + ".nfo"), "wb") as f:
            f.write(b"nfo")
        self.web.qb.adopt(f"{n:040x}", UNDERCOVER, name, [(f"{name}/{name}.mp4", 100), (f"{name}/{name}.nfo", 3)])

    def test_files_on_the_server_become_copies_and_the_seed_follow_takes_them(self):
        for n in (1, 2):
            self.put(n)
        self.saves.close()
        self.saves = self.make(seed_follows=("viktor:tt1909015:6:1",))
        self.saves.run_cycle()
        for n in (1, 2):
            vid = f"{UNDERCOVER}:6:{n}"
            self.assertEqual(self.labels("viktor", "series", vid)[0], "▶ Plays now")
            self.now += 180
            play = self.saves.tap("viktor", "v", vid)
            self.assertEqual(play[0], "server")
        self.assertEqual(self.labels("viktor", "series", f"{UNDERCOVER}:6:3")[0], "Saving when it comes out")
        self.assertEqual([c for c in self.web.aio.calls if c[1].endswith((":6:1", ":6:2"))], [])
        # Adopted torrents seed to ratio 1, like the ones the saves start.
        for n in (1, 2):
            self.assertEqual(self.web.qb.torrents[f"{n:040x}"].get("ratio_limit"), "1")
        # A restart adopts nothing twice and does not apply the seed again.
        self.saves.tap("viktor", "remove", f"{UNDERCOVER}:6:1")
        self.saves.close()
        self.saves = self.make(seed_follows=("viktor:tt1909015:6:1",))
        self.saves.run_cycle()
        self.assertEqual(self.saves.count_copies(), 1)  # E1's copy went with its last saver
        self.assertEqual(self.labels("viktor", "series", f"{UNDERCOVER}:6:1")[0], "Save this episode")

    def test_an_adopted_torrent_from_another_category_keeps_seeding(self):
        # Private-tracker torrents put in a title's folder under their own
        # category must seed on; the ratio-1 stop is only for this addon's own.
        self.put(1)
        self.web.qb.torrents[f"{1:040x}"]["category"] = "alabala"
        self.saves.run_cycle()
        self.assertEqual(self.labels("viktor", "series", f"{UNDERCOVER}:6:1")[0], "Save this episode")
        self.assertEqual(self.saves.count_copies(), 1)
        self.assertNotIn("/torrents/setShareLimits", [p for p, _ in self.web.qb.calls])

    def test_adopt_existing_files_a_torrent_still_fetching_its_metadata_is_not_their_torrent(self):
        # qBittorrent reports content_path "" until it has the metadata; that matched every file.
        meta = "e" * 40
        self.web.qb.torrents[meta] = self.web.qb.torrent(meta, "stremio", "/downloads/stremio/tt1277953", "", [])
        self.put(1)
        self.web.qb.torrents[f"{1:040x}"]["category"] = "alabala"  # its own torrent is not in our listing
        self.saves.run_cycle()
        (copy,) = self.saves.q("SELECT * FROM copies")
        self.assertIsNone(copy["infohash"])
        self.assertNotIn(meta, [f.get("hashes") for p, f in self.web.qb.calls if p == "/torrents/setShareLimits"])

    def test_adopt_existing_files_deleting_a_hashless_copy_spares_a_torrent_still_fetching_its_metadata(self):
        # delete_server falls back to the listing for a copy without a hash; content_path "" matched every file.
        self.put(1)
        self.web.qb.torrents.pop(f"{1:040x}")  # the file's own torrent is gone from qBittorrent
        self.saves.run_cycle()
        meta = "e" * 40
        self.web.qb.torrents[meta] = self.web.qb.torrent(meta, "stremio", "/downloads/stremio/tt1277953", "", [])
        (copy,) = self.saves.q("SELECT * FROM copies")
        self.assertIsNone(copy["infohash"])
        self.assertTrue(self.saves.delete_server(copy, "test"))
        self.assertIn(meta, self.web.qb.torrents)
        self.assertNotIn("/torrents/delete", [p for p, _ in self.web.qb.calls])

    def test_adopt_existing_files_a_wrong_hash_from_before_is_cleared(self):
        # Rows adopted with the hash of a torrent still fetching metadata (the bug above) are repaired.
        self.put(1)
        self.web.qb.torrents[f"{1:040x}"]["category"] = "alabala"
        self.saves.run_cycle()
        wrong = "e" * 40
        self.web.qb.torrents[wrong] = self.web.qb.torrent(wrong, "stremio", "/downloads/stremio/tt1277953", "", [])
        self.saves.x("UPDATE copies SET infohash=?, release_key=?", (wrong, wrong))
        self.saves.x(
            "INSERT INTO copies (video_id, place, status, pref, release, release_key, infohash, magnet, size, progress, created_at, progress_at) "
            "VALUES ('tt1277953', 'server', 'downloading', 'original', 'Madagascar', ?, ?, 'magnet:?xt=urn:btih:' || ?, 1, 0, 0, 0)",
            (wrong, wrong, wrong),
        )
        self.saves.run_cycle()
        adopted = self.saves.one("SELECT * FROM copies WHERE video_id LIKE ?", (UNDERCOVER + "%",))
        self.assertIsNone(adopted["infohash"])
        self.assertTrue(adopted["release_key"].startswith("file:"))
        owner = self.saves.one("SELECT * FROM copies WHERE video_id='tt1277953'")
        self.assertEqual(owner["infohash"], wrong)

    def test_an_adopted_release_is_shared_with_a_saver_who_picks_it(self):
        self.put(1)
        self.saves.run_cycle()
        vid = f"{UNDERCOVER}:6:1"
        name = "Undercover 2011 s06e01 1080p WEB-DL BULGARIAN AVC AAC-BULTOR"
        self.web.aio.streams[("sofia", vid)] = [p2p(name, "1080p", 100, f"{1:040x}", name + ".mp4", "Bulgarian")]
        self.saves.tap("emo", "v", vid)
        self.saves.run_cycle()
        self.assertEqual(self.saves.count_copies(), 1)
        self.assertEqual(self.web.rd.calls, [])


class RoutesTests(Base):
    def setUp(self):
        super().setUp()
        handler = library.make_handler(self.root, TOKEN, "https://lib.example", self.saves)
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        super().tearDown()

    def get(self, path, headers=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port)
        conn.request("GET", path, headers=headers or {})
        resp = conn.getresponse()
        body = resp.read()
        conn.close()
        return resp, body

    def test_each_account_has_its_manifest_and_the_old_one_is_viktor(self):
        for path, name in ((f"/{TOKEN}/a/viktor/manifest.json", "Our server"), (f"/{TOKEN}/a/emo/manifest.json", "Нашият сървър"), (f"/{TOKEN}/manifest.json", "Our server")):
            resp, body = self.get(path)
            self.assertEqual(resp.status, 200, path)
            m = json.loads(body)
            self.assertEqual(m["name"], name)
            self.assertIn("catalog", m["resources"])
        self.saves.tap("viktor", "v", f"{UNDERCOVER}:6:8")
        resp, body = self.get(f"/{TOKEN}/stream/series/{UNDERCOVER}:6:8.json")
        self.assertEqual(json.loads(body)["streams"][0]["url"], f"https://lib.example/{TOKEN}/a/viktor/v/{UNDERCOVER}:6:8")

    def test_each_account_has_a_second_addon_for_the_save_rows(self):
        for account, name in (("viktor", "Our server: save"), ("emo", "Нашият сървър: запази")):
            resp, body = self.get(f"/{TOKEN}/a/{account}/end/manifest.json")
            self.assertEqual(resp.status, 200, account)
            m = json.loads(body)
            self.assertEqual((m["id"], m["name"], m["resources"], m["catalogs"]), ("me.viktorbarzin.library.save", name, ["stream"], []))

    def test_save_rows_come_from_the_second_addon_only(self):
        path = f"stream/series/{UNDERCOVER}:6:8.json"
        _, body = self.get(f"/{TOKEN}/a/viktor/{path}")
        self.assertEqual(json.loads(body)["streams"], [])
        _, body = self.get(f"/{TOKEN}/a/viktor/end/{path}")
        streams = json.loads(body)["streams"]
        self.assertEqual([s["title"] for s in streams], ["Save this episode", "Save the season from here"])
        self.assertEqual(streams[0]["url"], f"https://lib.example/{TOKEN}/a/viktor/v/{UNDERCOVER}:6:8")
        self.saves.tap("viktor", "v", f"{UNDERCOVER}:6:8")
        _, body = self.get(f"/{TOKEN}/a/viktor/{path}")
        self.assertEqual([s["title"] for s in json.loads(body)["streams"]], ["Saving"])
        _, body = self.get(f"/{TOKEN}/a/viktor/end/{path}")
        self.assertEqual([s["title"] for s in json.loads(body)["streams"]], ["Remove save"])

    def test_rows_state_fresh_the_stream_answer_is_never_cached(self):
        self.saves.tap("viktor", "v", INCEPTION)
        resp, body = self.get(f"/{TOKEN}/a/viktor/stream/movie/{INCEPTION}.json")
        self.assertEqual(json.loads(body)["cacheMaxAge"], 0)
        self.assertEqual(resp.getheader("Cache-Control"), "no-store")

    def test_a_tap_plays_a_clip_with_ranges(self):
        resp, body = self.get(f"/{TOKEN}/a/viktor/v/{INCEPTION}")
        self.assertEqual((resp.status, body), (200, b"clip saving en"))
        self.assertEqual(resp.getheader("Content-Type"), "video/mp4")
        resp, body = self.get(f"/{TOKEN}/a/viktor/v/{INCEPTION}", {"Range": "bytes=0-3"})
        self.assertEqual((resp.status, body), (206, b"clip"))

    def test_a_real_debrid_copy_is_proxied_with_ranges(self):
        vid = f"{UNDERCOVER}:6:8"
        self.web.aio.streams[(None, vid)] = [self.episode(8, infohash=HASH_A)]
        self.web.rd.files[HASH_A] = [("Undercover 2011 s06e08 1080p.mp4", 1000)]
        self.web.rd.step = 100
        self.saves.tap("viktor", "v", vid)
        for _ in range(3):
            self.saves.run_cycle()
        self.now += 180
        self.upstream_type = "application/force-download"  # what Real-Debrid sends (seen 2026-11-24)
        resp, body = self.get(f"/{TOKEN}/a/viktor/v/{vid}", {"Range": "bytes=10-19"})
        self.assertEqual((resp.status, body), (206, self.upstream_bytes[10:20]))
        self.assertEqual(resp.getheader("Content-Range"), "bytes 10-19/1000")
        self.assertEqual(resp.getheader("Content-Type"), "video/mp4")  # from the file name
        self.get(f"/{TOKEN}/a/viktor/v/{vid}", {"Range": "bytes=20-29"})
        self.assertEqual(len(self.web.rd.unrestricted), 1)  # the link is kept for hours
        self.assertEqual(self.opened[-1], ("https://dl.real-debrid.example/RD11/file.mkv", "bytes=20-29"))

    def test_the_saved_catalog_lists_titles_newest_first(self):
        self.saves.tap("viktor", "v", INCEPTION)
        self.now += 60
        self.saves.tap("viktor", "v", f"{UNDERCOVER}:6:8")
        self.saves.run_cycle()
        resp, body = self.get(f"/{TOKEN}/a/viktor/catalog/movie/saved.json")
        metas = json.loads(body)["metas"]
        self.assertEqual([(m["id"], m["type"], m["name"]) for m in metas], [(UNDERCOVER, "series", "Undercover"), (INCEPTION, "movie", "Inception")])
        resp, body = self.get(f"/{TOKEN}/a/emo/catalog/movie/saved.json")
        self.assertEqual(json.loads(body)["metas"], [])

    def test_wrong_tokens_accounts_and_paths_get_nothing(self):
        for path in (
            "/nope/a/viktor/manifest.json",
            f"/{TOKEN}/a/mallory/manifest.json",
            f"/{TOKEN}/a/viktor/v/..%2F..%2Fetc%2Fpasswd",
            f"/{TOKEN}/a/viktor/v/tt1:2",
            f"/{TOKEN}/a/viktor/delete/{INCEPTION}",
            f"/{TOKEN}/a/viktor/file/{UNDERCOVER}/..%2F..%2Fsaves.db",
            f"/{TOKEN}/a/emo/stream/series/x.json",
        ):
            resp, _ = self.get(path)
            self.assertEqual(resp.status, 404, path)


if __name__ == "__main__":
    unittest.main()
