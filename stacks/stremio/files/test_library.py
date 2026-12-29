"""Tests for library.py. Run: cd stacks/stremio/files && python3 -m unittest test_library"""
import http.client
import json
import os
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import library
import test_saves
from test_saves import HASH_A, INCEPTION, archive

TOKEN = "t0ken"


class LibraryTest(unittest.TestCase):
    def setUp(self) -> None:
        self.dir = tempfile.TemporaryDirectory()
        root = self.dir.name
        show = os.path.join(root, "tt1909015")
        os.makedirs(show)
        self.e2 = "Undercover 2011 s06e02 1080p WEB-DL BULGARIAN AVC AAC-BULTOR.mp4"
        with open(os.path.join(show, self.e2), "wb") as f:
            f.write(bytes(range(256)) * 4)  # 1024 bytes
        # qBittorrent names a file it is still downloading "<name>.!qB".
        with open(os.path.join(show, "Undercover 2011 s06e03 1080p.mp4.!qB"), "wb") as f:
            f.write(b"x")
        sub = os.path.join(show, "Undercover 2011 s06e04 1080p")  # a torrent with a folder
        os.makedirs(sub)
        with open(os.path.join(sub, "Pod.Prikritie.S06E04.mkv"), "wb") as f:
            f.write(b"y" * 10)
        with open(os.path.join(sub, "sample.txt"), "wb") as f:
            f.write(b"not video")
        film = os.path.join(root, "tt1375666")
        os.makedirs(film)
        with open(os.path.join(film, "Inception.2010.1080p.mkv"), "wb") as f:
            f.write(b"z" * 5)
        handler = library.make_handler(root, TOKEN, "https://lib.example")
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.dir.cleanup()

    def get(self, path: str, headers: dict | None = None, method: str = "GET"):
        conn = http.client.HTTPConnection("127.0.0.1", self.server.server_port)
        conn.request(method, path, headers=headers or {})
        resp = conn.getresponse()
        body = resp.read()
        conn.close()
        return resp, body

    def streams(self, kind: str, media_id: str) -> list:
        resp, body = self.get(f"/{TOKEN}/stream/{kind}/{media_id}.json")
        self.assertEqual(resp.status, 200)
        self.assertEqual(resp.getheader("Access-Control-Allow-Origin"), "*")
        return json.loads(body)["streams"]

    def test_manifest_is_a_stream_addon_for_imdb_ids(self) -> None:
        resp, body = self.get(f"/{TOKEN}/manifest.json")
        manifest = json.loads(body)
        self.assertEqual(resp.status, 200)
        self.assertEqual(manifest["resources"], ["stream"])
        self.assertEqual(manifest["idPrefixes"], ["tt"])
        self.assertEqual(sorted(manifest["types"]), ["movie", "series"])

    def test_the_root_answers_for_the_uptime_monitor(self) -> None:
        for path in ("/", "/healthz"):
            resp, _ = self.get(path)
            self.assertEqual(resp.status, 200, path)

    def test_a_wrong_token_gets_nothing(self) -> None:
        for path in ("/nope/manifest.json", f"/nope/file/tt1909015/{library.quote(self.e2)}", "/manifest.json"):
            resp, _ = self.get(path)
            self.assertEqual(resp.status, 404, path)

    def test_an_episode_gets_a_row_with_a_direct_link(self) -> None:
        [row] = self.streams("series", "tt1909015:6:2")
        self.assertEqual(row["url"], "https://lib.example/t0ken/file/tt1909015/" + library.quote(self.e2))
        self.assertEqual(row["behaviorHints"]["filename"], self.e2)
        self.assertEqual(row["behaviorHints"]["videoSize"], 1024)
        self.assertIn("1080p", row["name"])

    def test_an_episode_inside_a_torrent_folder_is_found(self) -> None:
        [row] = self.streams("series", "tt1909015:6:4")
        self.assertTrue(row["url"].endswith("/file/tt1909015/" + library.quote("Undercover 2011 s06e04 1080p/Pod.Prikritie.S06E04.mkv")))

    def test_an_unfinished_download_has_no_row(self) -> None:
        self.assertEqual(self.streams("series", "tt1909015:6:3"), [])

    def test_other_episodes_and_unknown_titles_have_no_rows(self) -> None:
        self.assertEqual(self.streams("series", "tt1909015:6:1"), [])
        self.assertEqual(self.streams("series", "tt1909015:5:2"), [])
        self.assertEqual(self.streams("series", "tt0000001:1:1"), [])

    def test_a_film_gets_its_video_files(self) -> None:
        [row] = self.streams("movie", "tt1375666")
        self.assertTrue(row["url"].endswith("/file/tt1375666/Inception.2010.1080p.mkv"))

    def test_a_file_is_served_whole(self) -> None:
        resp, body = self.get(f"/{TOKEN}/file/tt1909015/{library.quote(self.e2)}")
        self.assertEqual(resp.status, 200)
        self.assertEqual(len(body), 1024)
        self.assertEqual(resp.getheader("Content-Type"), "video/mp4")
        self.assertEqual(resp.getheader("Accept-Ranges"), "bytes")

    def test_a_range_is_served_partially(self) -> None:
        path = f"/{TOKEN}/file/tt1909015/{library.quote(self.e2)}"
        resp, body = self.get(path, {"Range": "bytes=10-19"})
        self.assertEqual(resp.status, 206)
        self.assertEqual(body, bytes(range(10, 20)))
        self.assertEqual(resp.getheader("Content-Range"), "bytes 10-19/1024")
        resp, body = self.get(path, {"Range": "bytes=1000-"})
        self.assertEqual((resp.status, len(body)), (206, 24))
        resp, body = self.get(path, {"Range": "bytes=-4"})
        self.assertEqual((resp.status, body), (206, bytes([252, 253, 254, 255])))
        resp, _ = self.get(path, {"Range": "bytes=5000-"})
        self.assertEqual(resp.status, 416)

    def test_head_gives_the_size_without_a_body(self) -> None:
        resp, body = self.get(f"/{TOKEN}/file/tt1909015/{library.quote(self.e2)}", method="HEAD")
        self.assertEqual((resp.status, body), (200, b""))
        self.assertEqual(resp.getheader("Content-Length"), "1024")

    def test_only_listed_video_files_are_served(self) -> None:
        for path in (
            "/file/tt1909015/..%2F..%2Fetc%2Fpasswd",
            "/file/tt1909015/Undercover%202011%20s06e04%201080p/sample.txt",
            "/file/tt1909015/Undercover%202011%20s06e03%201080p.mp4.%21qB",
            "/file/..%2Ftt1909015/x.mp4",
        ):
            resp, _ = self.get("/" + TOKEN + path)
            self.assertEqual(resp.status, 404, path)


