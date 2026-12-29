"""A Stremio addon that plays films and episodes from our server, and saves
films and episodes to watch later (saves.py).

Files: qBittorrent saves a title into /downloads/stremio/<imdb id>/ (category
"stremio"). This addon lists those files as stream rows ("Our server") and
serves them over HTTPS with byte ranges, so Stremio plays them like any other
link and fetches subtitles for them as usual. For a series id tt…:S:E, every
video file under the title's folder whose name carries SxxEyy for that
episode; for a film, every video file in its folder. qBittorrent names an
unfinished file "<name>.!qB", so it never shows. Files are served only when
they are on that list, so no other path on the share is reachable.

Watching while saving: a tap on a copy still downloading plays it. A public
torrent plays through the Stremio streaming server in this namespace
(STREMIO_SERVER_URL), which fetches the pieces a seek needs first; this addon
relays its bytes. An AlaBala or Internet Archive file downloads in order, so it
is served from the share as its pieces arrive, and a seek past them waits.

Saves: each Stremio account installs its own manifest,
/<token>/a/<account>/manifest.json (viktor, emo), whose rows show "Saving 45%"
and play the copy once it is "Saved", and a second addon installed last,
/<token>/a/<account>/end/manifest.json, whose rows offer "Save this episode"
and "Remove save", so they come after every playable row; saves.py explains
the rules. The old /<token>/manifest.json is the viktor account.

Subtitles: the accounts in SUBTITLES_ACCOUNTS (viktor) also get a subtitles
resource, "English (synced)", timed to the sound of the file that plays;
subtitles.py explains how.

The token is the only gate, as for AIOStreams' own install URLs. The public
host is DNS-only (not proxied by Cloudflare), whose terms bar serving video
through its CDN; emo's rows use the internal host, as his TV on the Sofia LAN
has no hairpin NAT to our public address.

Standard library, plus ffmpeg and ffsubsync on the image (images/stremio-library).
Tests: cd files && python3 -m unittest test_library test_saves test_subtitles
"""
import hmac
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import saves as saves_module
from saves import RES, STREAM_ID, Refused, Saves, ServiceError, Stop, episode_of, videos
from subtitles import Subtitles, parse_extra

CONTENT_TYPES = {".mkv": "video/x-matroska", ".mp4": "video/mp4", ".m4v": "video/mp4", ".avi": "video/x-msvideo"}
CHUNK = 1 << 20
ACTIONS = ("v", "follow", "remove", "retry")
STREMIO_URL = "http://stremio.stremio.svc.cluster.local"
# Headers of the streaming server and Real-Debrid a player needs for ranges and caching.
RELAYED = ("Content-Length", "Content-Range", "Accept-Ranges", "Last-Modified", "ETag")
STARTED_FOR = 3600.0  # start a torrent on the streaming server again after this, in case it dropped it
# An in-order read waits this long for the next piece, then ends the response:
# 60 s for qBittorrent to finish it, plus PIECE_SETTLE for its bytes to reach the share.
GROWING_WAIT = 60.0 + saves_module.PIECE_SETTLE
GROWING_POLL = 1.0
NOTE_EVERY = 60.0     # a response still sending marks its copy as playing this often; see Saves.is_playing

MANIFEST = {
    "id": "me.viktorbarzin.library",
    "version": "1.0.0",
    "name": "Our server",
    "description": "Films and episodes downloaded to our server.",
    "resources": ["stream"],
    "types": ["movie", "series"],
    "idPrefixes": ["tt"],
    "catalogs": [],
}

def quote(path: str) -> str:
    return urllib.parse.quote(path, safe="/")


def size_label(size: int) -> str:
    return f"{size / 1e9:.2f} GB" if size >= 1e8 else f"{size / 1e6:.0f} MB"


