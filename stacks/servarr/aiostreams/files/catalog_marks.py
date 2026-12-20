"""Stremio catalog rows that mark the titles nobody can watch.

Viktor opened films from the rows and found no sources (2026-12-20). This addon
serves the same catalog rows as the addons it wraps (MDBList lists, Cinemeta,
AIOStreams' streaming-service rows) on both household accounts, and gives a
dimmed poster with a red "NO SOURCES" band to each title that has no
Real-Debrid stream and no torrent with a seeder. Spec: specs/002-stremio-unwatchable-marks/spec.md.

Install URL per wrapped addon:

    https://<host>/<token>/w/<base64url of the upstream manifest URL>/manifest.json

It wraps only the movie and series catalogs without a required extra; the
upstream addon keeps the rest (Cinemeta's "Last videos", for example). Each
account keeps each upstream addon for its other resources, with those
catalogs removed from its stored manifest.

A background worker checks one title at a time, every CHECK_EVERY_S seconds,
against AIOStreams on localhost: Viktor's main config (Real-Debrid rows), then
variant "p2p" (torrent rows). Torrent rows that show no peer count (Comet,
StremThru) are scraped on public UDP trackers (BEP 15). A title that would be
marked is first asked of variant "bg-rows" (emo's rows, with the Zamunda BG
archive). A series is checked on its first episode. Titles enter the queue when a row shows them; a row shows
a title unmarked until its check finishes.

The poster renderer needs Pillow, which the container installs at start.
Tests: cd files && python3 -m unittest test_catalog_marks
"""
import base64
import hashlib
import io
import json
import os
import random
import re
import socket
import struct
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("PORT", "8084"))
TYPES = ("movie", "series")
IMDB = re.compile(r"^tt\d+$")
SEGMENT = re.compile(r"^[A-Za-z0-9_-]+$")
PEERS = re.compile(r"👥\s*(\d+)")
# How long a result holds before the title is checked again.
RECHECK_S = {"ok": 7 * 86400, "none": 86400, "unknown": 1800}
# A title no row has shown for this long leaves the queue.
FORGET_S = 14 * 86400
CHECK_EVERY_S = float(os.environ.get("CHECK_EVERY_S", "8"))
TRACKERS = (("tracker.opentrackr.org", 1337), ("open.stealth.si", 80), ("tracker.torrent.eu.org", 451))
MAX_POSTER_BYTES = 5 * 1024 * 1024

AioFn = Callable[[str, str, str | None], list[dict]]
ScrapeFn = Callable[[list[str]], dict[str, int] | None]


def log(message: str) -> None:
    print(message, file=sys.stderr, flush=True)


def b64u(text: str) -> str:
    return base64.urlsafe_b64encode(text.encode()).decode().rstrip("=")


def unb64u(segment: str) -> str | None:
    if not SEGMENT.match(segment):
        return None
    try:
        return base64.urlsafe_b64decode(segment + "=" * (-len(segment) % 4)).decode()
    except (ValueError, UnicodeDecodeError):
        return None


def is_web_url(url: str | None) -> bool:
    return bool(url) and urllib.parse.urlsplit(url).scheme in ("http", "https")


# ------------------------------------------------------------------ routes
def route(path: str, token: str) -> tuple | None:
    path = urllib.parse.urlsplit(path).path
    if path in ("/", "/healthz"):
        return ("health",)
    parts = path.strip("/").split("/")
    if len(parts) < 3 or parts[0] != token:
        return None
    if parts[1] == "poster" and len(parts) == 3 and parts[2].endswith(".jpg"):
        url = unb64u(parts[2][: -len(".jpg")])
        return ("poster", url) if is_web_url(url) else None
    if parts[1] != "w":
        return None
    upstream = unb64u(parts[2])
    if not is_web_url(upstream) or not upstream.endswith("/manifest.json"):
        return None
    rest = parts[3:]
    if rest == ["manifest.json"]:
        return ("manifest", upstream)
    if len(rest) in (3, 4) and rest[0] == "catalog" and rest[1] in TYPES and rest[-1].endswith(".json"):
        rest = [urllib.parse.unquote(p) for p in rest]
        rest[-1] = rest[-1][: -len(".json")]
        extra = rest[3] if len(rest) == 4 else None
        return ("catalog", upstream, rest[1], rest[2], extra)
    return None


def catalog_url(upstream: str, kind: str, catalog_id: str, extra: str | None) -> str:
    base = upstream[: -len("/manifest.json")]
    path = f"{base}/catalog/{kind}/{urllib.parse.quote(catalog_id, safe='')}"
    if extra:
        path += "/" + urllib.parse.quote(extra, safe="=&")
    return path + ".json"