class EpisodeTest(unittest.TestCase):
    def test_episode_numbers_come_from_the_file_name(self) -> None:
        self.assertEqual(library.episode_of("Undercover 2011 s06e02 1080p.mp4"), (6, 2))
        self.assertEqual(library.episode_of("Pod.Prikritie.S06E12.HDTV.mkv"), (6, 12))
        self.assertIsNone(library.episode_of("Inception.2010.1080p.mkv"))


class FakeStreamingServer(BaseHTTPRequestHandler):
    """The Stremio streaming server: POST /<hash>/create, then GET or HEAD
    /<hash>/<file index> with byte ranges. Requests land in the class's list."""

    protocol_version = "HTTP/1.1"
    data = bytes(range(250)) * 4  # 1000 bytes
    requests: list = []

    def log_message(self, fmt, *args):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        self.requests.append(("POST", self.path, body, self.headers.get("Content-Type")))
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        self.answer(head=False)

    def do_HEAD(self):
        self.answer(head=True)

    def answer(self, head):
        self.requests.append((self.command, self.path, None, self.headers.get("Range")))
        if self.path != f"/{HASH_A}/0":
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        rng = library.parse_range(self.headers.get("Range"), len(self.data))
        start, end = rng if rng else (0, len(self.data) - 1)
        self.send_response(206 if rng else 200)
        self.send_header("Content-Type", "video/x-matroska")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("ETag", '"e1"')
        self.send_header("Content-Length", str(end - start + 1))
        if rng:
            self.send_header("Content-Range", f"bytes {start}-{end}/{len(self.data)}")
        self.end_headers()
        if not head:
            self.wfile.write(self.data[start : end + 1])


