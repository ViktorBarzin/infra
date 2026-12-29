"""Saved films and episodes for the "Our server" Stremio addon.

A viewer taps "Save this episode" (or "Save this film", or "Save the season
from here", a Follow) under a title in Stremio. The addon keeps a copy of a
release to watch now or later, and plays it as soon as it can. Words as in
GLOSSARY.md, "Saved films and episodes": Save, Follow, Saver, Copy, Watched,
Source, Watching while saving. (A "Download" is the London tablet's offline
file, a different feature.) Spec: specs/015-stremio-saves/spec.md.

Rows and the Continue Watching rule. Stremio core remembers the last row
tapped for a title and Continue Watching opens that row again (see the
docstring of stacks/servarr/aiostreams/files/download_row.py). So the Save row
and the Saved row of one video share one URL per account,
/<token>/a/<account>/v/<video id>. Remove save and Try again have their own
URLs, which act and then play a clip; a Follow answers with the "season" clip.

A tap. It records the save and plays the first copy that can play: on
Real-Debrid and ready, on our server and finished, on our server and still
downloading (watching while saving). When there is none, the worker serves
this save before any other (without the 6-hour wait) and the tap waits up to
20 s for one, then plays the "Saving" clip while the save carries on.
Watching while saving: a public torrent plays through our Stremio streaming
server, which fetches the part a viewer seeks to (it plays a file by its
index in the server's own file list: AIOStreams' fileIdx, else asked of the
server while a tap waits); a copy from a Prowlarr
source plays from qBittorrent's own file in download order, once the first
and last pieces of the file are in (available_bytes and file_ready say how
far library.py may read; a piece counts PIECE_SETTLE after qBittorrent has it,
once its bytes have reached the NFS server).

Sources and the pick. Each try ranks together the rows of AIOStreams
(Viktor's config; emo's saves use its "sofia" variant, which puts Bulgarian
audio first; Zamunda comes through it) and of AlaBala and Internet Archive
through Prowlarr, searched by the English and the Bulgarian title (TMDB in
bg-BG) plus SxxEyy. The pick: 1080p first, then 2160p, 720p, 480p, the largest
file up to 6 GB, and for emo a Bulgarian-audio file first; among torrents
that fit alike, one with 5+ seeders first (AIOStreams shows them as 👥 <n>).
A row counts when its file name carries the English, the Bulgarian or the
Bulgarian-in-Latin-letters name; a torrent reported with 0 seeders never does.
A Prowlarr episode must carry SxxEyy: an AlaBala season pack would owe
seeding for every episode.

Copies. A Real-Debrid cached row (a link, no info hash) is a ready copy at
once. A public torrent becomes two copies of the release at the same time:
one on Real-Debrid (addMagnet, selectFiles) and one on our server
(qBittorrent, category stremio, ratio limit 1, sequential download with first
and last pieces first). When Real-Debrid refuses it (HTTP 451), fails, or makes
no progress for 2 hours, only its copy ends. A Prowlarr source's torrent goes
to our server only, with its .torrent (the database keeps Prowlarr's URL
without the API key): AlaBala must seed, and Internet Archive's torrents need
the trackers and web seed inside the file. A save with no copy is tried again
every 6 hours for 14 days, then shows "No copy found" and "Try again".

AlaBala, a private Bulgarian tracker. Its rule 4.2: a torrent downloaded past
10% is seeded 72 hours within a week, or to ratio 1, and three misses take
away the account's downloads. So an AlaBala copy never reaches Real-Debrid or
the streaming server, stops at ratio 1 or 72 hours, and is not deleted by any
rule below before one of the two is reached; a removal that has to wait is
done by a later cycle.

Follow. Cinemeta gives a season's episodes and air dates; an episode waits
until it airs, and its 14 days start on its air date. Cinemeta does not list
every season (it has no season 6 of Undercover), so a Follow also looks for
the next episode number after the last one found, and stops when 14 days pass
without it.

Watched and cleanup. An account has watched a copy when a request through its
/a/<account>/ URL delivered bytes past 90% of the file. Requests that start in
the last 2% do not count: players read the index at the end of a file when
they open it. A server copy goes once its release is ready on Real-Debrid and
nobody has played it for 10 minutes (its savers move to the Real-Debrid copy;
"playing" is kept in memory), 7 days after every saver watched it, when its
last saver removes it, or when server copies pass 300 GB (copies that every
saver watched first, then the oldest). Real-Debrid copies are never deleted,
and torrents in other qBittorrent categories are never touched.

State is one SQLite file on a block volume (never NFS). Standard library only.
Tests: cd files && python3 -m unittest test_saves
"""
import collections
import datetime
import json
import math
import os
import re
import sqlite3
import threading
import time
import traceback
import unicodedata
from concurrent.futures import ThreadPoolExecutor
import urllib.error
import urllib.parse
import urllib.request
from base64 import b64encode
from dataclasses import dataclass
from typing import Callable, Protocol

DAY = 86400.0
RETRY_EVERY = 6 * 3600.0
ADVANCE_EVERY = 300.0
META_EVERY = 6 * 3600  # metadata (episode lists, air dates) is asked at most this often
GIVE_UP_AFTER = 14 * DAY
RD_STALL = 2 * 3600.0
SERVER_STALL = 6 * 3600.0  # a server copy without new bytes this long is dropped for another release
# qBittorrent states in which it is not fetching a torrent (queued behind other
# apps' downloads, stopped by hand, checking): the stall clock does not run,
# for at most GIVE_UP_AFTER from the copy's creation.
# "error" and "missingFiles": a local fault (a full disk, NFS) stopped it, not a dead swarm.
QB_WAITING = {"queuedDL", "pausedDL", "stoppedDL", "checkingDL", "checkingResumeData", "moving", "allocating",
              "error", "missingFiles"}
KEEP_AFTER_WATCHED = 7 * DAY
SERVER_CAP = 300_000_000_000
WATCHED_AT = 0.9
INDEX_READ = 0.98
# A Follow tapped again this soon still plays the "season" clip, so a player
# reading the clip in several requests never gets the video halfway through.
FRESH = 120.0
TAP_WAIT = 20.0      # a tap waits this long for a copy that can play, then plays the "Saving" clip
TAP_POLL = 1.0
STREAM_STARTED_FOR = 3600.0  # a torrent started on the streaming server counts as started this long
# A save that just answered with the "Saving" clip answers with it at once, without
# waiting or searching, until this long after its last request: a player reads the
# 6-second clip in several requests at once, and one of them must never get the
# video instead. A tap after the clip has played is past it.
CLIP_HOLD = 3.0
PLAYING_FOR = 600.0  # a server copy that sent bytes this recently is being watched
PIECES_TTL = 2.0     # qBittorrent's piece states are asked at most this often per torrent
LIVE_TTL = 15.0      # a copy's live state for the status row is asked at most this often
LIVE_TIMEOUT = 3.0   # seconds the status row waits for a service; Stremio gives up on a slow addon
QB_ETA_UNKNOWN = 8640000  # qBittorrent's eta when it cannot tell
# A piece qBittorrent calls done may not be on the NFS server yet: qBittorrent's
# node writes dirty pages back after up to dirty_expire (30 s) plus one flusher
# interval (dirty_writeback, 30 s), and this pod's NFS client keeps cached pages
# up to actimeo (5 s). A piece is read only this long after it was first seen done.
PIECE_SETTLE = 70.0
WELL_SEEDED = 5
RD_LINK_TTL = 3 * 3600.0
MAX_BYTES = 6_000_000_000
PREFERENCE = (1080, 2160, 720, 480)
QB_ROOT = "/downloads/stremio"  # qBittorrent's view of the folder this pod mounts at /media
QB_CATEGORY = "stremio"
# Sources asked through Prowlarr, by indexer definition: (name, copy flags).
# AlaBala (alabala.net) is a private tracker. Its rule 4.2: every torrent
# downloaded past 10% is seeded 72 hours within a week, or to ratio 1; three
# misses take away the account's downloads. So its torrents go to qBittorrent
# only (Real-Debrid and the streaming server never seed) and stay until then.
# Internet Archive torrents need the tracker list and web seed inside the
# .torrent, which only qBittorrent takes. Both play from qBittorrent's file in
# download order ("inorder"). Zamunda is not asked: it comes through AIOStreams.
PROWLARR_SOURCES = {
    "alabala-api": ("AlaBala", "private inorder"),
    "internetarchive": ("Internet Archive", "inorder"),
}
PRIVATE_SEED_MINUTES = 72 * 60
AIO_PUBLIC_HOSTS = ("aiostreams-direct.viktorbarzin.me", "aiostreams.viktorbarzin.me")
POSTER = "https://images.metahub.space/poster/medium/{}/img"

VIDEO_EXT = (".mkv", ".mp4", ".avi", ".m4v")
EPISODE = re.compile(r"(?i)\bs(\d{1,2})[ ._-]?e(\d{1,3})\b")
IMDB = re.compile(r"^tt\d+$")
STREAM_ID = re.compile(r"^(tt\d+)(?::(\d+):(\d+))?$")
RES = re.compile(r"(?i)(2160|1080|720|480)p")
HASH = re.compile(r"^[0-9a-f]{40}$")
AUDIO = re.compile(r"🌎([^📝\n]*)")
SEEDERS = re.compile(r"👥\s*(\d+)")
CLIPS = ("saved", "saving", "no_copy", "removed", "season")

LABELS = {
    "en": {
        "addon": "Our server",
        "save_addon": "Our server: save",
        "description": "Save films and episodes to watch later. Also plays files on our server.",
        "catalog": "Saved",
        "save_episode": "Save this episode",
        "save_film": "Save this film",
        "save_season": "Save the season from here",
        "saving": "Saving",
        "playing_saving": "Plays now, still saving",
        "waiting": "Saving when it comes out",
        "saved": "Saved",
        "no_copy": "No copy found",
        "try_again": "Try again",
        "remove": "Remove save",
    },
    "bg": {
        "addon": "Нашият сървър",
        "save_addon": "Нашият сървър: запази",
        "description": "Запази за по-късно филми и епизоди. Пуска и файлове от нашия сървър.",
        "catalog": "Запазени",
        "save_episode": "Запази този епизод",
        "save_film": "Запази този филм",
        "save_season": "Запази сезона оттук",
        "saving": "Запазва се",
        "playing_saving": "Гледай, докато се запазва",
        "waiting": "Запазва се, когато излезе",
        "saved": "Запазено",
        "no_copy": "Няма намерено копие",
        "try_again": "Опитай пак",
        "remove": "Премахни",
    },
}

SCHEMA = """
CREATE TABLE IF NOT EXISTS saves (
  account TEXT NOT NULL,
  video_id TEXT NOT NULL,
  kind TEXT NOT NULL,
  follow INTEGER NOT NULL DEFAULT 0,  -- 1: made by a Follow
  probe INTEGER NOT NULL DEFAULT 0,   -- 1: a Follow looking for an episode Cinemeta does not list
  title TEXT,
  state TEXT NOT NULL DEFAULT 'wanted',  -- wanted | gave_up | removed
  created_at REAL NOT NULL,
  air_date REAL,
  window_start REAL,
  last_try REAL,
  PRIMARY KEY (account, video_id)
);
CREATE TABLE IF NOT EXISTS follows (
  account TEXT NOT NULL,
  imdb TEXT NOT NULL,
  season INTEGER NOT NULL,
  from_episode INTEGER NOT NULL,
  created_at REAL NOT NULL,
  ended INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (account, imdb, season)
);
CREATE TABLE IF NOT EXISTS copies (
  id INTEGER PRIMARY KEY,
  video_id TEXT NOT NULL,
  place TEXT NOT NULL,       -- rd | server
  status TEXT NOT NULL,      -- rd: adding | ready | deleted; server: downloading | ready | deleted | dead (stalled: its release is not picked again)
  pref TEXT NOT NULL,        -- the audio preference it was picked for: original | Bulgarian
  release TEXT NOT NULL,     -- the release's file name
  release_key TEXT NOT NULL, -- info hash, or link:<name>:<size> for a cached row
  infohash TEXT,
  magnet TEXT,
  torrent TEXT,              -- a Prowlarr source's .torrent: Prowlarr's download URL without its API key
  link TEXT,                 -- AIOStreams link of a cached row
  rd_id TEXT,
  path TEXT,                 -- server: path under /media/<imdb>; rd: the torrent's file link
  size INTEGER NOT NULL DEFAULT 0,
  progress REAL NOT NULL DEFAULT 0,
  flags TEXT NOT NULL DEFAULT '', -- words: private (seeds 72 h or ratio 1), inorder (plays from qBittorrent's file), share, delete
  file_idx INTEGER,          -- server: the video's index in the torrent (qBittorrent's file index)
  stream_idx INTEGER,        -- the video's index in the torrent's own file list, which the streaming server uses
  seeders INTEGER,           -- seeders when picked
  audio TEXT NOT NULL DEFAULT '', -- audio languages of the row it was picked from, "|"-joined; '' unknown
  created_at REAL NOT NULL,
  progress_at REAL NOT NULL,
  ready_at REAL
);
CREATE TABLE IF NOT EXISTS savers (
  copy_id INTEGER NOT NULL,
  account TEXT NOT NULL,
  at REAL NOT NULL,
  PRIMARY KEY (copy_id, account)
);
CREATE TABLE IF NOT EXISTS watched (
  copy_id INTEGER NOT NULL,
  account TEXT NOT NULL,
  at REAL NOT NULL,
  PRIMARY KEY (copy_id, account)
);
CREATE TABLE IF NOT EXISTS seeds (
  seed TEXT PRIMARY KEY,
  at REAL NOT NULL
);
"""


class Stop(Exception):
    """Real-Debrid answered 401, 403 or 429: stop this cycle, as the call budget says."""


class Refused(Exception):
    """Real-Debrid will not hold this release (HTTP 451, infringing_file)."""