# ---------------------------------------------------------------- manifest
def wrappable(catalog: dict) -> bool:
    """Movie and series catalogs, except those whose required extra has no
    options: the client fills those itself (Cinemeta's "Last videos" and
    "Calendar videos" take the library's ids). A required extra with options,
    such as the year of Cinemeta's "New", is chosen on screen and passes
    through."""
    if catalog.get("type") not in TYPES:
        return False
    extras = catalog.get("extra") or []
    required = set(catalog.get("extraRequired") or []) | {e.get("name") for e in extras if e.get("isRequired")}
    with_options = {e.get("name") for e in extras if e.get("options")}
    return required <= with_options


def wrap_manifest(upstream: dict) -> dict:
    catalogs = [c for c in upstream.get("catalogs") or [] if wrappable(c)]
    return {
        "id": f"{upstream['id']}.marked",
        "version": upstream.get("version") or "1.0.0",
        "name": upstream.get("name") or upstream["id"],
        "description": (upstream.get("description") or "")
        + " Rows marked: titles with no source show a dimmed poster.",
        "resources": ["catalog"],
        "types": sorted({c["type"] for c in catalogs}),
        "catalogs": catalogs,
        "logo": upstream.get("logo"),
    }


def kept_catalogs(upstream: dict) -> list[dict]:
    """The catalogs the upstream addon keeps in the shared account."""
    return [c for c in upstream.get("catalogs") or [] if not wrappable(c)]


# ------------------------------------------------------------------- check
def peers_in(row: dict) -> int | None:
    found = PEERS.search(row.get("description") or row.get("title") or "")
    return int(found.group(1)) if found else None


def is_error(row: dict) -> bool:
    return (row.get("streamData") or {}).get("type") == "error" or "[❌]" in (row.get("name") or "")


def is_playable(row: dict) -> bool:
    if is_error(row) or (row.get("streamData") or {}).get("type") == "statistic":
        return False
    return bool(row.get("url") or row.get("infoHash") or row.get("ytId"))


def check(kind: str, media_id: str, aio: AioFn, scrape: ScrapeFn) -> tuple[str, str]:
    """("ok" | "none" | "unknown", why) for one title."""
    sid = f"{media_id}:1:1" if kind == "series" else media_id
    state, why = debrid_or_torrent(kind, sid, aio, scrape)
    if state != "none":
        return state, why
    # emo's rows (variant bg-rows) add the Zamunda BG archive; ask it only
    # before marking, so most titles cost no extra lookup.
    try:
        rows = aio(kind, sid, "bg-rows")
    except (urllib.error.URLError, TimeoutError, OSError, ValueError, KeyError) as e:
        return "unknown", f"AIOStreams bg-rows: {e!r}"
    if any(is_playable(r) for r in rows):
        return "ok", "bulgarian archive row"
    errors = [r for r in rows if is_error(r)]
    if errors:
        return "unknown", f"bg-rows error row: {errors[0].get('name')} {errors[0].get('description') or ''}".strip()
    return state, why


def debrid_or_torrent(kind: str, sid: str, aio: AioFn, scrape: ScrapeFn) -> tuple[str, str]:
    try:
        main = aio(kind, sid, None)
        if any(is_playable(r) for r in main):
            return "ok", "debrid row"
        errors = [r for r in main if is_error(r)]
        if errors:
            first = errors[0]
            return "unknown", f"error row: {first.get('name')} {first.get('description') or ''}".strip()
        torrents = [r for r in aio(kind, sid, "p2p") if r.get("infoHash")]
    except (urllib.error.URLError, TimeoutError, OSError, ValueError, KeyError) as e:
        return "unknown", f"AIOStreams: {e!r}"
    if not torrents:
        return "none", "no rows"
    counted = [peers_in(r) for r in torrents]
    if any(n for n in counted if n):
        return "ok", "seeded torrent"
    unknown = [r["infoHash"].lower() for r, n in zip(torrents, counted) if n is None]
    if not unknown:
        return "none", "no seeders"
    seeders = scrape(unknown)
    if seeders is None:
        return "unknown", "trackers did not answer"
    if any(seeders.get(h, 0) > 0 for h in unknown):
        return "ok", "seeded torrent (tracker)"
    return "none", "no seeders"


def scrape_trackers(hashes: list[str], trackers=TRACKERS, timeout: float = 5) -> dict[str, int] | None:
    """Most seeders any tracker reports per hash; None when none answered."""
    best: dict[str, int] = {}
    answered = False
    for host, port in trackers:
        try:
            got = scrape_one(host, port, hashes[:70], timeout)
        except (OSError, struct.error, ValueError) as e:
            log(f"scrape {host}: {e!r}")
            continue
        answered = True
        for h, n in got.items():
            best[h] = max(best.get(h, 0), n)
    return best if answered else None