def rows(root: str, base: str, kind: str, media_id: str, skip: set[str] | frozenset[str] = frozenset()) -> list[dict]:
    """Rows for the files on our server; base is https://<host>/<token>[/a/<account>]."""
    m = STREAM_ID.match(media_id)
    if not m:
        return []
    imdb, season, episode = m.group(1), m.group(2), m.group(3)
    out = []
    for rel in videos(root, imdb):
        if rel in skip:
            continue
        name = os.path.basename(rel)
        if kind == "series":
            if season is None or episode_of(name) != (int(season), int(episode)):
                continue
        elif season is not None:
            continue
        size = os.path.getsize(os.path.join(root, imdb, rel))
        res = RES.search(name)
        out.append(
            {
                "name": "Our server" + (f"\n{res.group(1)}p" if res else ""),
                "title": f"{name}\n💾 {size_label(size)}",
                "url": f"{base}/file/{imdb}/{quote(rel)}",
                "behaviorHints": {"filename": name, "videoSize": size, "bingeGroup": "me.viktorbarzin.library"},
            }
        )
    return out


def parse_range(header: str | None, size: int) -> tuple[int, int] | None | str:
    """(start, end) inclusive; None for the whole file; "bad" when unsatisfiable."""
    if not header or not header.startswith("bytes=") or "," in header:
        return None
    first, _, last = header[6:].strip().partition("-")
    try:
        if first == "":
            n = int(last)
            if n <= 0:
                return "bad"
            return max(0, size - n), size - 1
        start = int(first)
        end = int(last) if last else size - 1
    except ValueError:
        return None
    if start >= size or end < start:
        return "bad"
    return start, min(end, size - 1)


def content_range_start(value: str | None) -> tuple[int, int] | None:
    """(start, total) from "bytes 10-19/1000"."""
    m = re.match(r"^bytes (\d+)-\d+/(\d+)$", value or "")
    return (int(m.group(1)), int(m.group(2))) if m else None


