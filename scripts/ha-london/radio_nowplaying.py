#!/usr/bin/env python3
"""The song playing now on every station of the Radio dashboard.

Viktor asked for each station card to show the song it plays now
(2026-11-24). This runs every minute in the Sofia cluster as the
`radio-now-playing` task of the ha-london-jobs Loop (stacks/health/
ha_london_jobs.tf) and writes sensor.radio_now_playing on ha-london: the
state is how many stations show a song, attribute "stations" maps each
station name to its song or null. Until 2027-01-01 the Pi ran it as a
command_line sensor, 1,440 Python starts a day on a Pi that freezes when
memory runs short. Home Assistant drops a state written this way when Core
restarts; the next run writes it again.

The stations and their stream URLs come from script.radio_play in
packages/radio.yaml of ha-london-config, read over Home Assistant's
websocket API, so a new station gets its song here with no change.
Most streams send the song title in the stream itself (ICY metadata): this
reads one metadata block from each stream and closes it, about 16 KB per
station. BBC Radio 1 and BG Radio come from the station's own list (FEEDS).
Europa FM sends no song at all (checked 2026-11-24).
"""
import html
import json
import os
import re
import sys
import time
import urllib.request
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor

import websockets.sync.client

# The last song per station, so a station that fails one poll keeps its song
# for STALE seconds. In the pod's /tmp: a pod restart empties it.
STATE = os.environ.get("RADIO_STATE", "/tmp/radio_nowplaying_state.json")
ENTITY = "sensor.radio_now_playing"
STALE = 600  # s a song stays shown when its station cannot be read
TIMEOUT = 8  # s per request; the sensor's command_timeout is 30 s
AGENT = "HomeAssistant-radio/1.0"
FAILED = object()

# Stations read from their own list rather than from the stream: BBC Radio 1
# is HLS (no ICY), and BG Radio's stream sends only its slogan.
FEEDS = {
    "BBC Radio 1": ("bbc", "bbc_radio_one"),
    "BG Radio": ("triton", "BG_RADIOAAC_L"),
}
# Station names some streams put in front of the song.
PREFIXES = ("KissFM - ",)
# Titles that are not songs: adverts (Smooth Jazz 24/7 sends "Advert: -
# Live365 - Advertisement"), jingles ("SomaFM - Support Jingle 2 (CL)") and
# jingles with a web address (Radio Swiss Jazz sends "Radio Swiss Jazz -
# www.radioswissjazz.ch" between songs). not_station() drops titles that
# name the station.
NOT_SONGS = re.compile(r"^advert|advertisement|jingle|www\.|https?://", re.I)
# One opener for every thread. An opener per thread built 20 TLS contexts at
# once and cost 9 s of CPU on the devvm; one costs 0.1 s.
OPENER = urllib.request.build_opener()


def clean(text):
    text = re.sub(r"\s+", " ", html.unescape(text or "")).strip()
    for prefix in PREFIXES:
        if text.startswith(prefix):
            text = text[len(prefix):]
    if NOT_SONGS.search(text):
        return None
    return text or None


def song(artist, title):
    artist, title = clean(artist), clean(title)
    return " - ".join(p for p in (artist, title) if p) or None


def icy_title(meta):
    m = re.search(r"StreamTitle='(.*?)';(?=[A-Za-z_]+=|$)", meta, re.S)
    return clean(m.group(1)) if m else None


def _letters(text):
    return re.sub(r"[^0-9a-z]", "", text.lower())


def not_station(station, title):
    """None for a title that names the station rather than a song: it holds
    the station's name ("KissFM Live! - #1 Hit Radio" on Kiss FM), or its
    artist is two or more words of the station's name ("OLDIE ANTENNE - Die
    Hits der 80er..." on Antenne Bayern Oldies)."""
    if not title:
        return title
    if _letters(station) in _letters(title):
        return None
    artist = [_letters(w) for w in title.split(" - ")[0].split()]
    words = [_letters(w) for w in station.split()]
    if len(artist) >= 2 and all(a and any(w.startswith(a) for w in words) for a in artist):
        return None
    return title


