"""Tests for catalog_marks.py. Run: cd files && python3 -m unittest test_catalog_marks

Test names carry the requirement IDs of specs/002-stremio-unwatchable-marks/spec.md.
"""
import io
import json
import tempfile
import unittest

import catalog_marks as cm

TOKEN = "t0ken"
UPSTREAM = "https://mdblist.example/list/manifest.json"
PUBLIC = "https://marks.example"

RD_ROW = {"name": "[RD⚡] Torrentio 1080p", "description": "BluRay", "url": "https://direct.example/play/1"}
STAT_ROW = {"name": "🔍 Removal Reasons", "description": "📌 Excluded Uncached (36)", "streamData": {"type": "statistic"}}
LIMIT_ROW = {"name": "[❌] AIOStreams", "description": "Rate Limit Exceeded"}
H1, H2 = "a" * 40, "b" * 40


def p2p_row(h, peers=None):
    desc = "BluRay 📦 2 GB" + (f" 👥 {peers} 🔍 RARBG" if peers is not None else " 🔍 StremThru")
    return {"name": "🚨 P2P · VPN-ONLY 🚨 Comet 1080p", "description": desc, "infoHash": h}


class FakeAio:
    """Answers stream requests per variant: None is the main config."""

    def __init__(self, main, p2p=None, fail=None, bg=None):
        self.rows = {None: main, "p2p": p2p or [], "bg-rows": bg or []}
        self.fail = fail or set()
        self.asked = []

    def __call__(self, kind, media_id, variant):
        self.asked.append((kind, media_id, variant))
        if variant in self.fail:
            raise TimeoutError("upstream")
        return self.rows[variant]


def scrape_with(counts):
    def scrape(hashes):
        return None if counts is None else {h: counts.get(h, 0) for h in hashes}
    return scrape


class Check(unittest.TestCase):
    def test_check_rd_row_is_watchable(self):
        """check.debrid-row"""
        aio = FakeAio([STAT_ROW, RD_ROW])
        self.assertEqual(cm.check("movie", "tt1", aio, scrape_with({}))[0], "ok")
        self.assertEqual([a[2] for a in aio.asked], [None])  # no P2P lookup needed

    def test_check_seeded_torrent_row_is_watchable(self):
        """check.seeded-torrent"""
        aio = FakeAio([STAT_ROW], [p2p_row(H1, peers=0), p2p_row(H2, peers=4)])
        self.assertEqual(cm.check("movie", "tt1", aio, scrape_with(None))[0], "ok")

    def test_check_scrape_finds_seeders_for_rows_without_counts(self):
        """check.tracker-scrape"""
        aio = FakeAio([STAT_ROW], [p2p_row(H1), p2p_row(H2)])
        self.assertEqual(cm.check("movie", "tt1", aio, scrape_with({H2: 3}))[0], "ok")

    def test_check_none_when_no_rd_and_no_seeders(self):
        """check.nothing-watchable"""
        aio = FakeAio([STAT_ROW], [p2p_row(H1, peers=0), p2p_row(H2)])
        self.assertEqual(cm.check("movie", "tt1", aio, scrape_with({H2: 0}))[0], "none")

    def test_check_none_when_no_rows_at_all(self):
        """check.nothing-watchable"""
        self.assertEqual(cm.check("movie", "tt1", FakeAio([STAT_ROW], []), scrape_with({}))[0], "none")

    def test_check_rate_limit_row_is_unknown(self):
        """check.unsure-stays-unmarked"""
        aio = FakeAio([LIMIT_ROW], [])
        self.assertEqual(cm.check("movie", "tt1", aio, scrape_with({}))[0], "unknown")

    def test_check_upstream_error_is_unknown(self):
        """check.unsure-stays-unmarked"""
        aio = FakeAio([STAT_ROW], fail={"p2p"})
        self.assertEqual(cm.check("movie", "tt1", aio, scrape_with({}))[0], "unknown")

    def test_check_failed_scrape_is_unknown(self):
        """check.unsure-stays-unmarked"""
        aio = FakeAio([STAT_ROW], [p2p_row(H1)])
        self.assertEqual(cm.check("movie", "tt1", aio, scrape_with(None))[0], "unknown")

    def test_check_bulgarian_archive_row_is_watchable(self):
        """check.bulgarian-archive, outcome.marked-on-every-account"""
        zamunda = {"name": "4K", "description": "🇧🇬 БГ аудио · 12 GB", "url": "https://direct.example/play/z"}
        aio = FakeAio([STAT_ROW], [], bg=[STAT_ROW, zamunda])
        self.assertEqual(cm.check("movie", "tt1", aio, scrape_with({}))[0], "ok")
        self.assertEqual([a[2] for a in aio.asked], [None, "p2p", "bg-rows"])

    def test_check_bulgarian_archive_asked_only_before_marking(self):
        """check.bulgarian-archive, outcome.marked-on-every-account"""
        aio = FakeAio([STAT_ROW], [p2p_row(H1, peers=3)])
        self.assertEqual(cm.check("movie", "tt1", aio, scrape_with({}))[0], "ok")
        self.assertNotIn("bg-rows", [a[2] for a in aio.asked])
        failing = FakeAio([STAT_ROW], [], fail={"bg-rows"})
        self.assertEqual(cm.check("movie", "tt1", failing, scrape_with({}))[0], "unknown")
        erroring = FakeAio([STAT_ROW], [], bg=[LIMIT_ROW])
        self.assertEqual(cm.check("movie", "tt1", erroring, scrape_with({}))[0], "unknown")

    def test_check_series_asks_for_first_episode(self):
        """check.series-first-episode"""
        aio = FakeAio([RD_ROW])
        cm.check("series", "tt9", aio, scrape_with({}))
        self.assertEqual(aio.asked, [("series", "tt9:1:1", None)])