def serve(handler) -> ThreadingHTTPServer:
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


class WatchWhileSavingRoutesTests(test_saves.Base):
    """A tap on a copy still downloading plays it: a public torrent through the
    streaming server, an AlaBala or Internet Archive file in download order."""

    IA = "e" * 40
    IA_NAME = "Inception 2010 1080p.mkv"
    # 350 bytes, none of them 0, so a byte not yet written (0) would show.
    IA_DATA = bytes(i % 250 + 1 for i in range(350))

    def setUp(self):
        super().setUp()
        FakeStreamingServer.requests = []
        self.streaming = serve(FakeStreamingServer)
        self.naps: list[float] = []
        self.on_nap = None
        self.library = self.serve_library(f"http://127.0.0.1:{self.streaming.server_port}")

    def serve_library(self, stremio_url):
        handler = library.make_handler(self.root, test_saves.TOKEN, "https://lib.example", self.saves,
                                       stremio_url=stremio_url, sleep=self.nap)
        return serve(handler)

    def tearDown(self):
        for server in (self.library, self.streaming):
            server.shutdown()
            server.server_close()
        super().tearDown()

    def nap(self, seconds):
        """The in-order wait: moves the clock as it naps."""
        self.naps.append(seconds)
        self.now += seconds
        if self.on_nap:
            self.on_nap()

    def get(self, path, headers=None, method="GET", server=None):
        conn = http.client.HTTPConnection("127.0.0.1", (server or self.library).server_port, timeout=10)
        conn.request(method, f"/{test_saves.TOKEN}/a/viktor/{path}", headers=headers or {})
        resp = conn.getresponse()
        try:
            body = resp.read()
        except http.client.IncompleteRead as e:  # a response that ends early
            body = e.partial
        conn.close()
        return resp, body

    def eventually(self, check):
        """The player has the last byte before the handler records it: wait up to 2 s."""
        deadline = time.monotonic() + 2
        while not check() and time.monotonic() < deadline:
            time.sleep(0.01)
        return check()

    def public_film(self):
        """A tapped film whose server copy is downloading from a public torrent."""
        row = test_saves.p2p("i", "1080p", 1000, HASH_A, "Inception.2010.1080p.mkv")
        self.web.aio.streams[(None, INCEPTION)] = [row]
        self.web.rd.files[HASH_A] = [("Inception.2010.1080p.mkv", 1000)]
        self.web.qb.contents[HASH_A] = [("Inception.2010.1080p.mkv", 1000)]
        self.worker = True
        kind, info = self.saves.tap("viktor", "v", INCEPTION)
        self.assertEqual(kind, "stream")
        return info["copy_id"]

    def archive_film(self, *pieces):
        """A tapped Internet Archive film downloading in order, with these 100-byte pieces in."""
        self.web.prowlarr.ia_results["Inception"] = [archive(self.IA_NAME, 350, self.IA)]
        self.web.qb.url_hashes["Leeeeee"] = self.IA
        self.web.qb.contents[self.IA] = [(self.IA_NAME, 350)]
        self.worker = True
        self.assertEqual(self.saves.tap("viktor", "v", INCEPTION), ("clip", "saving"))
        self.folder = os.path.join(self.root, INCEPTION)
        os.makedirs(self.folder)
        with open(os.path.join(self.folder, self.IA_NAME + ".!qB"), "wb") as f:
            f.write(b"\0" * 350)  # qBittorrent allocates the whole file first
        self.write_pieces(*pieces)
        copy_id = self.saves.q("SELECT id FROM copies")[0]["id"]
        self.settle(copy_id)
        return copy_id

    def settle(self, copy_id):
        """Let the saves module see the pieces done, then wait until they count."""
        self.now += 3  # past the 2 s piece cache
        self.saves.available_bytes(copy_id, 0)
        self.now += library.saves_module.PIECE_SETTLE

    def write_pieces(self, *pieces):
        path = os.path.join(self.folder, self.IA_NAME)
        path = path + ".!qB" if os.path.exists(path + ".!qB") else path
        with open(path, "r+b") as f:
            for p in pieces:
                f.seek(p * 100)
                f.write(self.IA_DATA[p * 100 : p * 100 + 100])
        self.web.qb.have(self.IA, *pieces)

    def test_watch_while_saving_a_tap_relays_the_streaming_server_with_ranges(self):
        self.public_film()
        resp, body = self.get(f"v/{INCEPTION}", {"Range": "bytes=10-19"})
        self.assertEqual((resp.status, body), (206, FakeStreamingServer.data[10:20]))
        self.assertEqual(resp.getheader("Content-Range"), "bytes 10-19/1000")
        self.assertEqual(resp.getheader("Content-Type"), "video/x-matroska")
        self.assertEqual((resp.getheader("Accept-Ranges"), resp.getheader("ETag")), ("bytes", '"e1"'))
        self.assertEqual(FakeStreamingServer.requests, [
            # Without the JSON body the streaming server starts the torrent with no trackers.
            ("POST", f"/{HASH_A}/create", b"{}", "application/json"),
            ("GET", f"/{HASH_A}/0", None, "bytes=10-19"),
        ])

    def test_watch_while_saving_the_torrent_is_started_once_for_many_ranges(self):
        self.public_film()
        self.get(f"v/{INCEPTION}", {"Range": "bytes=0-9"})
        self.get(f"v/{INCEPTION}", {"Range": "bytes=500-"})
        self.assertEqual([r[0] for r in FakeStreamingServer.requests], ["POST", "GET", "GET"])

    def test_watch_while_saving_a_relayed_stream_counts_as_playing_and_watched(self):
        copy_id = self.public_film()
        resp, body = self.get(f"v/{INCEPTION}")
        self.assertEqual((resp.status, body), (200, FakeStreamingServer.data))
        self.assertTrue(self.eventually(lambda: self.saves.watched("viktor", copy_id)))
        self.assertTrue(self.saves.is_playing(copy_id))

    def test_watch_while_saving_head_gives_the_streaming_servers_headers_and_records_nothing(self):
        copy_id = self.public_film()
        resp, body = self.get(f"v/{INCEPTION}", method="HEAD")
        self.assertEqual((resp.status, body, resp.getheader("Content-Length")), (200, b"", "1000"))
        self.assertEqual(FakeStreamingServer.requests[-1][:2], ("HEAD", f"/{HASH_A}/0"))
        self.assertFalse(self.saves.is_playing(copy_id))

    def test_watch_while_saving_an_unreachable_streaming_server_gives_502(self):
        self.public_film()
        closed = serve(FakeStreamingServer)
        url = f"http://127.0.0.1:{closed.server_port}"
        closed.shutdown()
        closed.server_close()
        other = self.serve_library(url)
        try:
            resp, _ = self.get(f"v/{INCEPTION}", server=other)
        finally:
            other.shutdown()
            other.server_close()
        self.assertEqual(resp.status, 502)

    def test_watch_prowlarr_in_order_serves_the_file_as_its_pieces_arrive(self):
        copy_id = self.archive_film(0, 3)
        later = [lambda: self.write_pieces(1), None, None, None, lambda: self.write_pieces(2), None]
        self.on_nap = lambda: (later.pop(0) or (lambda: None))() if later else None
        resp, body = self.get(f"v/{INCEPTION}")
        self.assertEqual(resp.status, 200)
        self.assertEqual(resp.getheader("Content-Length"), "350")
        self.assertEqual(resp.getheader("Content-Type"), "video/x-matroska")
        self.assertEqual(body, self.IA_DATA)
        self.assertTrue(self.eventually(lambda: self.saves.watched("viktor", copy_id)))

    def test_watch_while_saving_a_response_still_sending_keeps_its_copy_from_cleanup(self):
        copy_id = self.archive_film(0, 3)  # the tap needs the last piece too
        server = self.saves.one("SELECT * FROM copies WHERE id=?", (copy_id,))
        self.saves.x(
            "INSERT INTO copies (video_id, place, status, pref, release, release_key, path, created_at, progress_at, ready_at)"
            " VALUES (?, 'rd', 'ready', ?, ?, ?, 'https://real-debrid.com/d/X', ?, ?, ?)",
            (server["video_id"], server["pref"], server["release"], server["release_key"], self.now, self.now, self.now),
        )
        statuses = []

        def later():
            if len(self.naps) == 1:
                self.write_pieces(1)
                self.now += 3  # past the 2 s piece cache
                self.saves.available_bytes(copy_id, 100)  # seen done
                self.now += 1200  # the player reads piece 0 for 20 minutes, then piece 1 counts
            elif len(self.naps) == 2:  # one open-ended request, still sending
                self.saves.cleanup(self.now)
                statuses.append(self.saves.one("SELECT status FROM copies WHERE id=?", (copy_id,))["status"])

        self.on_nap = later
        self.get(f"v/{INCEPTION}")
        self.assertEqual(statuses, ["downloading"])

    def test_watch_prowlarr_in_order_a_seek_past_the_downloaded_part_waits_for_it(self):
        self.archive_film(0, 3)
        self.on_nap = lambda: self.write_pieces(2) if len(self.naps) == 1 else None
        resp, body = self.get(f"v/{INCEPTION}", {"Range": "bytes=250-"})
        self.assertEqual((resp.status, resp.getheader("Content-Range")), (206, "bytes 250-349/350"))
        self.assertEqual(body, self.IA_DATA[250:])
        self.assertGreater(len(self.naps), 0)

    def test_watch_prowlarr_in_order_ends_the_response_after_the_wait_without_new_bytes(self):
        self.archive_film(0, 3)
        resp, body = self.get(f"v/{INCEPTION}")
        self.assertEqual(resp.getheader("Content-Length"), "350")
        self.assertEqual(body, self.IA_DATA[:100])  # never the zeros of pieces not yet written
        self.assertEqual(sum(self.naps), library.GROWING_WAIT)

    def test_watch_prowlarr_in_order_keeps_reading_when_the_finished_file_is_renamed(self):
        self.archive_film(0)

        def finish():
            self.write_pieces(1, 2, 3)
            # qBittorrent drops ".!qB" from the name once the file is complete.
            os.rename(os.path.join(self.folder, self.IA_NAME + ".!qB"), os.path.join(self.folder, self.IA_NAME))

        self.on_nap = lambda: finish() if len(self.naps) == 1 else None
        self.web.qb.have(self.IA, 3)  # the tap needs the last piece too
        self.settle(self.saves.q("SELECT id FROM copies")[0]["id"])
        resp, body = self.get(f"v/{INCEPTION}")
        self.assertEqual(body, self.IA_DATA)

    def test_watch_prowlarr_in_order_head_gives_the_full_size(self):
        self.archive_film(0, 3)
        resp, body = self.get(f"v/{INCEPTION}", method="HEAD")
        self.assertEqual((resp.status, body, resp.getheader("Content-Length")), (200, b"", "350"))
        self.assertEqual(self.naps, [])


if __name__ == "__main__":
    unittest.main()