class ServiceError(Exception):
    """Any other failed answer from Real-Debrid, qBittorrent or AIOStreams."""


class Fetch(Protocol):
    def __call__(
        self, method: str, url: str, form: dict[str, str] | None = None,
        headers: dict[str, str] | None = None, timeout: float = 60,
    ) -> tuple[int, bytes]: ...


class Headers(Protocol):
    def get(self, name: str, default: None = None) -> str | None: ...


class Upstream(Protocol):
    status: int
    headers: Headers

    def read(self, n: int = -1) -> bytes: ...
    def close(self) -> None: ...


Opener = Callable[[str, "str | None"], Upstream]


@dataclass(frozen=True)
class Account:
    name: str
    lang: str          # en | bg: the labels and clips
    prefer: str        # original | Bulgarian: the audio the pick puts first
    variant: str | None  # the AIOStreams variant of Viktor's config
    public_url: str    # the host this account's rows point at


@dataclass(frozen=True)
class Config:
    db_path: str
    root: str
    clips_dir: str
    accounts: dict[str, Account]
    aio_base: str
    aio_uuid: str
    aio_password: str
    rd_key: str
    qb_base: str
    cinemeta_base: str
    token: str = ""
    seed_follows: tuple[str, ...] = ()
    cap_bytes: int = SERVER_CAP
    # The AIOStreams variant that returns torrent rows (Viktor's main config
    # has none since 2026-11-24); asked on top of each account's own variant.
    torrent_variant: str | None = None
    # Prowlarr, for AlaBala; empty: AlaBala is not asked.
    prowlarr_base: str = ""
    prowlarr_key: str = ""
    # The same metadata addon in Bulgarian: AlaBala names Bulgarian titles in Cyrillic.
    bg_meta_base: str = ""
    # The Stremio streaming server, for a public torrent's file index when its
    # row has no fileIdx; empty: such a copy plays once it is finished.
    stremio_base: str = ""


def http_fetch(method: str, url: str, form: dict[str, str] | None = None,
               headers: dict[str, str] | None = None, timeout: float = 60) -> tuple[int, bytes]:
    data = urllib.parse.urlencode(form).encode() if form is not None else None
    request = urllib.request.Request(url, data=data, method=method, headers={"User-Agent": "stremio-library", **(headers or {})})
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return response.status, response.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def http_open(url: str, rng: str | None) -> Upstream:
    """The upstream video for the proxy; Range passes through, redirects are followed."""
    headers = {"User-Agent": "stremio-library"}
    if rng:
        headers["Range"] = rng
    try:
        return urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=30)
    except urllib.error.HTTPError as e:
        return e


# ---------------------------------------------------------------------------
# Files and picking (picking copied from stacks/servarr/aiostreams/files/download_row.py)


def episode_of(name: str) -> tuple[int, int] | None:
    m = EPISODE.search(name)
    return (int(m.group(1)), int(m.group(2))) if m else None


def videos(root: str, imdb: str) -> list[str]:
    """Finished video files under root/imdb, as paths relative to that folder.
    qBittorrent names an unfinished file "<name>.!qB", so it is never listed."""
    if not IMDB.match(imdb):
        return []
    base = os.path.join(root, imdb)
    found = []
    for folder, dirs, files in os.walk(base):
        dirs[:] = [d for d in dirs if not d.startswith(".")]
        for f in files:
            if f.lower().endswith(VIDEO_EXT) and not f.startswith("."):
                found.append(os.path.relpath(os.path.join(folder, f), base))
    return sorted(found)


def parse_video_id(vid: str) -> tuple[str, int, int] | tuple[str, None, None] | None:
    m = STREAM_ID.match(vid)
    if not m:
        return None
    if m.group(2) is None:
        return m.group(1), None, None
    return m.group(1), int(m.group(2)), int(m.group(3))


def parse_time(text: str | None) -> float | None:
    if not text:
        return None
    try:
        return datetime.datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def resolution_of(stream: dict) -> int | None:
    hints = stream.get("behaviorHints") or {}
    for text in (hints.get("bingeGroup"), stream.get("name"), hints.get("filename")):
        m = RES.search(text or "")
        if m:
            return int(m.group(1))
    return None


def size_of(stream: dict) -> int:
    return int((stream.get("behaviorHints") or {}).get("videoSize") or 0)


def filename_of(stream: dict) -> str:
    return (stream.get("behaviorHints") or {}).get("filename") or ""


def seeders_of(stream: dict) -> int | None:
    """Prowlarr rows carry seeders; AIOStreams' P2P rows show them as 👥 <n>. Unknown: None."""
    if stream.get("seeders") is not None:
        return int(stream["seeders"])
    m = SEEDERS.search(stream.get("description") or "")
    return int(m.group(1)) if m else None


def audio_languages(stream: dict) -> list[str]:
    m = AUDIO.search(stream.get("description") or "")
    return [x.strip() for x in m.group(1).split("|") if x.strip()] if m else []


# Language names on emo's Stream rows, as in the AIOStreams variant bg-rows; rarer ones stay in English.
BG_LANGUAGES = {
    "English": "Английски", "Russian": "Руски", "French": "Френски", "German": "Немски", "Spanish": "Испански",
    "Italian": "Италиански", "Japanese": "Японски", "Korean": "Корейски", "Hindi": "Хинди", "Turkish": "Турски",
}


def quality_label(res: int | None) -> str:
    if res == 2160:
        return "4K"
    return f"{res}p" if res and res >= 720 else "SD"


def size_text(size: int) -> str:
    """Three significant figures, as AIOStreams' sbytes: 23.4 GB, 1.49 GB, 700 MB."""
    if size >= 1e9:
        return f"{size / 1e9:.3g} GB"
    return f"{size / 1e6:.3g} MB"


def number_text(x: float) -> str:
    return f"{x:.1f}" if 0 < x < 10 else f"{x:.0f}"


def rate_text(per_second: float) -> str:
    """5.2 MB/s, 40 MB/s, 310 KB/s."""
    if per_second >= 0.9995e6:  # 999.6 KB/s would print as 1000 KB/s
        return f"{number_text(per_second / 1e6)} MB/s"
    return f"{number_text(per_second / 1e3)} KB/s"


def part_text(done: int, total: int) -> str:
    """1.6 of 4.9 GB, 120 of 700 MB."""
    if total >= 1e9:
        return f"{done / 1e9:.1f} of {total / 1e9:.1f} GB"
    return f"{done / 1e6:.0f} of {total / 1e6:.0f} MB"


def wait_text(seconds: float, lang: str) -> str:
    """~11 min, ~1 h 5 min (Bulgarian: ~11 мин, ~1 ч 5 мин)."""
    h_unit, m_unit = ("ч", "мин") if lang == "bg" else ("h", "min")
    minutes = max(1, math.ceil(seconds / 60))
    if minutes < 60:
        return f"~{minutes} {m_unit}"
    h, m = divmod(minutes, 60)
    return f"~{h} {h_unit}" + (f" {m} {m_unit}" if m else "")


def source_of(copy: dict) -> str:
    """Where a copy came from, for the status row."""
    flags = (copy.get("flags") or "").split()
    if "private" in flags:
        return "AlaBala"
    if "inorder" in flags:
        return "Internet Archive"
    if copy.get("infohash"):
        return "torrent"
    return "Real-Debrid cached" if copy.get("link") else ""


def short_detail(copy: dict, state: str) -> str:
    """emo's two short lines: language · size, then the coloured state."""
    langs = [x for x in (copy["audio"] or "").split("|") if x]
    if "Bulgarian" in langs:
        lang = "🇧🇬 БГ аудио"
    elif langs:
        lang = BG_LANGUAGES.get(langs[0], langs[0])
    else:
        lang = "❔ Неизвестен език"
    first = " · ".join(x for x in (lang, size_text(copy["size"]) if copy["size"] else "") if x)
    return f"{first}\n{state}"


def words(text: str) -> list[str]:
    """Lower-case words with accents dropped, in any script (Cyrillic titles too)."""
    text = "".join(c for c in unicodedata.normalize("NFKD", text) if not unicodedata.combining(c)).lower()
    return re.findall(r"[^\W_]+", text)


def title_matches(title: str, filename: str) -> bool:
    """The title's words appear in a row in the file name: mislabeled torrents
    carry another film's file. No file name: keep it."""
    want, have = words(title), words(filename)
    if not want or not have:
        return True
    n = len(want)
    return any(have[i : i + n] == want for i in range(len(have) - n + 1))


# Bulgarian streamlined transliteration (official since 2009), lower case.
BG_LATIN = dict(zip(
    "абвгдежзийклмнопрстуфхцчшщъьюя",
    "a b v g d e zh z i y k l m n o p r s t u f h ts ch sh sht a y yu ya".split(),
))


def latin(text: str) -> str:
    """Bulgarian text in Latin letters, by the streamlined system: Иван и Александра -> Ivan i Aleksandra."""
    out = []
    for c in text:
        t = BG_LATIN.get(c.lower())
        out.append(c if t is None else t.capitalize() if c.isupper() else t)
    return "".join(out)


def title_names(title: str | None, bg: str | None) -> list[str]:
    """The names a release of a title may carry: English, Bulgarian (or original), and the Bulgarian in Latin letters."""
    return list(dict.fromkeys(n for n in (title, bg, latin(bg) if bg else None) if n))


def candidates(streams: list[dict], names: list[str], vid: str, strict: bool = False,
               dropped: collections.Counter | None = None) -> list[dict]:
    """Rows a copy can come from: P2P rows (an info hash) and Real-Debrid cached
    rows (a link, no ⏳), of known size, not reported dead (0 seeders), named
    after one of the title's names and, for an episode, after that episode.
    strict: the file name must carry SxxEyy. dropped, when given, counts the
    rows seen ("seen") and why each left out one was."""
    parsed = parse_video_id(vid)
    want_ep = (parsed[1], parsed[2]) if parsed and parsed[1] is not None else None
    names = [n for n in names if n]
    why = dropped if dropped is not None else collections.Counter()
    why["seen"] += len(streams)
    out = []
    for s in streams:
        if size_of(s) <= 0:
            why["size"] += 1
            continue
        infohash = (s.get("infoHash") or "").lower()
        if infohash:
            if not HASH.match(infohash):
                why["no hash or link"] += 1
                continue
            if seeders_of(s) == 0:
                why["0 seeders"] += 1
                continue
        elif not s.get("url") or "⏳" in (s.get("name") or ""):
            why["no hash or link"] += 1
            continue
        name = filename_of(s)
        if names and not any(title_matches(n, name) for n in names):
            why["title"] += 1
            continue
        if want_ep:
            ep = episode_of(name)
            if ep != want_ep and (ep is not None or strict):
                why["episode"] += 1
                continue
        out.append(s)
    return out


def why_nothing(dropped: collections.Counter) -> str:
    """'N rows; dropped: title X, size Y, ...', naming only the rules that dropped any."""
    parts = [f"{k} {dropped[k]}" for k in ("title", "size", "episode", "0 seeders", "no hash or link", "its copy went dead") if dropped[k]]
    n = dropped["seen"]
    return f"{n} row{'' if n == 1 else 's'}" + (f"; dropped: {', '.join(parts)}" if parts else "")


def rank(stream: dict) -> tuple[bool, int]:
    """Among rows that fit equally: a torrent with 5+ seeders before one with
    fewer (it downloads to our server), then the larger file. A Real-Debrid
    cached row has no seeders to count; an unknown count is not well seeded."""
    torrent = bool(stream.get("infoHash"))
    return (not torrent or (seeders_of(stream) or 0) >= WELL_SEEDED, size_of(stream))


def choose(streams: list[dict], prefer: str) -> dict | None:
    """1080p first, then 2160p, 720p, 480p: the largest file up to 6 GB, a
    torrent with 5+ seeders first; the smallest file when none fits. prefer
    "Bulgarian" picks among the Bulgarian-audio files when there are any."""
    pool = streams
    if prefer == "Bulgarian":
        pool = [s for s in streams if "Bulgarian" in audio_languages(s)] or streams
    for res in PREFERENCE:
        fitting = [s for s in pool if resolution_of(s) == res and size_of(s) <= MAX_BYTES]
        if fitting:
            return max(fitting, key=rank)
    fitting = [s for s in pool if size_of(s) <= MAX_BYTES]
    if fitting:
        return max(fitting, key=rank)
    return min(pool, key=size_of, default=None)


def in_order(copy: dict) -> bool:
    """A Prowlarr source's copy plays from qBittorrent's file, never through the
    streaming server. Decided by the source too, not the flag alone: AlaBala
    copies made before 2026-12-29 carry "private" without "inorder"."""
    words = (copy.get("flags") or "").split()
    return bool(copy.get("torrent")) or "private" in words or "inorder" in words


def release_key(stream: dict) -> str:
    infohash = (stream.get("infoHash") or "").lower()
    return infohash if infohash else f"link:{filename_of(stream)}:{size_of(stream)}"


def magnet_of(stream: dict) -> str:
    infohash = stream["infoHash"].lower()
    parts = [f"magnet:?xt=urn:btih:{infohash}", "dn=" + urllib.parse.quote(filename_of(stream) or infohash)]
    for source in stream.get("sources") or []:
        if source.startswith("tracker:"):
            parts.append("tr=" + urllib.parse.quote(source[len("tracker:"):], safe=""))
    return "&".join(parts)


def target_file(files: list[dict], release: str, vid: str, name_key: str, size_key: str) -> dict | None:
    """The file of a torrent that holds the copy: the release's file name, else
    the episode's SxxEyy, else (a film) the largest video file."""
    vids = [f for f in files if str(f.get(name_key, "")).lower().endswith(VIDEO_EXT)]
    for f in vids:
        if os.path.basename(str(f[name_key])) == release:
            return f
    parsed = parse_video_id(vid)
    if parsed and parsed[1] is not None:
        vids = [f for f in vids if episode_of(os.path.basename(str(f[name_key]))) == (parsed[1], parsed[2])]
    return max(vids, key=lambda f: int(f.get(size_key) or 0), default=None)