class Store(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.store = cm.Store(self.dir.name)

    def tearDown(self):
        self.dir.cleanup()

    def test_store_next_prefers_unchecked_then_stale(self):
        """store.recheck, rows.queue-shown-titles"""
        self.store.seen([("movie", "tt1"), ("movie", "tt2")], now=1000)
        self.store.record("movie", "tt1", "ok", "rd", now=1000)
        self.assertEqual(self.store.next_due(now=1001), ("movie", "tt2"))
        self.store.record("movie", "tt2", "none", "no rows", now=1001)
        self.assertIsNone(self.store.next_due(now=1002))
        # watchable titles are re-checked after a week, unwatchable after a day
        self.assertEqual(self.store.next_due(now=1001 + cm.RECHECK_S["none"] + 1), ("movie", "tt2"))
        self.assertEqual(self.store.next_due(now=1000 + cm.RECHECK_S["ok"] + 1), ("movie", "tt1"))

    def test_store_checks_newest_titles_first(self):
        """rows.queue-shown-titles"""
        self.store.seen([("movie", "tt0020475"), ("movie", "tt31234567"), ("series", "tt9000")], now=1)
        self.assertEqual(self.store.next_due(now=2), ("movie", "tt31234567"))

    def test_store_forgets_titles_no_row_shows(self):
        """store.forget"""
        self.store.seen([("movie", "tt1")], now=0)
        self.assertIsNone(self.store.next_due(now=cm.FORGET_S + 1))

    def test_store_survives_restart(self):
        """store.survives-restart"""
        self.store.seen([("movie", "tt1")], now=10)
        self.store.record("movie", "tt1", "none", "no rows", now=10)
        again = cm.Store(self.dir.name)
        self.assertEqual(again.state("movie", "tt1"), "none")


class Catalog(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.store = cm.Store(self.dir.name)
        self.store.record("movie", "tt2", "none", "no rows", now=1)
        self.store.record("movie", "tt3", "unknown", "rate limit", now=1)

    def tearDown(self):
        self.dir.cleanup()

    def metas(self):
        return {"metas": [
            {"id": "tt1", "type": "movie", "name": "Ok", "poster": "https://img.example/1.jpg"},
            {"id": "tt2", "type": "movie", "name": "Gone", "poster": "https://img.example/2.jpg"},
            {"id": "tt3", "type": "movie", "name": "Unsure", "poster": "https://img.example/3.jpg"},
            {"id": "tmdb:4", "type": "movie", "name": "Other id"},
        ]}

    def test_marks_mark_only_unwatchable_titles(self):
        """marks.only-unwatchable, check.unsure-stays-unmarked"""
        out = cm.mark_catalog(self.metas(), self.store, PUBLIC, TOKEN, now=5)
        posters = {m["id"]: m.get("poster") for m in out["metas"]}
        self.assertEqual(posters["tt1"], "https://img.example/1.jpg")
        self.assertEqual(posters["tt3"], "https://img.example/3.jpg")
        self.assertTrue(posters["tt2"].startswith(f"{PUBLIC}/{TOKEN}/poster/"))
        target = cm.route(posters["tt2"][len(PUBLIC):], TOKEN)
        self.assertEqual(target, ("poster", "https://img.example/2.jpg"))
        self.assertEqual([m["name"] for m in out["metas"]], ["Ok", "Gone", "Unsure", "Other id"])

    def test_marks_rows_queue_their_titles(self):
        """rows.queue-shown-titles"""
        cm.mark_catalog(self.metas(), self.store, PUBLIC, TOKEN, now=5)
        self.assertEqual(self.store.next_due(now=6), ("movie", "tt1"))


class Manifest(unittest.TestCase):
    UP = {
        "id": "com.linvo.cinemeta", "version": "3.0.0", "name": "Cinemeta",
        "resources": ["catalog", "meta", "addon_catalog"], "types": ["movie", "series"],
        "catalogs": [
            {"type": "movie", "id": "top", "name": "Popular", "extra": [{"name": "skip"}]},
            {"type": "series", "id": "top", "name": "Popular"},
            {"type": "movie", "id": "year", "name": "New",
             "extra": [{"name": "genre", "isRequired": True, "options": ["2026", "2025"]}],
             "extraRequired": ["genre"]},
            {"type": "series", "id": "last-videos", "extra": [{"name": "lastVideosIds", "isRequired": True}]},
            {"type": "series", "id": "legacy", "extraRequired": ["calendarVideosIds"]},
            {"type": "other", "id": "rd", "name": "RealDebrid"},
        ],
    }

    def test_marks_rows_wrap_movie_and_series_catalogs(self):
        """rows.same-titles"""
        out = cm.wrap_manifest(self.UP)
        self.assertEqual(out["resources"], ["catalog"])
        self.assertEqual([(c["type"], c["id"]) for c in out["catalogs"]], [("movie", "top"), ("series", "top"), ("movie", "year")])
        self.assertNotEqual(out["id"], self.UP["id"])
        self.assertEqual(out["name"], "Cinemeta")

    def test_marks_rows_kept_catalogs_complement_wrapped(self):
        """rows.same-titles"""
        kept = cm.kept_catalogs(self.UP)
        self.assertEqual([c["id"] for c in kept], ["last-videos", "legacy", "rd"])


class Routes(unittest.TestCase):
    def test_routes(self):
        w = cm.b64u(UPSTREAM)
        self.assertEqual(cm.route(f"/{TOKEN}/w/{w}/manifest.json", TOKEN), ("manifest", UPSTREAM))
        self.assertEqual(cm.route(f"/{TOKEN}/w/{w}/catalog/movie/top.json", TOKEN),
                         ("catalog", UPSTREAM, "movie", "top", None))
        self.assertEqual(cm.route(f"/{TOKEN}/w/{w}/catalog/movie/top/skip=100.json", TOKEN),
                         ("catalog", UPSTREAM, "movie", "top", "skip=100"))
        self.assertIsNone(cm.route(f"/wrong/w/{w}/manifest.json", TOKEN))
        self.assertIsNone(cm.route(f"/{TOKEN}/w/{w}/stream/movie/tt1.json", TOKEN))
        self.assertIsNone(cm.route(f"/{TOKEN}/poster/{cm.b64u('file:///etc/passwd')}.jpg", TOKEN))
        self.assertEqual(cm.route("/healthz", TOKEN), ("health",))

    def test_catalog_url(self):
        self.assertEqual(cm.catalog_url(UPSTREAM, "movie", "top", "skip=100"),
                         "https://mdblist.example/list/catalog/movie/top/skip=100.json")


class Seeders(unittest.TestCase):
    def test_peers_from_description(self):
        self.assertEqual(cm.peers_in(p2p_row(H1, peers=12)), 12)
        self.assertIsNone(cm.peers_in(p2p_row(H1)))


class Poster(unittest.TestCase):
    def test_marks_poster_is_dimmed_with_band(self):
        """marks.poster-band"""
        try:
            from PIL import Image
        except ImportError:
            self.skipTest("Pillow not installed")
        src = io.BytesIO()
        Image.new("RGB", (300, 450), (40, 120, 220)).save(src, "JPEG")
        out = Image.open(io.BytesIO(cm.render_poster(src.getvalue())))
        self.assertEqual(out.size, (300, 450))
        top = out.getpixel((10, 10))
        self.assertLess(max(top), 120)  # dimmed
        self.assertEqual(top[0], top[1])  # grey
        band = out.getpixel((10, 225))
        self.assertGreater(band[0], band[1] + 60)  # red band across the middle


if __name__ == "__main__":
    unittest.main()