def get(url, headers=None):
    req = urllib.request.Request(url, headers={"User-Agent": AGENT, **(headers or {})})
    return OPENER.open(req, timeout=TIMEOUT)


def read_icy(url):
    with get(url, {"Icy-MetaData": "1"}) as r:
        metaint = int(r.headers.get("icy-metaint") or 0)
        if not metaint:
            return None
        r.read(metaint)
        length = r.read(1)[0] * 16
        return icy_title(r.read(length).decode("utf-8", "replace").rstrip("\0"))


def parse_bbc(data):
    for seg in data.get("data", []):
        if (seg.get("offset") or {}).get("now_playing"):
            t = seg.get("titles") or {}
            return song(t.get("primary"), t.get("secondary"))
    return None


def parse_triton(xml, now_s):
    for info in ET.fromstring(xml).iter("nowplaying-info"):
        p = {e.get("name"): e.text for e in info.iter("property")}
        start = float(p.get("cue_time_start") or 0) / 1000
        end = start + float(p.get("cue_time_duration") or 0)
        return song(p.get("track_artist_name"), p.get("cue_title")) if end > now_s else None
    return None


def read_feed(kind, key):
    if kind == "bbc":
        with get(f"https://rms.api.bbc.co.uk/v2/services/{key}/segments/latest?experience=domestic&limit=2") as r:
            return parse_bbc(json.load(r))
    if kind == "triton":
        with get(f"https://np.tritondigital.com/public/nowplaying?mountName={key}&numberToFetch=1&eventType=track") as r:
            return parse_triton(r.read().decode("utf-8"), time.time())
    raise ValueError(kind)


def update(old, title, now_s):
    """The station's entry after a poll that read `title`."""
    old = old or {"now": None, "at": 0}
    if title is FAILED:
        return old if now_s - old["at"] < STALE else {**old, "now": None}
    return {"now": title, "at": now_s}


def stations_from_ha(base, token):
    """script.radio_play's "stations" variable: station name => stream URL."""
    url = base.replace("https://", "wss://", 1).replace("http://", "ws://", 1) + "/api/websocket"
    with websockets.sync.client.connect(url, open_timeout=TIMEOUT, close_timeout=2) as ws:
        ws.recv()
        ws.send(json.dumps({"type": "auth", "access_token": token}))
        if json.loads(ws.recv()).get("type") != "auth_ok":
            raise RuntimeError("Home Assistant refused the token")
        ws.send(json.dumps({"id": 1, "type": "script/config", "entity_id": "script.radio_play"}))
        reply = json.loads(ws.recv(timeout=TIMEOUT))
    if not reply.get("success"):
        raise RuntimeError(f"script/config failed: {reply.get('error')}")
    return reply["result"]["config"]["variables"]["stations"]


def post_state(base, token, songs):
    body = json.dumps({
        "state": sum(1 for s in songs.values() if s),
        "attributes": {"stations": songs, "friendly_name": "Radio now playing", "icon": "mdi:music-note"},
    }).encode("utf-8")
    req = urllib.request.Request(f"{base}/api/states/{ENTITY}", data=body, method="POST",
                                 headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=TIMEOUT):
        pass


def poll(name, url):
    try:
        if name in FEEDS:
            return name, read_feed(*FEEDS[name])
        return name, not_station(name, read_icy(url))
    except Exception:  # one station failing must not hide the others
        return name, FAILED


def main():
    base, token = os.environ["HA_URL"], os.environ["HA_TOKEN"]
    stations = stations_from_ha(base, token)
    try:
        with open(STATE, encoding="utf-8") as f:
            state = json.load(f)
    except (OSError, ValueError):
        state = {}
    now_s = time.time()
    with ThreadPoolExecutor(len(stations)) as ex:
        results = list(ex.map(lambda kv: poll(*kv), stations.items()))
    state = {name: update(state.get(name), title, now_s) for name, title in results}
    tmp = STATE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(state, f, ensure_ascii=False)
    os.replace(tmp, STATE)
    songs = {name: e["now"] for name, e in state.items()}
    post_state(base, token, songs)
    print(f"{sum(1 for s in songs.values() if s)} of {len(songs)} stations show a song")


if __name__ == "__main__":
    main()