def manifest(account: Account) -> dict:
    labels = LABELS[account.lang]
    return {
        "id": "me.viktorbarzin.library",
        "version": "1.2.0",  # 1.2.0: the subtitles resource (Stremio offers Upgrade on a new version)
        "name": labels["addon"],
        "description": labels["description"],
        "resources": ["catalog", "stream"],
        "types": ["movie", "series"],
        "idPrefixes": ["tt"],
        # One catalog, filed under "movie", holding films and shows alike (each
        # item keeps its own type): two catalogs would show an empty row.
        "catalogs": [{"type": "movie", "id": "saved", "name": labels["catalog"]}],
    }


def save_manifest(account: Account) -> dict:
    """The second addon, installed last on the account: its rows are the Save,
    Follow, Try again and Remove rows, so they come after every playable row
    (Stremio lists rows addon by addon, in the account's addon order)."""
    return {
        "id": "me.viktorbarzin.library.save",
        "version": "1.0.0",
        "name": LABELS[account.lang]["save_addon"],
        "description": LABELS[account.lang]["description"],
        "resources": ["stream"],
        "types": ["movie", "series"],
        "idPrefixes": ["tt"],
        "catalogs": [],
    }


# ---------------------------------------------------------------------------
# Services


class AioStreams:
    def __init__(self, base: str, uuid: str, password: str, fetch: Fetch):
        self.base, self.uuid, self.password, self.fetch = base.rstrip("/"), uuid, password, fetch
        self._encrypted: str | None = None

    def _encrypted_password(self, refresh: bool) -> str:
        if refresh or self._encrypted is None:
            auth = b64encode(f"{self.uuid}:{self.password}".encode()).decode()
            status, body = self.fetch("GET", f"{self.base}/api/v1/user", headers={"Authorization": f"Basic {auth}"}, timeout=30)
            if status != 200:
                raise ServiceError(f"AIOStreams user answered {status}")
            self._encrypted = json.loads(body)["data"]["encryptedPassword"]
        return self._encrypted

    def streams(self, kind: str, vid: str, variant: str | None) -> list[dict]:
        for refresh in (False, True):
            enc = urllib.parse.quote(self._encrypted_password(refresh), safe="")
            v = f"/v/{variant}" if variant else ""
            url = f"{self.base}/stremio/{self.uuid}/{enc}{v}/stream/{kind}/{urllib.parse.quote(vid, safe=':')}.json"
            status, body = self.fetch("GET", url, timeout=90)
            if status in (401, 403) and not refresh:
                continue
            if status != 200:
                raise ServiceError(f"AIOStreams streams answered {status}")
            return json.loads(body).get("streams") or []
        return []


class RealDebrid:
    BASE = "https://api.real-debrid.com/rest/1.0"

    def __init__(self, key: str, fetch: Fetch):
        self.key, self.fetch = key, fetch
        self.lock = threading.Lock()  # one request at a time

    def call(self, method: str, path: str, form: dict[str, str] | None = None,
             timeout: float = 60, wait: bool = True) -> dict:
        data = self.request(method, path, form, timeout, wait)
        return data if isinstance(data, dict) else {}

    def downloads(self) -> list[dict]:
        """Links unrestricted under this account, newest first (AIOStreams' plays too)."""
        data = self.request("GET", "/downloads?limit=100")
        return [d for d in data if isinstance(d, dict)] if isinstance(data, list) else []

    def request(self, method: str, path: str, form: dict[str, str] | None = None,
                timeout: float = 60, wait: bool = True) -> dict | list:
        """wait=False raises ServiceError at once when another request holds the lock."""
        endpoint = re.sub(r"/[A-Z0-9]{6,}$", "/<id>", path.split("?")[0])
        if not self.key:
            raise Stop("no Real-Debrid key")
        if not self.lock.acquire(blocking=wait):
            raise ServiceError(f"Real-Debrid {method} {endpoint}: busy with another request")
        try:
            status, body = self.fetch(method, self.BASE + path, form=form, headers={"Authorization": f"Bearer {self.key}"}, timeout=timeout)
        finally:
            self.lock.release()
        if status in (401, 403, 429):
            raise Stop(f"Real-Debrid {method} {endpoint} answered {status}")
        try:
            data = json.loads(body) if body else {}
        except ValueError:
            data = {}
        error = data.get("error") if isinstance(data, dict) else None
        if status == 451 or error == "infringing_file":
            raise Refused(f"Real-Debrid {method} {endpoint}: infringing_file")
        if status >= 400:
            raise ServiceError(f"Real-Debrid {method} {endpoint} answered {status} {error}")
        return data if isinstance(data, (dict, list)) else {}

    def add_magnet(self, magnet: str) -> str:
        return str(self.call("POST", "/torrents/addMagnet", {"magnet": magnet})["id"])

    def select(self, rd_id: str, ids: list[int]) -> None:
        self.call("POST", f"/torrents/selectFiles/{rd_id}", {"files": ",".join(str(i) for i in ids) or "all"})

    def info(self, rd_id: str, timeout: float = 60, wait: bool = True) -> dict:
        return self.call("GET", f"/torrents/info/{rd_id}", timeout=timeout, wait=wait)

    def delete(self, rd_id: str) -> None:
        self.call("DELETE", f"/torrents/delete/{rd_id}")

    def unrestrict(self, link: str) -> str:
        return str(self.call("POST", "/unrestrict/link", {"link": link})["download"])


class QBittorrent:
    """qBittorrent's Web API. It needs no login from pod IPs (AuthSubnetWhitelist 10.0.0.0/8)."""

    def __init__(self, base: str, fetch: Fetch):
        self.base, self.fetch = base.rstrip("/"), fetch

    def _get(self, path: str, params: dict[str, str], timeout: float = 30) -> list | dict:
        status, body = self.fetch("GET", f"{self.base}/{path}?{urllib.parse.urlencode(params)}", timeout=timeout)
        if status != 200:
            raise ServiceError(f"qBittorrent {path} answered {status}")
        return json.loads(body)

    def _post(self, path: str, form: dict[str, str], ok: tuple[int, ...] = (200, 409)) -> tuple[int, bytes]:
        status, body = self.fetch("POST", f"{self.base}/{path}", form=form, timeout=30)
        if status not in ok:
            raise ServiceError(f"qBittorrent {path} answered {status}")
        return status, body

    def add(self, source: str, imdb: str) -> None:
        """source: a magnet, or a .torrent URL qBittorrent fetches itself."""
        # qBittorrent creates the folder itself; one we created as root would break it.
        # qBittorrent 5.2+ answers 202 while it still fetches a .torrent URL (a Prowlarr source's).
        status, body = self._post("torrents/add", {"urls": source, "category": QB_CATEGORY, "savepath": f"{QB_ROOT}/{imdb}"},
                                  ok=(200, 202, 409))
        if status == 200 and body.strip() == b"Fails.":
            raise ServiceError("qBittorrent refused the torrent")

    def listing(self, timeout: float = 30) -> list[dict]:
        rows = self._get("torrents/info", {"category": QB_CATEGORY}, timeout)
        return rows if isinstance(rows, list) else []

    def find(self, infohash: str, timeout: float = 30) -> dict | None:
        """qBittorrent 5 keys a hybrid (v1+v2) torrent by its v2 hash, so a miss
        by hash falls back to the category listing's infohash_v1."""
        rows = self._get("torrents/info", {"hashes": infohash}, timeout)
        if isinstance(rows, list) and rows:
            return rows[0]
        for t in self.listing(timeout):
            if infohash in (t.get("hash"), t.get("infohash_v1")):
                return t
        return None

    def files(self, qid: str, timeout: float = 30) -> list[dict]:
        rows = self._get("torrents/files", {"hash": qid}, timeout)
        return rows if isinstance(rows, list) else []

    def share_limits(self, qid: str, private: bool = False) -> None:
        """Seed to ratio 1; a private tracker's torrent to ratio 1 or 72 hours,
        whichever comes first (qBittorrent stops at the first limit reached)."""
        # qBittorrent 5.x (WebAPI 2.16) answers 400 without shareLimitAction and
        # shareLimitsMode (seen 2026-11-24).
        self._post("torrents/setShareLimits", {
            "hashes": qid, "ratioLimit": "1",
            "seedingTimeLimit": str(PRIVATE_SEED_MINUTES) if private else "-2", "inactiveSeedingTimeLimit": "-2",
            "shareLimitAction": "Stop", "shareLimitsMode": "Custom",
        })

    def in_order(self, torrent: dict) -> None:
        """Sequential download and first and last pieces first, so a copy plays
        while it downloads. The WebAPI only toggles them: send a toggle only
        while the setting is off (torrents/info's seq_dl and f_l_piece_prio)."""
        if not torrent.get("seq_dl"):
            self._post("torrents/toggleSequentialDownload", {"hashes": str(torrent["hash"])})
        if not torrent.get("f_l_piece_prio"):
            self._post("torrents/toggleFirstLastPiecePrio", {"hashes": str(torrent["hash"])})

    def ends_first_again(self, qid: str) -> None:
        """qBittorrent drops the first and last pieces' boost when file priorities
        change, while f_l_piece_prio still reads true: switch it off and on again.
        Call it only after in_order, which leaves the setting on."""
        for _ in range(2):
            self._post("torrents/toggleFirstLastPiecePrio", {"hashes": qid})

    def piece_size(self, qid: str, timeout: float = 30) -> int:
        props = self._get("torrents/properties", {"hash": qid}, timeout)
        return int(props.get("piece_size") or 0) if isinstance(props, dict) else 0

    def piece_states(self, qid: str, timeout: float = 30) -> list[int]:
        """Per piece: 0 missing, 1 downloading, 2 done."""
        rows = self._get("torrents/pieceStates", {"hash": qid}, timeout)
        return [int(x) for x in rows] if isinstance(rows, list) else []

    def priority(self, qid: str, ids: list[int], priority: int) -> None:
        self._post("torrents/filePrio", {"hash": qid, "id": "|".join(str(i) for i in ids), "priority": str(priority)})

    def delete(self, qid: str) -> None:
        # The pod mounts the files read-only; qBittorrent deletes them.
        self._post("torrents/delete", {"hashes": qid, "deleteFiles": "true"})


# ---------------------------------------------------------------------------
# The saves


def seeded_enough(torrent: dict) -> bool:
    """A private tracker's torrent has met its seeding rule: ratio 1 or 72 hours."""
    return float(torrent.get("ratio") or 0) >= 1 or int(torrent.get("seeding_time") or 0) >= PRIVATE_SEED_MINUTES * 60


def holding_torrent(torrents: list[dict], full: str) -> dict | None:
    """The torrent whose content is the file at qBittorrent path full, or its folder.
    A torrent still fetching its metadata has content_path "": it holds no file yet."""
    return next(
        (t for t in torrents
         if t.get("content_path") and (full == t["content_path"] or full.startswith(str(t["content_path"]) + "/"))),
        None,
    )


class Prowlarr:
    """Prowlarr's API, for the sources in PROWLARR_SOURCES. A result's download
    URL carries Prowlarr's API key: the database keeps it without (bare_url),
    and qBittorrent gets it back (keyed_url)."""

    def __init__(self, base: str, key: str, fetch: Fetch):
        self.base, self.key, self.fetch = base.rstrip("/"), key, fetch
        self._indexers: dict[str, int] | None = None

    def _get(self, path: str, params: dict[str, str]) -> list:
        url = f"{self.base}/api/v1/{path}" + (f"?{urllib.parse.urlencode(params)}" if params else "")
        status, body = self.fetch("GET", url, headers={"X-Api-Key": self.key}, timeout=120)
        if status != 200:
            raise ServiceError(f"Prowlarr {path} answered {status}")
        rows = json.loads(body)
        return rows if isinstance(rows, list) else []

    def indexers(self) -> dict[str, int]:
        """Enabled indexers of PROWLARR_SOURCES: definition -> Prowlarr id."""
        if self._indexers is None:
            self._indexers = {str(i["definitionName"]): int(i["id"]) for i in self._get("indexer", {})
                              if i.get("definitionName") in PROWLARR_SOURCES and i.get("enable")}
        return self._indexers

    def search(self, definition: str, query: str) -> list[dict]:
        """One source's results for a query, as stream rows like AIOStreams' P2P
        ones, with seeders, the bare .torrent URL and the copy's flags."""
        indexer = self.indexers().get(definition)
        if indexer is None:
            return []
        source, flags = PROWLARR_SOURCES[definition]
        rows = []
        for r in self._get("search", {"query": query, "indexerIds": str(indexer), "type": "search", "limit": "100"}):
            title, infohash, url = str(r.get("title") or ""), str(r.get("infoHash") or "").lower(), r.get("downloadUrl")
            seeders = int(r.get("seeders") or 0)
            # A private torrent without seeders never finishes; Internet Archive
            # web-seeds its own, so a count of 0 says nothing there.
            if not HASH.match(infohash) or not url or ("private" in flags and seeders < 1):
                continue
            bg = title.endswith(" (BG audio)")  # the AlaBala definition's mark for bg_audio
            name = title[: -len(" (BG audio)")] if bg else title
            rows.append({
                # 0 left here is Internet Archive's, which says nothing: unknown, not dead.
                "name": source, "infoHash": infohash, "torrent": self.bare_url(url), "seeders": seeders or None, "flags": flags,
                "description": name + ("\n🌎 Bulgarian" if bg else ""),
                "behaviorHints": {"filename": name, "videoSize": int(r.get("size") or 0)},
            })
        return rows

    @staticmethod
    def bare_url(url: str) -> str:
        parts = urllib.parse.urlsplit(url)
        query = [(k, v) for k, v in urllib.parse.parse_qsl(parts.query) if k != "apikey"]
        return urllib.parse.urlunsplit(parts._replace(query=urllib.parse.urlencode(query)))

    def keyed_url(self, url: str) -> str:
        parts = urllib.parse.urlsplit(url)
        query = [("apikey", self.key)] + urllib.parse.parse_qsl(parts.query)
        return urllib.parse.urlunsplit(parts._replace(query=urllib.parse.urlencode(query)))