def scrape_one(host: str, port: int, hashes: list[str], timeout: float) -> dict[str, int]:
    address = socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_DGRAM)[0][4]
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.settimeout(timeout)
        tid = random.getrandbits(32)
        s.sendto(struct.pack(">QII", 0x41727101980, 0, tid), address)
        action, got_tid, conn = struct.unpack(">IIQ", s.recv(16))
        if action != 0 or got_tid != tid:
            raise ValueError("bad connect reply")
        tid = random.getrandbits(32)
        s.sendto(struct.pack(">QII", conn, 2, tid) + b"".join(bytes.fromhex(h) for h in hashes), address)
        reply = s.recv(8 + 12 * len(hashes))
        action, got_tid = struct.unpack(">II", reply[:8])
        if action != 2 or got_tid != tid:
            raise ValueError("bad scrape reply")
        return {h: struct.unpack(">I", reply[8 + 12 * i: 12 + 12 * i])[0]
                for i, h in enumerate(hashes) if len(reply) >= 20 + 12 * i}


# ------------------------------------------------------------------- store
class Store:
    """Check results and the queue, kept in one JSON file."""

    def __init__(self, data_dir: str):
        self.path = os.path.join(data_dir, "marks.json")
        self.lock = threading.Lock()
        self.titles: dict[str, dict] = {}
        try:
            with open(self.path) as f:
                self.titles = json.load(f)
        except (FileNotFoundError, ValueError):
            pass

    @staticmethod
    def key(kind: str, media_id: str) -> str:
        return f"{kind}/{media_id}"

    def _save(self) -> None:
        tmp = self.path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(self.titles, f)
        os.replace(tmp, self.path)

    def seen(self, items: list[tuple[str, str]], now: float) -> None:
        with self.lock:
            for kind, media_id in items:
                self.titles.setdefault(self.key(kind, media_id), {})["seen"] = now

    def state(self, kind: str, media_id: str) -> str | None:
        return self.titles.get(self.key(kind, media_id), {}).get("state")

    def record(self, kind: str, media_id: str, state: str, why: str, now: float) -> None:
        with self.lock:
            entry = self.titles.setdefault(self.key(kind, media_id), {"seen": now})
            entry.update(state=state, why=why, checked=now)
            self._save()

    def next_due(self, now: float) -> tuple[str, str] | None:
        due = []
        with self.lock:
            for key, e in self.titles.items():
                if now - e.get("seen", 0) > FORGET_S:
                    continue
                if "checked" not in e:
                    # Newest IMDb ids first: new releases most often have no source.
                    due.append((0, -int(key.rsplit("tt", 1)[-1] or 0), key))
                elif now - e["checked"] > RECHECK_S[e["state"]]:
                    due.append((e["checked"], 0, key))
        if not due:
            return None
        kind, media_id = min(due)[2].split("/", 1)
        return kind, media_id

    def prune(self, now: float) -> None:
        with self.lock:
            self.titles = {k: e for k, e in self.titles.items() if now - e.get("seen", 0) <= FORGET_S}
            self._save()


# ----------------------------------------------------------------- catalog
def mark_catalog(body: dict, store: Store, public_url: str, token: str, now: float) -> dict:
    metas = body.get("metas") or []
    titles = [(m.get("type"), m["id"]) for m in metas if m.get("type") in TYPES and IMDB.match(m.get("id") or "")]
    store.seen(titles, now)
    for meta in metas:
        if meta.get("type") in TYPES and IMDB.match(meta.get("id") or "") \
                and store.state(meta["type"], meta["id"]) == "none" and is_web_url(meta.get("poster")):
            meta["poster"] = f"{public_url}/{token}/poster/{b64u(meta['poster'])}.jpg"
    return body


def render_poster(data: bytes) -> bytes:
    from PIL import Image, ImageDraw, ImageEnhance, ImageFont, ImageOps

    image = Image.open(io.BytesIO(data)).convert("RGB")
    grey = ImageEnhance.Brightness(ImageOps.grayscale(image).convert("RGB")).enhance(0.4)
    w, h = grey.size
    draw = ImageDraw.Draw(grey)
    top, bottom = int(h * 0.43), int(h * 0.57)
    draw.rectangle((0, top, w, bottom), fill=(185, 28, 28))
    font = ImageFont.load_default(size=max(12, int((bottom - top) * 0.5)))
    draw.text((w / 2, (top + bottom) / 2), "NO SOURCES", fill=(255, 255, 255), font=font, anchor="mm")
    out = io.BytesIO()
    grey.save(out, "JPEG", quality=85)
    return out.getvalue()