def make_handler(root: str, token: str, public_url: str, saves: Saves | None = None, subs: Subtitles | None = None,
                 stremio_url: str = STREMIO_URL, sleep=time.sleep):
    started: dict[str, float] = {}  # info hash -> when the streaming server was told to start it

    def stremio(path: str, method: str = "GET", data: bytes | None = None, headers: dict | None = None, timeout: float = 30):
        request = urllib.request.Request(f"{stremio_url}{path}", data=data, method=method, headers=headers or {})
        return urllib.request.urlopen(request, timeout=timeout)

    def start_torrent(h: str) -> None:
        """A plain GET of a file starts the torrent with no trackers, so it finds
        peers through DHT alone; /create with an empty JSON body uses the
        server's tracker list (as stacks/servarr/aiostreams/files/p2p_row.py)."""
        now = time.monotonic()
        if now - started.get(h, -STARTED_FOR) < STARTED_FOR:
            return
        with stremio(f"/{h}/create", method="POST", data=b"{}", headers={"Content-Type": "application/json"}):
            pass
        started[h] = now

    def account_manifest(account: str) -> dict:
        assert saves is not None
        data = saves_module.manifest(saves.accounts[account])
        if subs and account in subs.accounts:
            data["resources"] = [*data["resources"], "subtitles"]
        return data

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args: object) -> None:  # one line per request, token hidden
            sys.stderr.write("%s %s\n" % (self.command, self.path.replace(token, "<token>")[:200]))

        def send_json(self, data: dict, no_store: bool = False) -> None:
            body = json.dumps(data).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            if no_store:
                self.send_header("Cache-Control", "no-store")
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def not_found(self) -> None:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()

        def do_HEAD(self) -> None:
            self.handle_request(head=True)

        def do_GET(self) -> None:
            self.handle_request(head=False)

        def handle_request(self, head: bool) -> None:
            path = urllib.parse.urlsplit(self.path).path
            if path in ("/", "/healthz"):  # / for the uptime monitor, which probes the root
                self.send_json({"ok": True})
                return
            parts = path.split("/", 2)  # "", token, rest
            if len(parts) < 3 or not hmac.compare_digest(parts[1].encode(), token.encode()):
                self.not_found()
                return
            rest = parts[2]
            m = re.match(r"^a/([a-z]+)/(.+)$", rest)
            if m:
                if saves is None or m.group(1) not in saves.accounts:
                    self.not_found()
                    return
                account = m.group(1)
                self.account_route(account, m.group(2), f"{saves.accounts[account].public_url}/{token}/a/{account}", head)
                return
            # The old install URL: files only, or the viktor account when saves run.
            if saves is not None and "viktor" in saves.accounts and rest != "manifest.json":
                self.account_route("viktor", rest, f"{public_url}/{token}", head)
                return
            if rest == "manifest.json":
                self.send_json(account_manifest("viktor") if saves and "viktor" in saves.accounts else MANIFEST)
                return
            self.account_route(None, rest, f"{public_url}/{token}", head)

        def account_route(self, account: str | None, rest: str, file_base: str, head: bool) -> None:
            if rest == "manifest.json" and saves and account:
                self.send_json(account_manifest(account))
                return
            # The save addon, installed last: only the Save and Remove rows.
            if saves and account and rest.startswith("end/"):
                m = re.match(r"^end/stream/(movie|series)/([^/]+)\.json$", rest)
                vid = urllib.parse.unquote(m.group(2)) if m else ""
                if rest == "end/manifest.json":
                    self.send_json(saves_module.save_manifest(saves.accounts[account]))
                elif m and STREAM_ID.match(vid):
                    self.send_json({"streams": saves.rows(account, m.group(1), vid, status=False)[1]})
                else:
                    self.not_found()
                return
            m = re.match(r"^subtitles/(movie|series)/([^/]+?)(?:/([^/]+))?\.json$", rest)
            if m and account:
                # An install whose manifest still lists subtitles gets an empty
                # list once its account is off, not an error on every play.
                vid = urllib.parse.unquote(m.group(2))
                enabled = subs is not None and account in subs.accounts and STREAM_ID.match(vid)
                found = subs.listing(m.group(1), vid, parse_extra(m.group(3) or ""), file_base) if subs and enabled else []
                self.send_json({"subtitles": found})
                return
            if subs and account in subs.accounts:
                m = re.match(r"^sub/([0-9a-f]{16})\.srt$", rest)
                if m:
                    self.send_subtitle(subs.file(m.group(1)), head)
                    return
            if rest == "catalog/movie/saved.json" and saves and account:
                self.send_json({"metas": saves.catalog(account)})
                return
            m = re.match(r"^stream/(movie|series)/([^/]+)\.json$", rest)
            if m:
                kind, media_id = m.group(1), urllib.parse.unquote(m.group(2))
                if account and saves:
                    if not STREAM_ID.match(media_id):
                        self.not_found()
                        return
                    imdb = media_id.split(":")[0]
                    found = saves.rows(account, kind, media_id)[0] + rows(root, file_base, kind, media_id, saves.saved_paths(account, imdb))
                    # The status row tells the state now (rows.state-fresh): Stremio must ask again on each opening.
                    self.send_json({"streams": found, "cacheMaxAge": 0}, no_store=True)
                    return
                self.send_json({"streams": rows(root, file_base, kind, media_id)})
                return
            m = re.match(r"^file/(tt\d+)/(.+)$", rest)
            if m:
                imdb, rel = m.group(1), urllib.parse.unquote(m.group(2))
                if rel in videos(root, imdb):
                    copy_id = saves.server_copy_at(imdb, rel) if saves and account else None
                    self.send_file(os.path.join(root, imdb, rel), head, account, copy_id)
                    return
            m = re.match(r"^([a-z]+)/([^/]+)$", rest)
            if m and m.group(1) in ACTIONS and saves and account:
                vid = urllib.parse.unquote(m.group(2))
                if STREAM_ID.match(vid):
                    self.tap(account, m.group(1), vid, head)
                    return
            self.not_found()

        def send_subtitle(self, body: bytes | None, head: bool) -> None:
            if body is None:
                self.not_found()
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/x-subrip; charset=utf-8")
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if not head:
                self.wfile.write(body)

        def tap(self, account: str, action: str, vid: str, head: bool) -> None:
            assert saves is not None
            if head:  # a HEAD never records anything
                save = saves.save_of(account, vid)
                result = saves.play_now(account, vid) if save and save["state"] != "removed" else None
                # A Real-Debrid copy answers with the clip: its link costs a Real-Debrid call.
                if result is None or result[0] == "rd":
                    result = ("clip", "saved" if save is None else "saving")
            else:
                result = saves.tap(account, action, vid)
            kind = result[0]
            if kind == "clip":
                self.send_file(saves.clip_path(account, result[1]), head, None, None, clip=True)
            elif kind == "server":
                self.send_file(result[1], head, account, result[2])
            elif kind == "stream":
                self.stream(account, result[1], head)
            elif kind == "inorder":
                self.send_growing(account, result[1], head)
            else:
                self.proxy(account, result[1])

        def send_file(self, full: str, head: bool, account: str | None, copy_id: int | None, clip: bool = False) -> None:
            try:
                f = open(full, "rb")
                size = os.fstat(f.fileno()).st_size
            except OSError:
                self.not_found()
                return
            with f:
                span = self.file_headers(full, size, clip)
                if span is None or head:
                    return
                note = self.noter(account, copy_id, span[0], size) if saves and account and copy_id is not None else None
                self.pump(f, span[0], span[1], lambda pos: CHUNK, note)

        def send_growing(self, account: str, info: dict, head: bool) -> None:
            """A file qBittorrent is still writing in download order. Its size is the
            copy's, as qBittorrent allocates the whole file first: unwritten bytes
            read as zeros, so a byte goes out only once its piece is in."""
            assert saves is not None
            path, size, copy_id = info["path"], info["size"], info["copy_id"]
            final = path.removesuffix(".!qB")
            try:
                # An open file survives qBittorrent dropping ".!qB" from its name when
                # it completes; only a rename before the open needs the final name.
                # Unbuffered: a read-ahead buffer would keep zeros of pieces not yet written.
                f = open(path if os.path.exists(path) else final, "rb", buffering=0)
            except OSError:
                self.not_found()
                return
            with f:
                span = self.file_headers(final, size, False)
                if span is None or head:
                    return
                self.pump(f, span[0], span[1], lambda pos: self.wait_for_piece(copy_id, pos),
                          self.noter(account, copy_id, span[0], size))

        def wait_for_piece(self, copy_id: int, pos: int) -> int:
            """Bytes from pos that are written; waits up to GROWING_WAIT for the
            next piece, then 0 ends the response and the player asks again."""
            assert saves is not None
            waited = 0.0
            while True:
                n = saves.available_bytes(copy_id, pos)
                if n > 0 or waited >= GROWING_WAIT:
                    return n
                sleep(GROWING_POLL)
                waited += GROWING_POLL

        def file_headers(self, name: str, size: int, clip: bool) -> tuple[int, int] | None:
            """Send the status and headers for the player's Range; the span to send, or None after a 416."""
            rng = parse_range(self.headers.get("Range"), size)
            if rng == "bad":
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{size}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return None
            start, end = rng if rng else (0, size - 1)
            self.send_response(206 if rng else 200)
            ext = os.path.splitext(name)[1].lower()
            self.send_header("Content-Type", CONTENT_TYPES.get(ext, "application/octet-stream"))
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Content-Length", str(end - start + 1))
            if clip:
                self.send_header("Cache-Control", "no-store")
            if rng:
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
            self.end_headers()
            return start, end

        def noter(self, account: str, copy_id: int, start: int, size: int):
            """note(end, done) records bytes [start, end) as delivered when the response
            ends and every NOTE_EVERY while it sends: a player often reads a whole film
            through one open request, and cleanup must see that copy as playing."""
            assert saves is not None
            last = [None]

            def note(end: int, done: bool = False) -> None:
                now = saves.clock()
                if done or last[0] is None or now - last[0] >= NOTE_EVERY:
                    last[0] = now
                    saves.delivered(account, copy_id, start, end, size)
            return note

        def pump(self, f, start: int, end: int, ready, note=None) -> int:
            """Send bytes start..end of f, at most ready(pos) at a time; the count sent."""
            pos = start
            try:
                while pos <= end:
                    n = min(CHUNK, end - pos + 1, ready(pos))
                    if n <= 0:
                        break
                    f.seek(pos)
                    chunk = f.read(n)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    pos += len(chunk)
                    if note:
                        note(pos)
            except (BrokenPipeError, ConnectionResetError):
                pass  # the player seeks by dropping the connection
            if note:
                note(pos, done=True)
            if pos <= end:
                self.close_connection = True  # a short body must end, or the player waits for the rest
            return pos - start

        def stream(self, account: str, info: dict, head: bool) -> None:
            """A public torrent still downloading: the streaming server fetches the
            pieces a range needs first, and its bytes come through here."""
            assert saves is not None
            h, idx = info["hash"], info["file_idx"]
            headers = {"Range": self.headers["Range"]} if self.headers.get("Range") else {}
            try:
                start_torrent(h)
                upstream = stremio(f"/{h}/{idx}", method="HEAD" if head else "GET", headers=headers, timeout=60)
            except urllib.error.HTTPError as e:
                saves.log(f"no stream of {info['name']}: the streaming server answered {e.code}")
                self.empty(416 if e.code == 416 else 502)
                return
            except (OSError, ValueError) as e:  # URLError and timeouts are OSErrors
                saves.log(f"no stream of {info['name']}: {e!r}")
                self.empty(502)
                return
            with upstream:
                self.relay(upstream, account, info["copy_id"], info["name"], 0, head)

        def empty(self, status: int) -> None:
            self.send_response(status)
            self.send_header("Content-Length", "0")
            self.end_headers()

        def proxy(self, account: str, copy: dict) -> None:
            """A Real-Debrid copy: the bytes come through Sofia, so Real-Debrid
            sees one IP for every player."""
            assert saves is not None
            rng = self.headers.get("Range")
            try:
                upstream = saves.opener(saves.upstream_url(copy), rng)
            except Refused:
                saves.refused_at_play(copy)
                self.send_file(saves.clip_path(account, "saving"), False, None, None, clip=True)
                return
            except (Stop, ServiceError, OSError, urllib.error.URLError) as e:
                saves.log(f"no playback of {copy['release']}: {e!r}")
                self.empty(502)
                return
            try:
                self.relay(upstream, account, copy["id"], str(copy.get("release") or ""), copy["size"] or 0, False)
            finally:
                upstream.close()

        def relay(self, upstream, account: str, copy_id: int, name: str, size: int, head: bool) -> None:
            """Send an upstream answer on to the player and record what it delivered."""
            assert saves is not None
            status, headers = upstream.status, upstream.headers
            self.send_response(status)
            # Real-Debrid answers application/force-download; players get the
            # video type from the file name, as for files on our server.
            kind = CONTENT_TYPES.get(os.path.splitext(name)[1].lower()) or headers.get("Content-Type")
            if kind:
                self.send_header("Content-Type", str(kind))
            for header in RELAYED:
                value = headers.get(header)
                if value:
                    self.send_header(header, str(value))
            self.send_header("Access-Control-Allow-Origin", "*")
            self.end_headers()
            if head or status >= 400:
                return
            span = content_range_start(headers.get("Content-Range"))
            start, total = span if span else (0, int(headers.get("Content-Length") or size or 0))
            note = self.noter(account, copy_id, start, total or size)
            pos = start
            try:
                while True:
                    chunk = upstream.read(CHUNK)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    pos += len(chunk)
                    note(pos)
            except OSError:  # the player dropped the connection, or the upstream stalled
                self.close_connection = True
            note(pos, done=True)

    return Handler


def main() -> None:
    root = os.environ.get("LIBRARY_DIR", "/media")
    token = os.environ["LIBRARY_TOKEN"]
    public_url = os.environ["PUBLIC_URL"].rstrip("/")
    port = int(os.environ.get("PORT", "8080"))
    saves = None
    subs = None
    if os.environ.get("DATA_DIR"):
        saves = Saves(saves_module.config_from_env(dict(os.environ), root, token))
        saves.start()
        accounts = frozenset(a.strip() for a in os.environ.get("SUBTITLES_ACCOUNTS", "").split(",") if a.strip())
        if accounts:
            subs = Subtitles(os.path.join(os.environ["DATA_DIR"], "subs"), root, saves.rd, saves_module.http_fetch, accounts & set(saves.accounts))
    stremio_url = os.environ.get("STREMIO_SERVER_URL", STREMIO_URL).rstrip("/")
    server = ThreadingHTTPServer(("0.0.0.0", port), make_handler(root, token, public_url, saves, subs, stremio_url))
    server.daemon_threads = True
    sys.stderr.write(f"library: serving {root} on :{port}" + (" with saves" if saves else "") + "\n")
    server.serve_forever()


if __name__ == "__main__":
    main()