class Saves:
    def __init__(self, cfg: Config, fetch: Fetch = http_fetch, opener: Opener = http_open,
                 clock: Callable[[], float] = time.time, log: Callable[[str], None] | None = None,
                 wait: Callable[[float], None] = time.sleep):
        self.cfg = cfg
        self._metas: dict[tuple[str, str, str], tuple[float, dict]] = {}
        self.root = cfg.root
        self.token = cfg.token
        self.accounts = cfg.accounts
        self.fetch, self.opener, self.clock, self.wait = fetch, opener, clock, wait
        self._stream_started: dict[str, float] = {}  # info hash -> when the streaming server was told to start it
        self.log = log or (lambda m: print(f"saves: {m}", flush=True))
        self.aio = AioStreams(cfg.aio_base, cfg.aio_uuid, cfg.aio_password, fetch)
        self.rd = RealDebrid(cfg.rd_key, fetch)
        self.qb = QBittorrent(cfg.qb_base, fetch)
        self.prowlarr = Prowlarr(cfg.prowlarr_base, cfg.prowlarr_key, fetch) if cfg.prowlarr_base else None
        self.db = sqlite3.connect(cfg.db_path, check_same_thread=False, isolation_level=None, timeout=30)
        self.db.row_factory = sqlite3.Row
        self.db.executescript(SCHEMA)
        have = {r["name"] for r in self.db.execute("PRAGMA table_info(copies)")}
        for column, decl in (
            ("audio", "TEXT NOT NULL DEFAULT ''"),  # added 2026-12-10
            ("torrent", "TEXT"),                    # added 2026-12-29
            ("file_idx", "INTEGER"),                # added 2026-12-29
            ("seeders", "INTEGER"),                 # added 2026-12-29
            ("stream_idx", "INTEGER"),              # added 2026-12-29
        ):
            if column not in have:
                self.db.execute(f"ALTER TABLE copies ADD COLUMN {column} {decl}")
        self.lock = threading.RLock()
        self.wake = threading.Event()
        self._cycle_due = False
        # Tapped saves the worker serves first: (account, video) -> [deadline, tried].
        self.urgent: dict[tuple[str, str], list] = {}
        self.tap_wake = threading.Event()  # wakes the taps thread
        self._closed = threading.Event()
        # Saves that answered with the "Saving" clip: (account, video) -> last request.
        self._clip_held: dict[tuple[str, str], float] = {}
        self._links: dict[int, tuple[str, float]] = {}
        # In memory only: a restart makes a removal wait one more cycle at most.
        self._played: dict[int, float] = {}
        self._layouts: dict[int, dict] = {}
        self._readded: dict[int, float] = {}  # copy id -> when its torrent was last added again
        # Per torrent: when the piece states were asked, and when each piece was first seen done.
        self._pieces: dict[str, tuple[float, list[float]]] = {}
        # Per copy: when its live state was asked, and the answer (None: the service did not answer).
        self._live: dict[int, tuple[float, dict | None]] = {}
        self._thread: threading.Thread | None = None

    # -- database helpers ---------------------------------------------------

    def q(self, sql: str, args: tuple = ()) -> list[dict]:
        with self.lock:
            return [dict(r) for r in self.db.execute(sql, args).fetchall()]

    def one(self, sql: str, args: tuple = ()) -> dict | None:
        rows = self.q(sql, args)
        return rows[0] if rows else None

    def x(self, sql: str, args: tuple = ()) -> int:
        with self.lock:
            return self.db.execute(sql, args).lastrowid or 0

    def close(self) -> None:
        self._closed.set()  # the worker and taps threads end
        self.wake.set()
        self.tap_wake.set()
        with self.lock:
            self.db.close()

    def save_of(self, account: str, vid: str) -> dict | None:
        return self.one("SELECT * FROM saves WHERE account=? AND video_id=?", (account, vid))

    def copies_of(self, account: str, vid: str) -> list[dict]:
        """The account's live copies of a video, the one to play first: Real-Debrid
        ready, server ready, server downloading, Real-Debrid adding."""
        return self.q(
            "SELECT c.* FROM copies c JOIN savers s ON s.copy_id=c.id "
            "WHERE s.account=? AND c.video_id=? AND c.status NOT IN ('deleted', 'dead') "
            "ORDER BY CASE WHEN c.status='ready' AND c.place='rd' THEN 0 WHEN c.status='ready' THEN 1 "
            "WHEN c.place='server' THEN 2 ELSE 3 END, c.id DESC",
            (account, vid),
        )

    def copy_of(self, account: str, vid: str) -> dict | None:
        copies = self.copies_of(account, vid)
        return copies[0] if copies else None

    def attach_release(self, vid: str, key: str, account: str) -> None:
        """Make the account a saver of every live copy of a release (Real-Debrid and server)."""
        for c in self.q("SELECT id FROM copies WHERE video_id=? AND release_key=? AND status NOT IN ('deleted', 'dead')", (vid, key)):
            self.attach(c["id"], account)

    def savers_of(self, copy_id: int) -> list[str]:
        return [r["account"] for r in self.q("SELECT account FROM savers WHERE copy_id=?", (copy_id,))]

    def watched(self, account: str, copy_id: int) -> bool:
        return self.one("SELECT 1 AS w FROM watched WHERE copy_id=? AND account=?", (copy_id, account)) is not None

    def count_copies(self) -> int:
        row = self.one("SELECT COUNT(*) AS n FROM copies WHERE status NOT IN ('deleted', 'dead')")
        return int(row["n"]) if row else 0

    def attach(self, copy_id: int, account: str) -> None:
        self.x("INSERT OR IGNORE INTO savers (copy_id, account, at) VALUES (?, ?, ?)", (copy_id, account, self.clock()))
        self.x("UPDATE copies SET flags=REPLACE(flags, ' delete', '') WHERE id=?", (copy_id,))  # saved again: keep it

    def put_save(self, account: str, vid: str, now: float, follow: int = 0, probe: int = 0, air: float | None = None) -> None:
        """Record a save, or bring back a removed one."""
        kind = "series" if ":" in vid else "movie"
        start = max(now, air) if air else now
        self.x(
            "INSERT INTO saves (account, video_id, kind, follow, probe, state, created_at, air_date, window_start) "
            "VALUES (?, ?, ?, ?, ?, 'wanted', ?, ?, ?) "
            "ON CONFLICT (account, video_id) DO UPDATE SET state='wanted', created_at=excluded.created_at, "
            "window_start=excluded.window_start, last_try=NULL, probe=excluded.probe, follow=MAX(follow, excluded.follow)",
            (account, vid, kind, follow, probe, now, air, start),
        )

    # -- what a tap does ----------------------------------------------------

    def clip_path(self, account: str, kind: str) -> str:
        return os.path.join(self.cfg.clips_dir, f"{kind}-{self.accounts[account].lang}.mp4")

    def tap(self, account: str, action: str, vid: str) -> tuple:
        """What a tap plays, one of:
        ("clip", kind)
        ("rd", copy)                       a Real-Debrid copy, through the proxy
        ("server", full path, copy id)     a finished file on our server
        ("stream", {"hash", "file_idx", "copy_id", "name"})
                                           a public torrent still downloading: the streaming server plays it
        ("inorder", {"copy_id", "path", "size"})
                                           a Prowlarr source's file still downloading, read in download order
        A save with nothing to play yet is served first by the worker, and the
        tap waits up to 20 s for a copy before it plays the "Saving" clip."""
        now = self.clock()
        if action == "remove":
            self.remove(account, vid)
            return ("clip", "removed")
        if action == "retry":
            self.x(
                "UPDATE saves SET state='wanted', window_start=?, last_try=NULL WHERE account=? AND video_id=? AND state='gave_up'",
                (now, account, vid),
            )
        if action == "follow" and self.start_follow(account, vid, now):
            self.kick()
            return ("clip", "season")
        save = self.save_of(account, vid)
        if save is None or save["state"] == "removed":
            self.put_save(account, vid, now)
        elif action == "follow" and now - save["created_at"] < FRESH:
            return ("clip", "season")
        key = (account, vid)
        with self.lock:
            held = now - self._clip_held.get(key, -CLIP_HOLD) < CLIP_HOLD
            if held:
                self._clip_held[key] = now
        if held:
            return ("clip", "no_copy" if save and save["state"] == "gave_up" else "saving")
        playing = self.play_now(account, vid)
        if playing:
            return playing
        if save is not None and save["state"] == "gave_up":
            return ("clip", "no_copy")
        save = self.save_of(account, vid)
        if not (save and save["air_date"] and now < save["air_date"]):  # nothing can come before it airs
            self.hurry(account, vid)
            deadline = self.clock() + TAP_WAIT
            while self.clock() < deadline:
                self.wait(TAP_POLL)
                playing = self.play_now(account, vid)
                if playing:
                    return playing
            save = self.save_of(account, vid)
        if save and save["state"] == "gave_up":
            return ("clip", "no_copy")
        with self.lock:
            self._clip_held[key] = self.clock()
        return ("clip", "saving")

    def play_now(self, account: str, vid: str, live: bool = False) -> tuple | None:
        """The copy a tap plays at once, in the order of copies_of; None when none can.
        live: the status row asks, so qBittorrent gets LIVE_TIMEOUT, and an in-order
        copy whose torrent live() could not read is skipped without asking again."""
        timeout = LIVE_TIMEOUT if live else 30
        for copy in self.copies_of(account, vid):
            if copy["status"] == "ready":
                if copy["place"] == "server":
                    return ("server", self.full_path(copy), copy["id"])
                return ("rd", copy)
            if copy["place"] != "server":
                continue
            if not in_order(copy):
                # The streaming server fetches the torrent itself: no need to wait for qBittorrent.
                if copy["stream_idx"] is not None and copy["infohash"]:
                    return ("stream", {"hash": copy["infohash"], "file_idx": copy["stream_idx"], "copy_id": copy["id"], "name": copy["release"]})
                continue
            if copy["file_idx"] is not None and (not live or self.live(copy) is not None) \
                    and self.file_ready(copy["id"], timeout):
                full = self.full_path(copy)
                # qBittorrent names an unfinished file "<name>.!qB" (incomplete_files_ext).
                path = full + ".!qB" if os.path.exists(full + ".!qB") else full
                return ("inorder", {"copy_id": copy["id"], "path": path, "size": copy["size"]})
        return None

    def full_path(self, copy: dict) -> str:
        return os.path.join(self.root, copy["video_id"].split(":")[0], copy["path"])

    def start_follow(self, account: str, vid: str, now: float) -> bool:
        """Follow the season from this episode on. True when it starts one."""
        parsed = parse_video_id(vid)
        if not parsed or parsed[1] is None:
            return False
        imdb, season, episode = parsed
        f = self.one("SELECT * FROM follows WHERE account=? AND imdb=? AND season=?", (account, imdb, season))
        started = False
        if f is None:
            self.x("INSERT INTO follows (account, imdb, season, from_episode, created_at) VALUES (?, ?, ?, ?, ?)", (account, imdb, season, episode, now))
            started = True
        elif f["ended"] or episode < f["from_episode"]:
            self.x(
                "UPDATE follows SET ended=0, from_episode=MIN(from_episode, ?) WHERE account=? AND imdb=? AND season=?",
                (episode, account, imdb, season),
            )
            started = True
        save = self.save_of(account, vid)
        if save is None or save["state"] == "removed":
            self.put_save(account, vid, now, follow=1)
        return started

    def remove(self, account: str, vid: str) -> None:
        self.x("UPDATE saves SET state='removed' WHERE account=? AND video_id=?", (account, vid))
        for copy in self.copies_of(account, vid):
            self.x("DELETE FROM savers WHERE copy_id=? AND account=?", (copy["id"], account))
            if not self.savers_of(copy["id"]) and copy["place"] == "server":
                self.drop_server(copy)  # another saver keeps it; a Real-Debrid copy stays

    def drop_server(self, copy: dict) -> None:
        """Delete a server copy its last saver removed, or flag it for a later cycle."""
        try:
            # False: another app's torrent (kept for good) or one still owing seeding (later).
            later = not self.delete_server(copy, "its last saver removed it") and "private" in copy["flags"]
        except (OSError, ValueError, ServiceError) as e:
            self.log(f"could not delete {copy['release']} now ({e}); the next cycle tries again")
            later = True
        if later:
            self.x("UPDATE copies SET flags=flags || ' delete' WHERE id=? AND flags NOT LIKE '% delete%'", (copy["id"],))

    # -- rows -----------------------------------------------------------------

    def rows(self, account: str, kind: str, vid: str, status: bool = True) -> tuple[list[dict], list[dict]]:
        """(status rows for the main addon, Save and Remove rows for the save addon).
        status=False skips the status rows, and with them the live service calls,
        for the save addon, which shows only the second list."""
        acct = self.accounts[account]
        labels = LABELS[acct.lang]
        parsed = parse_video_id(vid)
        if not parsed or (kind == "series") != (parsed[1] is not None):
            return [], []
        base = f"{acct.public_url}/{self.token}/a/{account}"
        tap = f"{base}/v/{vid}"

        def row(label: str, url: str, detail: str = "", hints: dict | None = None, res: int | None = None) -> dict:
            r = {
                "name": labels["addon"] + (f"\n{res}p" if res else ""),
                "title": label + (f"\n{detail}" if detail else ""),
                "url": url,
            }
            if hints:
                r["behaviorHints"] = hints
            return r

        save = self.save_of(account, vid)
        if save is None or save["state"] == "removed":
            if kind == "movie":
                return [], [row(labels["save_film"], tap)]
            return [], [row(labels["save_episode"], tap), row(labels["save_season"], f"{base}/follow/{vid}")]
        remove = row(labels["remove"], f"{base}/remove/{vid}")
        if save["state"] == "gave_up":
            return [row(labels["no_copy"], tap)], [row(labels["try_again"], f"{base}/retry/{vid}"), remove]
        if not status:
            return [], [remove]
        copies = self.copies_of(account, vid)
        if copies:
            copy = copies[0]
            hints = None
            if copy["status"] == "ready":
                hints = {"filename": copy["release"], "bingeGroup": f"me.viktorbarzin.library.saved.{account}"}
                if copy["size"]:
                    hints["videoSize"] = copy["size"]
            m = RES.search(copy["release"])
            res = int(m.group(1)) if m else None
            title = self.state_text(account, kind, vid, copies)
            if acct.lang == "bg":
                # A short Stream row, as emo's AIOStreams rows (variant bg-rows): quality | language · size, then the state.
                r = {"name": quality_label(res), "title": title, "url": tap}
                if hints:
                    r["behaviorHints"] = hints
                return [r], [remove]
            return [row(title, tap, "", hints, res)], [remove]
        now = self.clock()
        waiting = (save["air_date"] and save["air_date"] > now) or save["probe"]
        return [row(labels["waiting"] if waiting else labels["saving"], tap)], [remove]

    def state_text(self, account: str, kind: str, vid: str, copies: list[dict]) -> str:
        """The status row's title, from the copies' live state (rows.state-*):
        whether a tap plays, each download, where a ready copy plays from, the
        release; for a bg account two short lines. A service that does not
        answer leaves its lines out."""
        lang = self.accounts[account].lang
        labels = LABELS[lang]
        play = self.play_now(account, vid, live=True)
        first = copies[0]
        downloads: list[str] = []
        rd_lines: list[str] = []
        where: list[str] = []
        starts: list[float] = []  # seconds until a copy can play, where known
        furthest: tuple[float, float | None] | None = None  # (percent, seconds left) of the furthest download
        for c in copies:
            if c["status"] == "ready":
                source = source_of(c)
                where.append(("✅ On Real-Debrid" if c["place"] == "rd" else "✅ On our server") + (f" ({source})" if source else ""))
                if c["place"] == "server" and "private" in c["flags"].split():
                    t = self.live(c)
                    if t and not seeded_enough(t):
                        where.append(f"🌱 Seeding for AlaBala: {int(t.get('seeding_time') or 0) // 3600} of {PRIVATE_SEED_MINUTES // 60} h"
                                     f" · ratio {float(t.get('ratio') or 0):.2f}")
                continue
            if c["place"] == "rd" and not c["rd_id"]:
                continue  # not on Real-Debrid yet: nothing to ask
            state = self.live(c)
            if state is None:
                continue
            if c["place"] == "rd":
                pct, speed = float(state.get("progress") or 0), float(state.get("speed") or 0)
                left = float(state.get("bytes") or c["size"]) * (100 - pct) / 100 / speed if speed > 0 else None
                rd_lines.append(f"⚡ Real-Debrid {int(pct)}% · {rate_text(speed)}")
                if left is not None:
                    starts.append(left)
            else:
                size, done = state["file_size"], state["file_done"]
                pct = done * 100 / size if size else 0.0
                eta = int(state.get("eta") or 0)
                left = float(eta) if 0 < eta < QB_ETA_UNKNOWN else None
                line = f"⬇ Our server {part_text(done, size)} ({int(pct)}%) · {rate_text(float(state.get('dlspeed') or 0))}"
                downloads.append(line + (f" · {wait_text(left, 'en')}" if left is not None else ""))
                downloads.append(f"👥 {state.get('num_seeds') or 0} seeds (of {state.get('num_complete') or 0})"
                                 f" · {state.get('num_leechs') or 0} peers (of {state.get('num_incomplete') or 0})")
                if in_order(c):
                    runtime = re.match(r"\d+", str(self.meta(kind, vid.split(":")[0], timeout=LIVE_TIMEOUT).get("runtime") or ""))
                    minutes = int(self.available_bytes(c["id"], 0, LIVE_TIMEOUT) / size * int(runtime.group())) if runtime and size else 0
                    if minutes:
                        downloads.append(f"▶ First {minutes} min ready to watch")
                    start = self.start_wait(c, float(state.get("dlspeed") or 0))
                    if start is not None:
                        starts.append(start)
            if furthest is None or pct > furthest[0]:
                furthest = (pct, left)
        ready = bool(play) and play[0] in ("server", "rd")
        if lang == "bg":
            if ready:
                return short_detail(first, f"🟢 {labels['saved']}")
            # A red line's wait is until play can start, as on Viktor's row; else the whole download.
            wait = min(starts) if starts and not play else furthest[1] if furthest else None
            pct_left = ", ".join(([f"{int(furthest[0])}%"] if furthest else [])
                                 + ([wait_text(wait, lang)] if wait is not None else []))
            state_line = f"🟡 {labels['playing_saving']}" if play else f"🔴 {labels['saving']}"
            return short_detail(first, state_line + (f" · {pct_left}" if pct_left else ""))
        if ready:
            head = "▶ Plays now"
        elif play:
            head = f"▶ {labels['playing_saving']}"
        elif starts:
            head = f"⏳ Starts in {wait_text(min(starts), lang)}"
        else:
            head = "⏳ Saving, not playable yet"
        langs = ", ".join(x for x in (first["audio"] or "").split("|") if x)
        size = f"💾 {first['size'] / 1e9:.2f} GB" if first["status"] == "ready" and first["size"] else ""
        last = " · ".join(x for x in (langs, first["release"], size) if x)
        return "\n".join([head, *downloads, *rd_lines, *where, last])

    def live(self, copy: dict) -> dict | None:
        """A copy's state as its service reports it now, kept LIVE_TTL per copy:
        qBittorrent's torrent plus file_size and file_done (the copy's file), or
        Real-Debrid's torrent info. None when the service did not answer."""
        now = self.clock()
        cached = self._live.get(copy["id"])
        if cached is not None and now - cached[0] < LIVE_TTL:
            return cached[1]
        state = None
        try:
            if copy["place"] == "rd":
                # The save cycle may hold Real-Debrid's lock in a slow call: skip, don't queue.
                state = self.rd.info(copy["rd_id"], timeout=LIVE_TIMEOUT, wait=False)
            else:
                torrent = self.qb.find(copy["infohash"], LIVE_TIMEOUT) if copy["infohash"] else None
                if torrent is not None:
                    files = self.qb.files(str(torrent["hash"]), LIVE_TIMEOUT)
                    f = next((f for f in files if int(f["index"]) == copy["file_idx"]), None) \
                        or target_file(files, copy["release"], copy["video_id"], "name", "size")
                    size = int(f.get("size") or 0) if f else copy["size"]
                    done = int(size * float(f.get("progress") or 0)) if f else 0
                    state = {**torrent, "file_size": size, "file_done": done}
        except (OSError, ValueError, KeyError, ServiceError, Stop, Refused) as e:
            self.log(f"no live state of {copy['release']}: {e!r}")
            if copy["place"] == "rd" and cached is not None and cached[1] is not None:
                # Real-Debrid busy with the save cycle: its last state beats none. (A
                # qBittorrent that does not answer stays None: the row then asks it no more.)
                return cached[1]
        self._live[copy["id"]] = (now, state)
        return state

    def start_wait(self, copy: dict, speed: float) -> float | None:
        """Seconds until an in-order copy can play: its file's first and last
        pieces downloaded at speed, then PIECE_SETTLE. None when unknown."""
        layout = self.layout(copy["id"], LIVE_TIMEOUT)
        if layout is None:
            return None
        done_at, now = self.piece_done_at(layout["qid"], LIVE_TIMEOUT), self.clock()
        missing, settle = 0, 0.0
        for p in set(layout["pieces"]):
            if p < len(done_at) and done_at[p] < math.inf:
                settle = max(settle, done_at[p] + PIECE_SETTLE - now)
            else:
                missing += layout["piece_size"]
        if not missing:
            return settle
        return missing / speed + PIECE_SETTLE if speed > 0 else None

    def catalog(self, account: str) -> list[dict]:
        rows = self.q(
            "SELECT substr(video_id, 1, instr(video_id || ':', ':') - 1) AS imdb, MAX(kind) AS kind, "
            "MAX(title) AS title, MAX(created_at) AS at FROM saves WHERE account=? AND state!='removed' "
            "GROUP BY imdb ORDER BY at DESC",
            (account,),
        )
        return [{"id": r["imdb"], "type": r["kind"], "name": r["title"] or r["imdb"], "poster": POSTER.format(r["imdb"])} for r in rows]

    def saved_paths(self, account: str, imdb: str) -> set[str]:
        """Server files this account sees as Saved rows, so the plain file rows skip them."""
        rows = self.q(
            "SELECT c.path FROM copies c JOIN savers s ON s.copy_id=c.id JOIN saves v ON v.account=s.account AND v.video_id=c.video_id "
            "WHERE s.account=? AND c.place='server' AND c.status='ready' AND v.state!='removed' AND (c.video_id=? OR c.video_id LIKE ?)",
            (account, imdb, imdb + ":%"),
        )
        return {r["path"] for r in rows}

    def server_copy_at(self, imdb: str, rel: str) -> int | None:
        row = self.one(
            "SELECT id FROM copies WHERE place='server' AND status='ready' AND path=? AND (video_id=? OR video_id LIKE ?)",
            (rel, imdb, imdb + ":%"),
        )
        return int(row["id"]) if row else None

    # -- watched --------------------------------------------------------------

    def delivered(self, account: str, copy_id: int, start: int, end: int, size: int) -> None:
        """A request through this account's URL sent bytes [start, end) of a file of size bytes."""
        if end > start:
            self._played[copy_id] = self.clock()
        if size > 0 and end > WATCHED_AT * size and start < INDEX_READ * size:
            self.x("INSERT OR IGNORE INTO watched (copy_id, account, at) VALUES (?, ?, ?)", (copy_id, account, self.clock()))

    def is_playing(self, copy_id: int) -> bool:
        """Bytes of this copy went to a player in the last 10 minutes."""
        at = self._played.get(copy_id)
        return at is not None and self.clock() - at < PLAYING_FOR

    # -- a server copy that is still downloading ---------------------------------

    def available_bytes(self, copy_id: int, offset: int, timeout: float = 30) -> int:
        """Bytes of the copy's file that qBittorrent has, contiguously, from offset; 0 when unknown."""
        layout = self.layout(copy_id, timeout)
        if layout is None or not 0 <= offset < layout["size"]:
            return 0
        done_at, settled = self.piece_done_at(layout["qid"], timeout), self.clock() - PIECE_SETTLE
        piece, pos, end = layout["piece_size"], layout["start"] + offset, layout["start"] + layout["size"]
        p = pos // piece
        while p < len(done_at) and done_at[p] <= settled and p * piece < end:
            p += 1
        return max(0, min(p * piece, end) - pos)

    def file_ready(self, copy_id: int, timeout: float = 30) -> bool:
        """The first and last pieces of the copy's file are in: a player can open it."""
        layout = self.layout(copy_id, timeout)
        if layout is None:
            return False
        done_at, settled = self.piece_done_at(layout["qid"], timeout), self.clock() - PIECE_SETTLE
        first, last = layout["pieces"]
        return last < len(done_at) and done_at[first] <= settled and done_at[last] <= settled

    def layout(self, copy_id: int, timeout: float = 30) -> dict | None:
        """Where the copy's file sits in its torrent; asked once per copy, as it never changes."""
        if copy_id in self._layouts:
            return self._layouts[copy_id]
        copy = self.one("SELECT * FROM copies WHERE id=?", (copy_id,))
        if not copy or copy["place"] != "server" or copy["file_idx"] is None or not copy["infohash"]:
            return None
        try:
            torrent = self.qb.find(copy["infohash"], timeout)
            if torrent is None:
                return None
            qid = str(torrent["hash"])
            files, piece = self.qb.files(qid, timeout), self.qb.piece_size(qid, timeout)
        except (OSError, ValueError, KeyError, ServiceError) as e:
            self.log(f"no piece layout of {copy['release']} yet: {e!r}")
            return None
        start = 0
        for f in files:  # files come in the torrent's order
            if int(f["index"]) == copy["file_idx"]:
                break
            start += int(f.get("size") or 0)
        else:
            return None
        first, last = (int(x) for x in f["piece_range"])
        if piece <= 0:
            return None
        if start // piece != first:
            # Padding files (BEP 47, hybrid torrents) are not listed: such files start on a piece.
            start = first * piece
        layout = {"qid": qid, "start": start, "size": int(f.get("size") or 0), "piece_size": piece, "pieces": (first, last)}
        self._layouts[copy_id] = layout
        return layout

    def piece_done_at(self, qid: str, timeout: float = 30) -> list[float]:
        """Per piece, when it was first seen done (inf while it is not); a piece is
        readable on the share PIECE_SETTLE after that. qBittorrent's piece states
        are asked at most every PIECES_TTL: every read of a player asks."""
        now = self.clock()
        cached = self._pieces.get(qid)
        if cached is None or now - cached[0] >= PIECES_TTL:
            try:
                states = self.qb.piece_states(qid, timeout)
            except (OSError, ValueError, ServiceError) as e:
                self.log(f"no piece states for {qid}: {e!r}")
                # Done pieces stay done: keep what we knew, and ask again after PIECES_TTL,
                # so the calls that follow in this request do not each wait for qBittorrent.
                cached = (self.clock(), cached[1] if cached else [])
                self._pieces[qid] = cached
                return cached[1]
            seen = cached[1] if cached else []
            done_at = [
                (min(seen[i], now) if i < len(seen) else now) if state == 2 else math.inf
                for i, state in enumerate(states)
            ]
            cached = (now, done_at)
            self._pieces[qid] = cached
        return cached[1]

    # -- playback through Real-Debrid -----------------------------------------

    def upstream_url(self, copy: dict) -> str:
        """Where the proxy fetches a Real-Debrid copy from, inside Sofia."""
        if copy["link"]:
            parts = urllib.parse.urlsplit(copy["link"])
            if parts.hostname in AIO_PUBLIC_HOSTS:
                return self.cfg.aio_base.rstrip("/") + parts.path + (f"?{parts.query}" if parts.query else "")
            return copy["link"]
        now = self.clock()
        cached_link = self._links.get(copy["id"])
        if cached_link and cached_link[1] > now:
            return cached_link[0]
        url = self.rd.unrestrict(copy["path"])
        self._links[copy["id"]] = (url, now + RD_LINK_TTL)
        return url

    def refused_at_play(self, copy: dict) -> None:
        """Real-Debrid refused a ready copy when it was played: our server carries on."""
        self._links.pop(copy["id"], None)
        try:
            self.rd_failed(copy, self.clock(), "refused at play")
        except (OSError, ValueError, ServiceError) as e:
            self.log(f"qBittorrent did not take {copy['release']}: {e}")

    # -- the background cycle -------------------------------------------------

    def kick(self) -> None:
        """Run a whole cycle soon."""
        self._cycle_due = True
        self.wake.set()

    def hurry(self, account: str, vid: str) -> None:
        """A tap waits on this save: the worker serves it first, every second, for TAP_WAIT."""
        now = self.clock()
        with self.lock:
            entry = self.urgent.get((account, vid))
            if entry and entry[0] > now:  # the same tap still waits: its one-time work is not done again
                entry[0] = now + TAP_WAIT
            else:
                self.urgent[(account, vid)] = [now + TAP_WAIT, False]
        self.tap_wake.set()

    def start(self) -> None:
        def loop() -> None:
            next_cycle = 0.0
            while not self._closed.is_set():
                self.wake.clear()
                try:
                    if self._cycle_due or self.clock() >= next_cycle:
                        self._cycle_due = False
                        self.run_cycle()
                        next_cycle = self.clock() + ADVANCE_EVERY
                except Exception:  # keep the worker alive; the next cycle tries again
                    self.log("cycle failed:\n" + traceback.format_exc())
                self.wake.wait(max(0.0, next_cycle - self.clock()))

        def taps() -> None:
            # Taps have their own thread: one background search can take a
            # minute (AIOStreams, Prowlarr), longer than a tap waits.
            while not self._closed.is_set():
                self.tap_wake.clear()
                try:
                    self.serve_urgent()
                except Exception:
                    self.log("serving a tap failed:\n" + traceback.format_exc())
                if self.urgent:
                    self.tap_wake.wait(TAP_POLL)
                else:
                    self.tap_wake.wait()

        self._thread = threading.Thread(target=loop, name="saves", daemon=True)
        self._thread.start()
        threading.Thread(target=taps, name="saves-taps", daemon=True).start()

    def serve_urgent(self) -> None:
        """Tapped saves first: try each once at once (no 6-hour wait), then move
        its copies on every call until one can play or its tap stops waiting."""
        now = self.clock()
        with self.lock:
            entries = list(self.urgent.items())
        for (account, vid), entry in entries:
            save = self.save_of(account, vid)
            if now >= entry[0] or save is None or save["state"] != "wanted" or self.play_now(account, vid):
                with self.lock:
                    self.urgent.pop((account, vid), None)
                continue
            try:
                if not entry[1]:
                    entry[1] = True
                    self.work_save(save, now, urgent=True)
                    # Real-Debrid once per tap: its call budget is not ours to spend every second.
                    for copy in self.q("SELECT * FROM copies WHERE video_id=? AND status='adding' ORDER BY id", (vid,)):
                        self.advance_one(copy, now)
                for copy in self.q("SELECT * FROM copies WHERE video_id=? AND status='downloading' ORDER BY id", (vid,)):
                    self.advance_one(copy, now)
                    if copy["place"] == "server" and copy["infohash"] and not in_order(copy):
                        self.find_stream_idx(copy["id"], now)
            except Stop as e:
                self.log(f"stopped serving the tap on {vid}: {e}")

    def find_stream_idx(self, copy_id: int, now: float) -> None:
        """A waiting tap on a public torrent whose row had no fileIdx: start the
        torrent on the streaming server (once an hour) and take the file's index
        in the server's own list, the index it plays by (as
        stacks/servarr/aiostreams/files/p2p_row.py)."""
        copy = self.one("SELECT * FROM copies WHERE id=?", (copy_id,))
        if not self.cfg.stremio_base or copy is None or copy["stream_idx"] is not None or copy["status"] != "downloading":
            return
        h, base = copy["infohash"], self.cfg.stremio_base.rstrip("/")
        try:
            if now - self._stream_started.get(h, -STREAM_STARTED_FOR) >= STREAM_STARTED_FOR:
                # An empty JSON body: the server adds its own trackers.
                status, _ = self.fetch("POST", f"{base}/{h}/create", form={}, headers={"Content-Type": "application/json"}, timeout=30)
                if status != 200:
                    raise ServiceError(f"create answered {status}")
                self._stream_started[h] = now
            status, body = self.fetch("GET", f"{base}/{h}/stats.json", timeout=15)
            files = ((json.loads(body) or {}).get("files") or []) if status == 200 else []
        except (OSError, ValueError, ServiceError) as e:
            self.log(f"the streaming server gave no file list for {copy['release']}: {e!r}")
            return
        target = target_file(files, copy["release"], copy["video_id"], "name", "length")
        if target is not None:  # no list yet: the server is still fetching the torrent's metadata
            self.x("UPDATE copies SET stream_idx=? WHERE id=?", (files.index(target), copy_id))

    def run_cycle(self) -> None:
        now = self.clock()
        try:
            self.serve_urgent()
            self.adopt(now)
            self.apply_seeds(now)
            for _ in range(60):  # a follow walks through episodes it finds ready
                changed = self.expand_follows(now)
                changed = self.work_saves(now) or changed
                if not changed:
                    break
            self.advance_copies(now)
            self.cleanup(now)
        except Stop as e:
            self.log(f"stopped this cycle: {e}")

    def meta(self, kind: str, imdb: str, base: str | None = None, timeout: float = 30) -> dict:
        """A title's metadata, asked at most every META_EVERY: the source is a
        public addon, and follows look at it on every cycle."""
        base = (base or self.cfg.cinemeta_base).rstrip("/")
        key = (kind, imdb, base)
        now = self.clock()
        cached = self._metas.get(key)
        if cached is not None and now - cached[0] < META_EVERY:
            return cached[1]
        try:
            status, body = self.fetch("GET", f"{base}/meta/{kind}/{imdb}.json", timeout=timeout)
            meta = (json.loads(body).get("meta") or {}) if status == 200 else {}
        except (OSError, ValueError) as e:
            self.log(f"no metadata for {kind} {imdb}: {e!r}")
            # Not stored: a slow answer (the status row waits little) must not
            # hold off the follow cycle's next ask for META_EVERY.
            return cached[1] if cached else {}
        self._metas[key] = (now, meta)
        return meta

    def adopt(self, now: float) -> None:
        """Files already under /media/<imdb id>/ become server copies, once each."""
        if not os.path.isdir(self.root):
            return
        known = {f"{r['video_id'].split(':')[0]}/{r['path']}" for r in self.q("SELECT video_id, path FROM copies WHERE place='server' AND path IS NOT NULL")}
        busy = {r["video_id"] for r in self.q("SELECT video_id FROM copies WHERE place='server' AND status='downloading'")}
        self.check_adopted_hashes()
        torrents: list[dict] | None = None
        for imdb in sorted(os.listdir(self.root)):
            for rel in videos(self.root, imdb):
                if f"{imdb}/{rel}" in known:
                    continue
                ep = episode_of(os.path.basename(rel))
                vid = f"{imdb}:{ep[0]}:{ep[1]}" if ep else imdb
                if vid in busy:
                    continue
                if torrents is None:
                    try:
                        torrents = self.qb.listing()
                    except (OSError, ValueError, ServiceError) as e:
                        self.log(f"qBittorrent listing failed, adopting without hashes: {e}")
                        torrents = []
                full = f"{QB_ROOT}/{imdb}/{rel}"
                held = holding_torrent(torrents, full)
                infohash = (held.get("infohash_v1") or held.get("hash")) if held else None
                path = os.path.join(self.root, imdb, rel)
                st = os.stat(path)
                self.x(
                    "INSERT INTO copies (video_id, place, status, pref, release, release_key, infohash, path, size, progress, created_at, progress_at, ready_at) "
                    "VALUES (?, 'server', 'ready', 'original', ?, ?, ?, ?, ?, 100, ?, ?, ?)",
                    (vid, os.path.basename(rel), infohash or f"file:{imdb}/{rel}", infohash, rel, st.st_size, st.st_mtime, now, now),
                )
                if infohash:
                    try:
                        self.qb.share_limits(infohash)
                    except (OSError, ValueError, ServiceError) as e:
                        self.log(f"could not set ratio 1 on {imdb}/{rel}: {e}")
                self.log(f"adopted {imdb}/{rel}")

    def check_adopted_hashes(self) -> None:
        """An adopted copy's hash must name the torrent that holds its file. Until
        2026-12-29 adoption gave files the hash of any torrent still fetching its
        metadata (content_path ""): a hash whose torrent in our category does not
        hold the file is cleared, and the copy becomes a plain file copy. A hash not
        in our listing (another category's torrent) is left alone."""
        rows = self.q("SELECT * FROM copies WHERE place='server' AND status!='deleted' AND infohash IS NOT NULL "
                      "AND magnet IS NULL AND torrent IS NULL AND link IS NULL AND path IS NOT NULL")
        if not rows:
            return
        try:
            listing = self.qb.listing()
        except (OSError, ValueError, ServiceError) as e:
            self.log(f"qBittorrent listing failed, adopted hashes not checked: {e}")
            return
        content = {}
        for t in listing:
            for h in {t.get("hash"), t.get("infohash_v1")} - {None}:
                content[str(h)] = str(t.get("content_path") or "")
        for r in rows:
            cp = content.get(r["infohash"])
            imdb = r["video_id"].split(":")[0]
            full = f"{QB_ROOT}/{imdb}/{r['path']}"
            if cp is None or (cp and (full == cp or full.startswith(cp + "/"))):
                continue
            self.x("UPDATE copies SET infohash=NULL, release_key=? WHERE id=?", (f"file:{imdb}/{r['path']}", r["id"]))
            self.log(f"cleared torrent {r['infohash'][:8]} from adopted copy {r['id']} {r['video_id']}: that torrent does not hold {r['path']}")

    def apply_seeds(self, now: float) -> None:
        """One-time follows from the Terraform (SEED_FOLLOWS), each applied once."""
        for seed in self.cfg.seed_follows:
            if self.one("SELECT 1 AS s FROM seeds WHERE seed=?", (seed,)):
                continue
            account, _, vid = seed.partition(":")
            if account not in self.accounts or not parse_video_id(vid) or ":" not in vid:
                self.log(f"seed {seed!r} is not account:tt…:season:episode; skipped")
                continue
            self.start_follow(account, vid, now)
            self.x("INSERT INTO seeds (seed, at) VALUES (?, ?)", (seed, now))
            self.log(f"seed: {account} follows {vid}")

    def expand_follows(self, now: float) -> bool:
        """Saves for a followed season's episodes. True when it adds one."""
        added = False
        for f in self.q("SELECT * FROM follows"):
            account, imdb, season, first = f["account"], f["imdb"], f["season"], f["from_episode"]
            listed: dict[int, float | None] = {}
            for v in self.meta("series", imdb).get("videos") or []:
                if v.get("season") == season and isinstance(v.get("episode"), int) and v["episode"] >= first:
                    listed[v["episode"]] = parse_time(v.get("released"))
            have = {
                int(r["video_id"].rsplit(":", 1)[1]): r
                for r in self.q("SELECT * FROM saves WHERE account=? AND video_id LIKE ?", (account, f"{imdb}:{season}:%"))
            }
            for ep, air in sorted(listed.items()):
                if ep not in have:
                    self.put_save(account, f"{imdb}:{season}:{ep}", now, follow=1, air=air)
                    added = True
            if f["ended"] or any(air is None or air > now for air in listed.values()):
                continue
            # Look for the episode after the last one, which Cinemeta may not list.
            eps = [e for e in set(listed) | set(have) if e >= first]
            last = max(eps, default=first - 1)
            if last >= first:
                prev = self.save_of(account, f"{imdb}:{season}:{last}")
                done = prev is not None and (prev["state"] != "wanted" or self.copy_of(account, prev["video_id"]) is not None)
                if not done:
                    continue
            nxt = f"{imdb}:{season}:{last + 1}"
            if self.save_of(account, nxt) is None:
                self.put_save(account, nxt, now, follow=1, probe=1 if last >= first else 0)
                added = True
        return added

    def work_saves(self, now: float) -> bool:
        """Find copies for saves that have none. True when a save got one."""
        got = False
        for save in self.q("SELECT * FROM saves WHERE state='wanted' ORDER BY created_at, rowid"):
            with self.lock:
                tapped = (save["account"], save["video_id"]) in self.urgent
            if tapped:
                continue  # the taps thread has it; two searches would place two copies
            got = self.work_save(save, now) or got
        return got

    def work_save(self, save: dict, now: float, urgent: bool = False) -> bool:
        """Find a copy for one save. urgent: a tap waits, so the 6-hour wait does not hold."""
        account, vid = save["account"], save["video_id"]
        acct = self.accounts.get(account)
        if acct is None or self.copy_of(account, vid):
            return False
        imdb = vid.split(":")[0]
        meta = self.meta(save["kind"], imdb)
        title = meta.get("name") or save["title"]
        if title and title != save["title"]:
            self.x("UPDATE saves SET title=? WHERE account=? AND video_id=?", (title, account, vid))
        air = save["air_date"]
        if save["kind"] == "series":
            for v in meta.get("videos") or []:
                if v.get("id") == vid or (f"{imdb}:{v.get('season')}:{v.get('episode')}" == vid):
                    listed_air = parse_time(v.get("released"))
                    if listed_air and listed_air != air:
                        air = listed_air
                        self.x(
                            "UPDATE saves SET air_date=?, window_start=MAX(created_at, ?), probe=0 WHERE account=? AND video_id=?",
                            (air, air, account, vid),
                        )
                        save["window_start"] = max(save["created_at"], air)
                        save["probe"] = 0
        if air and now < air:
            return False
        if now >= (save["window_start"] or save["created_at"]) + GIVE_UP_AFTER:
            self.give_up(save)
            return False
        if not urgent and save["last_try"] and now - save["last_try"] < RETRY_EVERY:
            return False
        self.x("UPDATE saves SET last_try=? WHERE account=? AND video_id=?", (now, account, vid))
        same = self.one("SELECT * FROM copies WHERE video_id=? AND pref=? AND status NOT IN ('deleted', 'dead') ORDER BY id LIMIT 1", (vid, acct.prefer))
        if same:
            self.attach_release(vid, same["release_key"], account)
            return True
        tv = self.cfg.torrent_variant
        variants = [acct.variant] + ([tv] if tv and tv != acct.variant else [])
        # All sources at once: a waiting tap has 20 s, and each search can take seconds.
        dropped: collections.Counter = collections.Counter()

        def names_and_rows() -> tuple[list[str], list[dict]]:
            # The Bulgarian metadata is asked here, beside AIOStreams, not before it.
            bg = self.meta(save["kind"], imdb, self.cfg.bg_meta_base).get("name") if self.cfg.bg_meta_base else None
            names = title_names(title, bg)
            return names, self.prowlarr_rows(save["kind"], vid, names, dropped)

        with ThreadPoolExecutor(max_workers=len(variants) + 1) as ex:
            prowlarr = ex.submit(names_and_rows)
            fetches = [ex.submit(self.aio.streams, save["kind"], vid, v) for v in variants]
            streams, failed = [], False
            for f in fetches:
                try:
                    streams += f.result()
                except (OSError, ValueError, KeyError, ServiceError) as e:
                    self.log(f"AIOStreams failed for {vid}: {e!r}")
                    failed = True
            names, rows = prowlarr.result()
        dead = {r["release_key"] for r in self.q("SELECT release_key FROM copies WHERE video_id=? AND status='dead'", (vid,))}
        found = candidates(streams, names, vid, strict=bool(save["follow"]), dropped=dropped) + rows
        pool = [s for s in found if release_key(s) not in dead]
        dropped["its copy went dead"] += len(found) - len(pool)
        pick = choose(pool, acct.prefer)
        if pick is None or (failed and not urgent):
            if pick is None:  # a held-back pick is explained by the AIOStreams failure logged above
                self.log(f"no copy of {vid} for {account} yet: {why_nothing(dropped)}")
            # A pick is kept for good, so one from a partial answer could shut out
            # a better (cached, Bulgarian) release: a background save searches
            # again later. A tapped save has a viewer waiting: time to watch first.
            return False
        key = release_key(pick)
        if self.one("SELECT 1 AS x FROM copies WHERE video_id=? AND release_key=? AND status NOT IN ('deleted', 'dead')", (vid, key)):
            self.attach_release(vid, key, account)
        else:
            self.place(account, vid, pick, acct, now)
        return True

    def give_up(self, save: dict) -> None:
        """14 days without a copy: a probe ends its Follow, any other save says "No copy found"."""
        account, vid = save["account"], save["video_id"]
        if save["probe"]:
            # The episode never came: the season has ended.
            self.x("DELETE FROM saves WHERE account=? AND video_id=?", (account, vid))
            parsed = parse_video_id(vid)
            if parsed:
                self.x("UPDATE follows SET ended=1 WHERE account=? AND imdb=? AND season=?", (account, parsed[0], parsed[1]))
            self.log(f"{account}'s follow of {vid.rsplit(':', 1)[0]} ended: no episode {vid.rsplit(':', 1)[1]} in 14 days")
        else:
            self.x("UPDATE saves SET state='gave_up' WHERE account=? AND video_id=?", (account, vid))
            self.log(f"no copy of {vid} for {account} in 14 days")

    def prowlarr_rows(self, kind: str, vid: str, names: list[str], dropped: collections.Counter | None = None) -> list[dict]:
        """Rows from every Prowlarr source, searched by the title's names (plus
        SxxEyy for an episode) but not by a name that is only another one in
        Latin letters, and kept when they carry any of the names. Episodes must
        carry SxxEyy: an AlaBala season pack would owe seeding for the whole pack."""
        if self.prowlarr is None:
            return []
        parsed = parse_video_id(vid)
        if parsed is None:
            return []
        imdb, season, episode = parsed
        # names[0] is the English title: searched even when it equals the Latin spelling (Avatar, Аватар).
        titles = [n for i, n in enumerate(names) if i == 0 or not any(o != n and latin(o) == n for o in names)]
        tag = f" S{season:02d}E{episode:02d}" if season is not None else ""
        try:
            self.prowlarr.indexers()  # asked once, before the searches run side by side
        except (OSError, ValueError, KeyError, ServiceError) as e:
            self.log(f"Prowlarr indexers failed for {vid}: {e!r}")
            return []
        jobs = [(definition, t) for definition in PROWLARR_SOURCES for t in dict.fromkeys(titles)]

        def search(job: tuple[str, str]) -> list[dict]:
            definition, t = job
            try:
                return self.prowlarr.search(definition, t + tag)
            except (OSError, ValueError, KeyError, ServiceError) as e:
                self.log(f"{PROWLARR_SOURCES[definition][0]} search failed for {vid}: {e!r}")
                return []

        rows: dict[str, dict] = {}
        if not jobs:
            return []
        with ThreadPoolExecutor(max_workers=len(jobs)) as ex:
            for found in ex.map(search, jobs):
                for row in candidates(found, names, vid, strict=True, dropped=dropped):
                    rows.setdefault(row["infoHash"], row)
        return list(rows.values())

    def qb_source(self, copy: dict) -> str:
        """What qBittorrent adds for a copy: the .torrent URL of a Prowlarr source's, else the magnet."""
        if copy["torrent"]:
            if self.prowlarr is None:
                raise ServiceError("a .torrent copy needs Prowlarr, which is not set up")
            return self.prowlarr.keyed_url(copy["torrent"])
        return copy["magnet"]

    def place(self, account: str, vid: str, pick: dict, acct: Account, now: float) -> None:
        """New copies of a picked release: a Real-Debrid cached row is ready at
        once; a public torrent goes to Real-Debrid and our server together; a
        Prowlarr source's torrent goes to our server only."""
        infohash = (pick.get("infoHash") or "").lower() or None
        if infohash is None:
            copy_id = self.new_copy(vid, "rd", "ready", pick, acct, now, link=pick.get("url"))
            self.attach(copy_id, account)
            self.log(f"{account} saves {vid}: {filename_of(pick)} (Real-Debrid cached)")
            return
        torrent = pick.get("torrent")
        rd_id = None
        if not torrent:
            rd_id = self.new_copy(vid, "rd", "adding", pick, acct, now, magnet=magnet_of(pick))
            self.attach(rd_id, account)
        server_id = self.new_copy(vid, "server", "downloading", pick, acct, now, torrent=torrent,
                                  magnet=None if torrent else magnet_of(pick), flags=pick.get("flags") or "")
        self.attach(server_id, account)
        self.log(f"{account} saves {vid}: {filename_of(pick)} ({pick.get('name') if torrent else 'Real-Debrid and our server'}, "
                 f"{seeders_of(pick) if seeders_of(pick) is not None else 'unknown'} seeders)")
        server = self.one("SELECT * FROM copies WHERE id=?", (server_id,))
        try:  # our server first: it is the copy a waiting tap can play soonest
            self.qb.add(self.qb_source(server), vid.split(":")[0])
        except (OSError, ValueError, ServiceError) as e:
            self.log(f"qBittorrent did not take {filename_of(pick)} yet ({e}); advancing the copy adds it again")
        if rd_id is not None:
            self.add_to_rd(self.one("SELECT * FROM copies WHERE id=?", (rd_id,)), now)

    def new_copy(self, vid: str, place: str, status: str, pick: dict, acct: Account, now: float, link: str | None = None,
                 magnet: str | None = None, torrent: str | None = None, flags: str = "") -> int:
        infohash = (pick.get("infoHash") or "").lower() or None
        idx = pick.get("fileIdx")
        stream_idx = idx if infohash and not torrent and isinstance(idx, int) and idx >= 0 else None
        return self.x(
            "INSERT INTO copies (video_id, place, status, pref, release, release_key, infohash, magnet, torrent, link, size, "
            "audio, flags, seeders, stream_idx, created_at, progress_at, ready_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (vid, place, status, acct.prefer, filename_of(pick), release_key(pick), infohash, magnet, torrent, link,
             size_of(pick), "|".join(audio_languages(pick)), flags, seeders_of(pick) if infohash else None, stream_idx, now, now,
             now if status == "ready" else None),
        )

    def add_to_rd(self, copy: dict, now: float) -> None:
        try:
            rd_id = self.rd.add_magnet(copy["magnet"])
        except Refused:
            self.rd_failed(copy, now, "refuses it")
            return
        self.x("UPDATE copies SET rd_id=?, progress_at=? WHERE id=?", (rd_id, now, copy["id"]))

    def server_twin(self, copy: dict) -> dict | None:
        return self.one(
            "SELECT * FROM copies WHERE place='server' AND status NOT IN ('deleted', 'dead') AND video_id=? AND release_key=? AND id!=?",
            (copy["video_id"], copy["release_key"], copy["id"]),
        )

    def rd_failed(self, copy: dict, now: float, why: str) -> None:
        """Real-Debrid will not hold a copy: it ends, and the server copy carries
        on. A copy made before both started together moves to our server, unless
        our server already gave up on the release: then the save picks again."""
        twin = self.server_twin(copy)
        dead = twin is None and self.one(
            "SELECT 1 AS x FROM copies WHERE place='server' AND status='dead' AND video_id=? AND release_key=?",
            (copy["video_id"], copy["release_key"]),
        ) is not None
        if twin is None and not dead:
            self.log(f"Real-Debrid {why}: {copy['release']}; qBittorrent gets it")
            self.to_server(copy, now)
            return
        self.log(f"Real-Debrid {why}: {copy['release']}; " + ("our server gave up on it too" if dead else "our server's copy carries on"))
        if copy["rd_id"]:
            try:
                self.rd.delete(copy["rd_id"])
            except (Refused, ServiceError, OSError) as e:
                self.log(f"Real-Debrid delete of {copy['rd_id']} failed: {e}")
        self.x("UPDATE copies SET status='deleted' WHERE id=?", (copy["id"],))
        if dead:
            savers = self.savers_of(copy["id"])
            self.x("DELETE FROM savers WHERE copy_id=?", (copy["id"],))
            self.pick_again(copy["video_id"], savers, now)

    def pick_again(self, vid: str, accounts: list[str], now: float) -> None:
        """A save left with no copy on its way picks again on the next cycle, not
        RETRY_EVERY later, and its GIVE_UP_AFTER window counts from now: the time
        it held a copy that then failed does not use the window up."""
        for account in accounts:
            if self.copy_of(account, vid) is None:
                self.x(
                    "UPDATE saves SET last_try=NULL, window_start=? WHERE account=? AND video_id=? AND state='wanted'",
                    (now, account, vid),
                )

    def to_server(self, copy: dict, now: float) -> None:
        if copy["rd_id"]:
            try:
                self.rd.delete(copy["rd_id"])
            except (Refused, ServiceError, OSError) as e:
                self.log(f"Real-Debrid delete of {copy['rd_id']} failed: {e}")
        if not copy["infohash"]:
            # A cached row has no info hash to give qBittorrent: look again.
            self.x("UPDATE copies SET status='deleted' WHERE id=?", (copy["id"],))
            for account in self.savers_of(copy["id"]):
                self.x("UPDATE saves SET last_try=NULL WHERE account=? AND video_id=? AND state='wanted'", (account, copy["video_id"]))
            return
        self.x(
            "UPDATE copies SET place='server', status='downloading', rd_id=NULL, path=NULL, progress=0, progress_at=?, ready_at=NULL WHERE id=?",
            (now, copy["id"]),
        )
        self.qb.add(self.qb_source(copy), copy["video_id"].split(":")[0])

    def advance_copies(self, now: float) -> None:
        for copy in self.q("SELECT * FROM copies WHERE status IN ('adding', 'downloading') ORDER BY id"):
            self.advance_one(copy, now)

    def advance_one(self, copy: dict, now: float) -> None:
        if not self.savers_of(copy["id"]) and "private" not in copy["flags"]:
            return  # a private torrent finishes and seeds even when nobody saves it any more
        try:
            if copy["status"] == "adding":
                self.advance_rd(copy, now)
            else:
                self.advance_qb(copy, now)
        except (OSError, ValueError, KeyError, ServiceError) as e:
            self.log(f"could not advance {copy['release']}: {e!r}")

    def advance_rd(self, copy: dict, now: float) -> None:
        if not copy["rd_id"]:
            if now - copy["progress_at"] >= RD_STALL:
                self.rd_failed(copy, now, "took no torrent for 2 hours")
            else:
                self.add_to_rd(copy, now)
            return
        try:
            info = self.rd.info(copy["rd_id"])
            status = info.get("status")
            files = info.get("files") or []
            if status == "waiting_files_selection":
                target = target_file(files, copy["release"], copy["video_id"], "path", "bytes")
                ids = [int(target["id"])] if target else [int(f["id"]) for f in files if str(f.get("path", "")).lower().endswith(VIDEO_EXT)]
                self.rd.select(copy["rd_id"], ids)
                return
        except Refused:
            self.rd_failed(copy, now, "refuses it")
            return
        if status == "downloaded":
            selected = [f for f in files if f.get("selected")]
            links = info.get("links") or []
            target = target_file(selected, copy["release"], copy["video_id"], "path", "bytes")
            if target is None or len(links) != len(selected):
                link = links[0] if len(links) == 1 else None
            else:
                link = links[selected.index(target)]
            if link is None:
                self.rd_failed(copy, now, "finished it but its file link is unclear")
                return
            size = int(target["bytes"]) if target else copy["size"]
            self.x("UPDATE copies SET status='ready', path=?, size=?, progress=100, ready_at=? WHERE id=?", (link, size, now, copy["id"]))
            self.log(f"ready on Real-Debrid: {copy['release']}")
            return
        if status in ("magnet_error", "error", "virus", "dead"):
            self.rd_failed(copy, now, f"says {status}")
            return
        progress = float(info.get("progress") or 0)
        if progress > copy["progress"]:
            self.x("UPDATE copies SET progress=?, progress_at=? WHERE id=?", (progress, now, copy["id"]))
        elif now - copy["progress_at"] >= RD_STALL:
            self.rd_failed(copy, now, f"made no progress for 2 hours ({info.get('seeders', 0)} seeders)")

    def advance_qb(self, copy: dict, now: float) -> None:
        imdb = copy["video_id"].split(":")[0]
        torrent = self.qb.find(copy["infohash"])
        if torrent is None:
            if now - copy["progress_at"] >= SERVER_STALL:
                # qBittorrent never kept it: no bytes for SERVER_STALL, like a dead swarm.
                self.drop(copy, None, now, now - copy["progress_at"])
            elif now - self._readded.get(copy["id"], 0) >= 600:
                self.qb.add(self.qb_source(copy), imdb)
                self._readded[copy["id"]] = now
            return
        if torrent.get("state") in QB_WAITING and now - copy["created_at"] < GIVE_UP_AFTER:
            # qBittorrent is not trying to fetch it: the stall clock starts when it
            # does. A copy still waiting GIVE_UP_AFTER after it was made stops
            # waiting for good: its clock runs, so a queue that never frees a slot
            # (or a torrent stopped by hand) cannot hold the save forever.
            self.x("UPDATE copies SET progress_at=? WHERE id=?", (now, copy["id"]))
        qid = str(torrent["hash"])
        if "share" not in copy["flags"]:
            self.qb.share_limits(qid, private="private" in copy["flags"])
            self.x("UPDATE copies SET flags=flags || ' share' WHERE id=?", (copy["id"],))
        self.qb.in_order(torrent)
        if "inorder" in copy["flags"]:
            # Note when pieces finish here, not only when a player asks: a piece
            # counts PIECE_SETTLE after it is first seen, longer than a tap waits.
            self.piece_done_at(qid)
        files = self.qb.files(qid)
        target = target_file(files, copy["release"], copy["video_id"], "name", "size")
        if target is None:  # no metadata yet: a dead magnet stays here
            self.drop_if_stalled(copy, torrent, now)
            return
        path = str(target["name"])
        twin = self.one(
            "SELECT * FROM copies WHERE id!=? AND video_id=? AND path=? AND place='server' AND status NOT IN ('deleted', 'dead')",
            (copy["id"], copy["video_id"], path),
        )
        if twin:  # the same file under another copy (adopted before its hash was known)
            for account in self.savers_of(copy["id"]):
                self.attach(twin["id"], account)
            self.x("DELETE FROM savers WHERE copy_id=?", (copy["id"],))
            self.x("UPDATE copies SET status='deleted' WHERE id=?", (copy["id"],))
            return
        if len(files) > 1:
            # A season pack: fetch only the files our copies of it hold.
            keep = {path} | {r["path"] for r in self.q("SELECT path FROM copies WHERE infohash=? AND status NOT IN ('deleted', 'dead') AND path IS NOT NULL", (copy["infohash"],))}
            off = [int(f["index"]) for f in files if f["name"] not in keep and f.get("priority") != 0]
            on = [int(f["index"]) for f in files if f["name"] in keep and f.get("priority") == 0]
            if off:
                self.qb.priority(qid, off, 0)
            if on:
                self.qb.priority(qid, on, 1)
            if off or on:
                # Else the file's end, where Matroska keeps its index, comes last.
                self.qb.ends_first_again(qid)
        if copy["stream_idx"] is None and len(files) == 1:
            # A one-file torrent has no padding files: both file lists agree on index 0.
            self.x("UPDATE copies SET stream_idx=0 WHERE id=?", (copy["id"],))
        progress = float(target.get("progress") or 0) * 100
        self.x(
            "UPDATE copies SET path=?, size=?, file_idx=?, progress=?, progress_at=CASE WHEN ? > progress THEN ? ELSE progress_at END WHERE id=?",
            (path, int(target.get("size") or 0), int(target["index"]), progress, progress, now, copy["id"]),
        )
        if progress >= 100 and os.path.isfile(os.path.join(self.root, imdb, path)):
            self.x("UPDATE copies SET status='ready', ready_at=? WHERE id=?", (now, copy["id"]))
            self.log(f"ready on our server: {imdb}/{path}")
            return
        self.drop_if_stalled(copy, torrent, now)

    def drop_if_stalled(self, copy: dict, torrent: dict, now: float) -> None:
        """copy.server-stall-repick: a server copy whose torrent gained no bytes for
        SERVER_STALL ends as 'dead', so its release is not picked again for the video.
        Runs after this cycle's progress is stored. The torrent downloads in order, so
        in a season pack a later file waits for the earlier ones: any of our copies
        in the torrent moving counts."""
        copy = self.one("SELECT * FROM copies WHERE id=?", (copy["id"],))  # with this cycle's path and progress
        row = self.one(
            "SELECT MAX(progress_at) AS at FROM copies WHERE place='server' AND status NOT IN ('deleted', 'dead') AND (id=? OR infohash=?)",
            (copy["id"], copy["infohash"]),
        )
        stalled = now - row["at"]
        if stalled < SERVER_STALL:
            return
        if "private" in copy["flags"] and int(torrent.get("downloaded") or 0) > 0:
            return  # an AlaBala copy that has downloaded anything owes its seeding: it stays
        if copy["progress"] >= 100:
            return  # every byte is in (the file is not where we look yet): never delete it
        self.drop(copy, torrent, now, stalled)

    def drop(self, copy: dict, torrent: dict | None, now: float, stalled: float) -> None:
        if torrent is not None and torrent.get("category") == QB_CATEGORY:  # never touch another app's torrent
            self.free_torrent(copy, torrent)
        savers = self.savers_of(copy["id"])
        self.x("DELETE FROM savers WHERE copy_id=?", (copy["id"],))
        self.x("UPDATE copies SET status='dead' WHERE id=?", (copy["id"],))
        self.log(f"dropped {copy['release']}: no new bytes on our server for {stalled / 3600:.0f} h")
        self.pick_again(copy["video_id"], savers, now)

    def free_torrent(self, copy: dict, torrent: dict) -> None:
        """Stop fetching a server copy's file: delete the torrent with its files,
        or, when other server copies use it (a season pack), switch only the file off."""
        qid = str(torrent["hash"])
        siblings = self.q(
            "SELECT id FROM copies WHERE infohash=? AND id!=? AND place='server' AND status NOT IN ('deleted', 'dead')",
            (copy["infohash"], copy["id"]),
        ) if copy["infohash"] else []
        if not siblings:
            self.qb.delete(qid)
            return
        ids = [int(f["index"]) for f in self.qb.files(qid) if f["name"] == copy["path"]]
        if ids:
            self.qb.priority(qid, ids, 0)
            if torrent.get("f_l_piece_prio"):
                self.qb.ends_first_again(qid)

    # -- cleanup ----------------------------------------------------------------

    def fully_watched(self, copy_id: int) -> float | None:
        """When the last of its savers watched it; None while one has not."""
        savers = self.savers_of(copy_id)
        if not savers:
            return None
        times = [r["at"] for r in self.q("SELECT account, at FROM watched WHERE copy_id=?", (copy_id,)) if r["account"] in savers]
        return max(times) if len(times) == len(savers) else None

    def cleanup(self, now: float) -> None:
        """Server copies only: once Real-Debrid has the release and nobody plays
        it, 7 days after every saver watched one, and the cap."""
        for copy in self.q("SELECT * FROM copies WHERE place='server' AND status IN ('ready', 'downloading') ORDER BY id"):
            if " delete" in copy["flags"]:
                # Its last saver removed it, and the delete then failed or had to wait.
                self.try_delete(copy, "its last saver removed it")
                continue
            rd = self.one(
                "SELECT id FROM copies WHERE place='rd' AND status='ready' AND video_id=? AND release_key=?",
                (copy["video_id"], copy["release_key"]),
            )
            if rd and not self.is_playing(copy["id"]):
                self.try_delete(copy, "ready on Real-Debrid", savers_to=rd["id"])
                continue
            if copy["status"] != "ready":
                continue
            last = self.fully_watched(copy["id"])
            if last is not None and now >= last + KEEP_AFTER_WATCHED:
                self.try_delete(copy, "every saver watched it 7 days ago")
        live = self.q("SELECT * FROM copies WHERE place='server' AND status IN ('ready', 'downloading')")
        total = sum(c["size"] for c in live)
        if total <= self.cfg.cap_bytes:
            return
        ready = [c for c in live if c["status"] == "ready"]
        ready.sort(key=lambda c: (self.fully_watched(c["id"]) is None, c["created_at"], c["id"]))
        for copy in ready:
            if total <= self.cfg.cap_bytes:
                break
            if self.try_delete(copy, f"server copies over {self.cfg.cap_bytes / 1e9:.0f} GB"):
                total -= copy["size"]

    def try_delete(self, copy: dict, why: str, savers_to: int | None = None) -> bool:
        try:
            return self.delete_server(copy, why, savers_to)
        except (OSError, ValueError, ServiceError) as e:
            self.log(f"could not delete {copy['release']}: {e}")
            return False

    def delete_server(self, copy: dict, why: str, savers_to: int | None = None) -> bool:
        """Delete a server copy and its files. Its savers' saves end, or with
        savers_to they move to that copy (the same release on Real-Debrid)."""
        imdb = copy["video_id"].split(":")[0]
        torrent = self.qb.find(copy["infohash"]) if copy["infohash"] else None
        if torrent is None and copy["path"]:
            torrent = holding_torrent(self.qb.listing(), f"{QB_ROOT}/{imdb}/{copy['path']}")
        if torrent is None:
            self.log(f"{imdb}/{copy['path']} is not in qBittorrent; its file stays on the share")
        elif torrent.get("category") != QB_CATEGORY:
            # Never touch another app's torrent (MAM farming, the arr apps).
            self.log(f"{imdb}/{copy['path']} belongs to qBittorrent category {torrent.get('category')!r}; kept")
            return False
        elif "private" in copy["flags"] and not seeded_enough(torrent):
            self.log(f"{copy['release']} still owes AlaBala its seeding (72 hours or ratio 1); deleted later")
            return False
        else:
            self.free_torrent(copy, torrent)  # a Real-Debrid twin does not count as a sibling
        for account in self.savers_of(copy["id"]):
            if savers_to is not None:
                self.attach(savers_to, account)
            else:
                self.x("UPDATE saves SET state='removed' WHERE account=? AND video_id=?", (account, copy["video_id"]))
        self.x("DELETE FROM savers WHERE copy_id=?", (copy["id"],))
        self.x("UPDATE copies SET status='deleted' WHERE id=?", (copy["id"],))
        self.log(f"deleted {imdb}/{copy['path'] or copy['release']}: {why}")
        return True