# -------------------------------------------------------------------- http
def http_get(url: str, auth: tuple[str, str] | None = None, limit: int | None = None) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": "catalog-marks"})
    if auth:
        token = base64.b64encode(f"{auth[0]}:{auth[1]}".encode()).decode()
        request.add_header("Authorization", "Basic " + token)
    with urllib.request.urlopen(request, timeout=30) as response:
        data = response.read(limit + 1 if limit else -1)
    if limit and len(data) > limit:
        raise ValueError("response too large")
    return data


class Aio:
    """Stream rows from AIOStreams on localhost, as the other sidecars ask."""

    def __init__(self, base: str, uuid: str, password: str, get=http_get):
        self.base, self.uuid, self.password, self.get = base, uuid, password, get
        self.encrypted: str | None = None

    def _encrypted(self, refresh: bool) -> str:
        if refresh or self.encrypted is None:
            data = json.loads(self.get(f"{self.base}/api/v1/user", auth=(self.uuid, self.password)))
            self.encrypted = data["data"]["encryptedPassword"]
        return self.encrypted

    def __call__(self, kind: str, media_id: str, variant: str | None) -> list[dict]:
        for refresh in (False, True):
            enc = urllib.parse.quote(self._encrypted(refresh), safe="")
            url = f"{self.base}/stremio/{self.uuid}/{enc}" + (f"/v/{variant}" if variant else "")
            url += f"/stream/{kind}/{urllib.parse.quote(media_id, safe=':')}.json"
            try:
                return json.loads(self.get(url)).get("streams", [])
            except urllib.error.HTTPError as e:
                if e.code not in (401, 403) or refresh:
                    raise
        return []


def worker(store: Store, aio: AioFn, scrape: ScrapeFn) -> None:
    last_prune = 0.0
    while True:
        now = time.time()
        if now - last_prune > 86400:
            store.prune(now)
            last_prune = now
        due = store.next_due(now)
        if due:
            state, why = check(due[0], due[1], aio, scrape)
            store.record(due[0], due[1], state, why, time.time())
            log(f"{due[0]} {due[1]}: {state} ({why})")
        time.sleep(CHECK_EVERY_S)


def make_handler(store: Store, public_url: str, token: str, poster_dir: str):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            pass

        def _send(self, status: int, data: bytes, content_type: str, cache: str = "max-age=600") -> None:
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Cache-Control", cache)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def _json(self, status: int, body: dict) -> None:
            self._send(status, json.dumps(body).encode(), "application/json")

        def do_GET(self):
            target = route(self.path, token)
            try:
                if target is None:
                    return self._send(404, b"", "text/plain")
                if target[0] == "health":
                    return self._json(200, {"ok": True})
                if target[0] == "manifest":
                    return self._json(200, wrap_manifest(json.loads(http_get(target[1]))))
                if target[0] == "catalog":
                    body = json.loads(http_get(catalog_url(*target[1:])))
                    return self._json(200, mark_catalog(body, store, public_url, token, time.time()))
                self._poster(target[1])
            except (urllib.error.URLError, TimeoutError, OSError, ValueError, KeyError) as e:
                log(f"{target[0]} failed: {e!r}")
                self._send(502, b"", "text/plain")

        def _poster(self, url: str) -> None:
            path = os.path.join(poster_dir, hashlib.sha1(url.encode()).hexdigest() + ".jpg")
            try:
                with open(path, "rb") as f:
                    data = f.read()
            except FileNotFoundError:
                data = render_poster(http_get(url, limit=MAX_POSTER_BYTES))
                with open(path + ".tmp", "wb") as f:
                    f.write(data)
                os.replace(path + ".tmp", path)
            self._send(200, data, "image/jpeg", cache="max-age=86400")

    return Handler


def main() -> None:
    token = os.environ["CATALOG_MARKS_TOKEN"]
    data_dir = os.environ.get("DATA_DIR", "/app/data/catalog-marks")
    poster_dir = os.path.join(data_dir, "posters")
    os.makedirs(poster_dir, exist_ok=True)
    store = Store(data_dir)
    aio = Aio(os.environ.get("AIOSTREAMS_BASE", "http://localhost:3000"),
              os.environ["AIOSTREAMS_UUID"], os.environ["AIOSTREAMS_PASSWORD"])
    threading.Thread(target=worker, args=(store, aio, scrape_trackers), daemon=True).start()
    handler = make_handler(store, os.environ["PUBLIC_URL"].rstrip("/"), token, poster_dir)
    ThreadingHTTPServer(("", PORT), handler).serve_forever()


if __name__ == "__main__":
    main()