def accounts_from_env(env: dict[str, str]) -> dict[str, Account]:
    viktor_url = env["PUBLIC_URL"].rstrip("/")
    return {
        "viktor": Account("viktor", "en", "original", env.get("AIOSTREAMS_VARIANT_VIKTOR") or None, viktor_url),
        "emo": Account("emo", "bg", "Bulgarian", env.get("AIOSTREAMS_VARIANT_EMO", "sofia") or None,
                       (env.get("PUBLIC_URL_EMO") or viktor_url).rstrip("/")),
    }


def config_from_env(env: dict[str, str], root: str, token: str) -> Config:
    data_dir = env.get("DATA_DIR", "/data")
    return Config(
        db_path=os.path.join(data_dir, "saves.db"),
        root=root,
        clips_dir=env.get("CLIPS_DIR", "/clips"),
        accounts=accounts_from_env(env),
        aio_base=env.get("AIOSTREAMS_BASE", "http://aiostreams.aiostreams.svc.cluster.local"),
        aio_uuid=env.get("AIOSTREAMS_UUID", ""),
        aio_password=env.get("AIOSTREAMS_PASSWORD", ""),
        rd_key=env.get("RD_API_KEY", ""),
        qb_base=env.get("QBITTORRENT_URL", "http://qbittorrent.servarr.svc.cluster.local/api/v2"),
        cinemeta_base=env.get("CINEMETA_BASE", "http://cinemeta-proxy.stremio.svc.cluster.local"),
        token=token,
        seed_follows=tuple(s.strip() for s in env.get("SEED_FOLLOWS", "").split(",") if s.strip()),
        torrent_variant=env.get("AIOSTREAMS_VARIANT_TORRENTS") or None,
        prowlarr_base=env.get("PROWLARR_URL", ""),
        prowlarr_key=env.get("PROWLARR_API_KEY", ""),
        bg_meta_base=env.get("BG_META_BASE", ""),
        stremio_base=env.get("STREMIO_SERVER_URL", "http://stremio.stremio.svc.cluster.local"),
    )
