#!/usr/bin/env python3
"""viber-helper: the pod side of `homelab message ... --via viber`.

The CLI runs `kubectl exec ... -- viber-helper <subcommand>`; the subcommands
and their output are fixed in specs/003-viber/contracts/pod-helper.md.

Reads query a fresh copy of Viber's store through the Qt harness
(viber-store-dump), which opens it with Viber's own sqlite plugin and the key
the memcpy shim captured into /run/viber/key. Viber's live files are only
copied, never opened for writing (read.no-writes). Sends drive Viber's window
on the virtual screen and are confirmed in the store
(send.checks-open-chat, send.confirmed-in-store).

The pure logic (chat names, message mapping, status, send confirmation) is
separate from the I/O so test_viber_helper.py can run it against a plain
SQLite fixture.
"""

from __future__ import annotations

import argparse
import errno
import fcntl
import json
import os
import re
import resource
import secrets
import shutil
import subprocess
import sys
import time
import unicodedata
from collections.abc import Callable, Iterable, Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO, NoReturn, Protocol, TextIO, cast

Value = int | float | str | None
Row = dict[str, Value]
Query = Callable[[str], list[Row]]

MAX_LIMIT = 500
SEND_TIMEOUT_S = 30.0
SEND_POLL_S = 2.0
# Viber shows a splash for a while before its QR code; until then "no QR" is
# not yet an answer (link.no-auto-refresh would otherwise fire on a slow start).
STARTUP_GRACE_S = 60.0

KINDS: dict[int, str] = {
    1: "text",
    2: "photo",
    3: "video",
    4: "sticker",
    9: "link",
    10: "contact",
    11: "voice",
    15: "text",
    72: "deleted",
}
MEDIA_KINDS = frozenset({"photo", "video", "voice", "file"})

HEXKEY_RE = re.compile(r"hexkey\s*=\s*'([0-9A-Fa-f]{64})'")


class HelperError(Exception):
    """One of the error codes of contracts/pod-helper.md."""

    def __init__(self, code: str, message: str, **extra: Value | list[str]) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.extra = extra

    def as_json(self) -> dict[str, Value | list[str]]:
        return {"error": self.code, "message": self.message, **self.extra}


@dataclass(frozen=True)
class Chat:
    chat_id: int
    name: str
    last: int


@dataclass(frozen=True)
class Media:
    """`path` is the file `media` serves; None means not downloaded."""

    kind: str
    path: Path | None
    name: str
    ext: str
    duration: int

    @property
    def downloaded(self) -> bool:
        return self.path is not None


@dataclass(frozen=True)
class Message:
    id: int
    ts: int
    sender: str
    dir: str
    kind: str
    text: str
    forwarded: bool
    media: Media | None


# --- row helpers -------------------------------------------------------------------


def _int(v: Value) -> int:
    if v is None or v == "":
        return 0
    return int(v)


def _str(v: Value) -> str:
    return "" if v is None else str(v)


def _json_obj(v: object) -> dict[str, object]:
    """Info columns hold JSON; nested values are sometimes JSON strings again."""
    if isinstance(v, dict):
        return {str(k): val for k, val in v.items()}
    if isinstance(v, str) and v.strip():
        try:
            parsed = json.loads(v)
        except ValueError:
            return {}
        if isinstance(parsed, dict):
            return {str(k): val for k, val in parsed.items()}
    return {}


def _norm(name: str) -> str:
    return unicodedata.normalize("NFC", name).strip().casefold()


# --- chats -------------------------------------------------------------------------

_CONTACT_NAME = "COALESCE(NULLIF(k.Name, ''), NULLIF(k.ClientName, ''))"

CHATS_SQL = f"""
SELECT c.ChatID AS chat_id, c.Name AS name, c.TimeStamp AS ts,
  (SELECT MAX(e.TimeStamp) FROM Events e WHERE e.ChatID = c.ChatID) AS last_event,
  (SELECT {_CONTACT_NAME} FROM ChatRelation r JOIN Contact k ON k.ContactID = r.ContactID
    WHERE r.ChatID = c.ChatID AND {_CONTACT_NAME} IS NOT NULL
    ORDER BY r.ContactID LIMIT 1) AS contact_name
FROM ChatInfo c
"""


def list_chats(query: Query) -> list[Chat]:
    """Every chat, newest activity first (contacts.lists-chats).

    A group is named by ChatInfo.Name; a 1:1 chat has none and takes its
    contact's Name, else ClientName (read.chat-by-name). A chat with neither
    is "chat <id>". Contact.Number is never read.
    """
    chats = []
    for row in query(CHATS_SQL):
        chat_id = _int(row["chat_id"])
        name = _str(row["name"]).strip() or _str(row["contact_name"]).strip()
        last = max(_int(row["ts"]), _int(row["last_event"]))
        chats.append(Chat(chat_id=chat_id, name=name or f"chat {chat_id}", last=last))
    chats.sort(key=lambda c: (-c.last, c.chat_id))
    return chats


def filter_chats(chats: list[Chat], search: str | None) -> list[Chat]:
    """contacts.lists-chats: case-insensitive substring filter."""
    if not search:
        return list(chats)
    needle = _norm(search)
    return [c for c in chats if needle in _norm(c.name)]


def resolve_chat(chats: list[Chat], name: str, *, exact: bool) -> Chat:
    """read.chat-by-name, read.ambiguous-chat, read.unknown-chat-lists-names,
    send.exact-chat. `chats` is newest first; candidates keep that order."""
    wanted = _norm(name)
    exact_hits = [c for c in chats if _norm(c.name) == wanted]
    if len(exact_hits) == 1:
        return exact_hits[0]
    if len(exact_hits) > 1:
        raise HelperError(
            "ambiguous",
            f'"{name}" matches several chats',
            candidates=[c.name for c in exact_hits],
        )
    partial = [c for c in chats if wanted and wanted in _norm(c.name)]
    if exact:
        close = partial or chats
        raise HelperError(
            "no_chat",
            f'no chat named exactly "{name}"',
            candidates=[c.name for c in close],
        )
    if len(partial) == 1:
        return partial[0]
    if partial:
        raise HelperError(
            "ambiguous",
            f'"{name}" matches several chats',
            candidates=[c.name for c in partial],
        )
    raise HelperError(
        "no_chat", f'no Viber chat named "{name}"', candidates=[c.name for c in chats]
    )


# --- messages ----------------------------------------------------------------------


def check_limit(limit: int) -> None:
    """read.last-n-oldest-first: 1..500."""
    if not 1 <= limit <= MAX_LIMIT:
        raise HelperError("bad_request", f"--limit must be 1..{MAX_LIMIT}")


def kind_for(message_type: int) -> str:
    return KINDS.get(message_type, f"type{message_type}")


def is_forwarded(info: dict[str, object]) -> bool:
    """read.forwarded-mark: Info.generalFwdInfo with num_forwards >= 1."""
    fwd = _json_obj(info.get("generalFwdInfo"))
    count = fwd.get("num_forwards")
    return isinstance(count, int) and not isinstance(count, bool) and count >= 1


def _file_info_name(info: dict[str, object]) -> str:
    fi = _json_obj(info.get("fileInfo"))
    for key in ("FileName", "fileName", "file_name", "name"):
        value = fi.get(key)
        if isinstance(value, str) and value:
            return value
    return ""


def payload_file(payload: str, profile: Path) -> Path | None:
    """The media file a PayloadPath points at; relative paths sit under the profile."""
    if not payload:
        return None
    path = Path(payload)
    return path if path.is_absolute() else profile / path


def media_roots(profile_root: Path, home: Path) -> tuple[Path, ...]:
    """Where Viber keeps downloaded media: its profile tree (~/.ViberPC) and
    its default download folder, ~/Documents/ViberDownloads."""
    return (profile_root, home / "Documents" / "ViberDownloads")


def servable_file(payload: str, profile: Path, roots: tuple[Path, ...]) -> Path | None:
    """The downloaded file `media` will serve: it exists and resolves under one
    of Viber's media `roots` (media_roots). `read` uses the same rule for
    `downloaded`, so a file elsewhere reads as not downloaded instead of
    failing later in `media` (read.media-saved, read.media-missing)."""
    path = payload_file(payload, profile)
    if path is None:
        return None
    real = path.resolve()
    if real.is_file() and any(real.is_relative_to(r.resolve()) for r in roots):
        return real
    return None


def map_event(row: Row, profile: Path, roots: tuple[Path, ...]) -> Message:
    """One Events row to the contract's read object (read.line-format,
    read.forwarded-mark, read.media-saved, read.media-missing, read.deleted).

    A message type without a known kind that carries Info.fileInfo is a file
    (read.media-saved: `[file] <path>`)."""
    outgoing = _int(row["dir"]) == 1
    kind = kind_for(_int(row["mtype"]))
    info = _json_obj(row["info"])
    payload = _str(row["payload"])
    file_name = _file_info_name(info)
    if kind.startswith("type") and file_name:
        kind = "file"
    media: Media | None = None
    if kind in MEDIA_KINDS or (kind.startswith("type") and payload):
        path = payload_file(payload, profile)
        name = path.name if path is not None else file_name
        media = Media(
            kind=kind,
            path=servable_file(payload, profile, roots),
            name=name,
            ext=Path(name).suffix.lstrip(".").lower(),
            duration=_int(row["duration"]),
        )
    return Message(
        id=_int(row["id"]),
        ts=_int(row["ts"]),
        sender="me" if outgoing else (_str(row["contact_name"]) or "unknown"),
        dir="out" if outgoing else "in",
        kind=kind,
        text="" if kind == "deleted" else _str(row["body"]),
        forwarded=is_forwarded(info),
        media=media,
    )


def read_messages(
    query: Query, chat_id: int, limit: int, profile: Path, roots: tuple[Path, ...]
) -> list[Message]:
    """read.last-n-oldest-first: the newest `limit` messages, oldest first."""
    check_limit(limit)
    rows = query(
        f"""
SELECT e.EventID AS id, e.TimeStamp AS ts, e.Direction AS dir, e.MessageType AS mtype,
  e.Body AS body, e.PayloadPath AS payload, e.Duration AS duration, e.Info AS info,
  {_CONTACT_NAME} AS contact_name
FROM Events e LEFT JOIN Contact k ON k.ContactID = e.ContactID
WHERE e.ChatID = {int(chat_id)} AND e.MessageType IS NOT NULL
ORDER BY e.TimeStamp DESC, e.EventID DESC LIMIT {int(limit)}
"""
    )
    return [map_event(r, profile, roots) for r in reversed(rows)]


def newest_event(query: Query) -> int:
    """The settle check of sleep.wake-on-call watches this number."""
    rows = query("SELECT MAX(EventID) AS newest FROM Events")
    return _int(rows[0]["newest"]) if rows else 0


def remember_media(index: Path, messages: Iterable[Message]) -> None:
    """Note each downloaded file `read` found, so the `media` call that
    follows serves it without another copy of the store (outcome.read-awake-under-10s).
    One file per event in the pod's memory folder; written by rename."""
    for m in messages:
        if m.media is None or m.media.path is None:
            continue
        index.mkdir(mode=0o700, parents=True, exist_ok=True)
        tmp = index / f".{m.id}.{secrets.token_hex(4)}"
        tmp.write_text(str(m.media.path), encoding="utf-8")
        os.replace(tmp, index / str(m.id))


def media_file(
    query: Query, event_id: int, profile: Path, roots: tuple[Path, ...], index: Path
) -> Path:
    """The downloaded file of an event. Only files under Viber's media roots
    are served. A path `read` remembered is used first and checked the same way;
    otherwise the store is asked."""
    try:
        remembered = (index / str(int(event_id))).read_text(encoding="utf-8")
    except OSError:
        remembered = ""
    if remembered and (path := servable_file(remembered, profile, roots)) is not None:
        return path
    rows = query(
        f"SELECT PayloadPath AS payload FROM Events WHERE EventID = {int(event_id)}"
    )
    path = servable_file(_str(rows[0]["payload"]), profile, roots) if rows else None
    if path is None:
        raise HelperError("not_downloaded", "the media file is not downloaded")
    return path


def chat_json(c: Chat) -> dict[str, Value]:
    return {"chat_id": c.chat_id, "name": c.name, "last": c.last}


def message_json(m: Message) -> dict[str, object]:
    media = None
    if m.media is not None:
        media = {
            "kind": m.media.kind,
            "downloaded": m.media.downloaded,
            "name": m.media.name,
            "ext": m.media.ext,
            "duration": m.media.duration,
        }
    return {
        "id": m.id,
        "ts": m.ts,
        "sender": m.sender,
        "dir": m.dir,
        "kind": m.kind,
        "text": m.text,
        "forwarded": m.forwarded,
        "media": media,
    }


# --- link state ----------------------------------------------------------------------


def find_profile(root: Path) -> Path | None:
    """link.reports-linked: linked means ~/.ViberPC/<digits>/viber.db exists.
    With several, the most recently written one is the account."""
    if not root.is_dir():
        return None
    found = [
        d for d in root.iterdir() if d.name.isdigit() and (d / "viber.db").is_file()
    ]
    if not found:
        return None
    return max(found, key=lambda d: (d / "viber.db").stat().st_mtime)


def extract_hexkey(buf: bytes) -> str | None:
    """key.memory-only: the 64-hex key from the shim's captured buffer.
    The buffer may be ASCII or UTF-16; NULs are dropped before matching."""
    m = HEXKEY_RE.search(buf.replace(b"\x00", b"").decode("latin-1"))
    return m.group(1) if m else None


class StatusProbe(Protocol):
    def processes_running(self) -> bool: ...
    def viber_age_seconds(self) -> float: ...
    def linked(self) -> bool: ...
    def key_present(self) -> bool: ...
    def qr_payload(self) -> str | None: ...
    def chat_view_shown(self) -> bool: ...
    def newest_event(self) -> int: ...


def is_auth_qr(payload: str | None) -> bool:
    return payload is not None and payload.startswith("viber://auth")


def compute_status(probe: StatusProbe) -> dict[str, Value]:
    """status: starting | qr | no_qr | linked | logged_out (data-model.md).

    A login code counts only while Viber's chat view is not shown: a code
    that someone posted in the open chat is not this device's code.
    A login code over an existing profile means the phone removed this
    device; that is `logged_out`, and `link` fetches the new code with
    `qr-png` (link.shows-qr).
    """
    if not probe.processes_running():
        return {"state": "starting"}
    qr = None if probe.chat_view_shown() else probe.qr_payload()
    if is_auth_qr(qr):
        if probe.linked():
            return {"state": "logged_out"}
        return {"state": "qr", "qr": qr}
    if probe.linked():
        if not probe.key_present():
            return {"state": "starting"}
        return {"state": "linked", "newest_event": probe.newest_event()}
    if probe.viber_age_seconds() < STARTUP_GRACE_S:
        return {"state": "starting"}
    return {"state": "no_qr"}


# --- send ----------------------------------------------------------------------------


class ChatUI(Protocol):
    """The part of sending that drives Viber's window."""

    def open_chat(self, name: str) -> None: ...
    def open_chat_title(self) -> str: ...
    def clear_composer(self) -> str:
        """Empty the open chat's message box; return the text still in it."""
        ...

    def paste_and_send(self, text: str) -> None: ...


@contextmanager
def exclusive_lock(path: Path) -> Iterator[None]:
    """An exclusive flock: /run/viber/send.lock (send.one-at-a-time) and
    /run/viber/store.lock (one store copy in memory at a time)."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "a") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(fh, fcntl.LOCK_UN)


def _same_text(a: str, b: str) -> bool:
    def norm(s: str) -> str:
        return unicodedata.normalize("NFC", s.replace("\r\n", "\n")).strip()

    return norm(a) == norm(b)


def name_clashes(query: Query, chat: Chat) -> list[str]:
    """send.checks-open-chat: other contacts and chats that Viber's search
    would list under the same name as `chat`.

    Viber's search finds address-book contacts as well as chats, and the
    title check compares names only. A title match proves the identity only
    when no other contact or chat carries that name, so a clash stops the
    send before Viber is touched. A 1:1 chat's own contact is not a clash.
    """
    wanted = _norm(chat.name)
    chat_id = int(chat.chat_id)
    own: set[int] = set()
    group = query(f"SELECT Name AS name FROM ChatInfo WHERE ChatID = {chat_id}")
    if not (group and _str(group[0]["name"]).strip()):
        members = query(
            f"SELECT ContactID AS id FROM ChatRelation WHERE ChatID = {chat_id}"
        )
        own = {_int(r["id"]) for r in members}
    clashes: list[str] = []
    for row in query(
        f"SELECT k.ContactID AS id, {_CONTACT_NAME} AS name FROM Contact k"
    ):
        name = _str(row["name"])
        if _int(row["id"]) not in own and _norm(name) == wanted:
            clashes.append(name)
    for other in list_chats(query):
        if other.chat_id != chat_id and _norm(other.name) == wanted:
            clashes.append(other.name)
    return clashes


def _newest_in_chat(query: Query, chat_id: int) -> int:
    rows = query(
        f"SELECT MAX(EventID) AS newest FROM Events WHERE ChatID = {int(chat_id)}"
    )
    return _int(rows[0]["newest"]) if rows else 0


def _find_outgoing(query: Query, chat_id: int, after: int, text: str) -> int | None:
    rows = query(
        f"SELECT EventID AS id, Body AS body FROM Events WHERE ChatID = {int(chat_id)}"
        f" AND Direction = 1 AND EventID > {int(after)} ORDER BY EventID"
    )
    for row in rows:
        if _same_text(_str(row["body"]), text):
            return _int(row["id"])
    return None


def send_message(
    query: Query,
    ui: ChatUI,
    chat: Chat,
    text: str,
    lock: Path,
    *,
    clock: Callable[[], float],
    sleep: Callable[[float], None],
    timeout: float = SEND_TIMEOUT_S,
    interval: float = SEND_POLL_S,
) -> int:
    """Open the chat, check its title, empty the message box, paste, press
    Enter, then wait for the outgoing event (send.one-at-a-time,
    send.checks-open-chat, send.confirmed-in-store). Returns the new EventID.

    Nothing is typed when the name is not unique in Viber's search, the title
    differs, or the message box keeps a draft: that draft would go out with
    the approved text.

    After Enter the text may be in the chat, so a store that fails to open is
    polled again until the deadline, and the end is always `not_confirmed`
    saying so: a store error there must not read as "nothing sent"."""
    with exclusive_lock(lock):
        if name_clashes(query, chat):
            raise HelperError(
                "ambiguous",
                f'another Viber contact or chat is also named "{chat.name}", so the open'
                " chat cannot be told apart by its title; nothing typed",
            )
        baseline = _newest_in_chat(query, chat.chat_id)
        ui.open_chat(chat.name)
        title = ui.open_chat_title()
        if _norm(title) != _norm(chat.name):
            raise HelperError(
                "wrong_chat", "the chat open in Viber is not the named chat", open=title
            )
        if ui.clear_composer().strip():
            raise HelperError(
                "wrong_chat",
                "Viber's message box still holds a draft after clearing; nothing typed",
                open=title,
            )
        ui.paste_and_send(text)
        deadline = clock() + timeout
        store_error = ""
        while True:
            try:
                event_id = _find_outgoing(query, chat.chat_id, baseline, text)
            except HelperError as err:
                store_error, event_id = err.message, None
            if event_id is not None:
                return event_id
            if clock() >= deadline:
                why = f" (last store error: {store_error})" if store_error else ""
                raise HelperError(
                    "not_confirmed",
                    f"the text was typed and Enter pressed, but the store did not show it"
                    f" within {int(timeout)} s{why}; it may have been sent, check the chat"
                    " before sending again",
                )
            sleep(interval)


# --- command line --------------------------------------------------------------------


@dataclass(frozen=True)
class Deps:
    run_dir: Path
    profile_root: Path
    home: Path
    probe: StatusProbe
    query: Query
    ui_factory: Callable[[], ChatUI]
    capture_screen: Callable[[], bytes]
    render_qr: Callable[[str], bytes]
    qr_utf8: Callable[[str], str]
    clock: Callable[[], float]
    sleep: Callable[[float], None]


class _Parser(argparse.ArgumentParser):
    def error(self, message: str) -> NoReturn:
        raise HelperError("bad_request", message)


def _parser() -> _Parser:
    p = _Parser(prog="viber-helper", add_help=False)
    sub = p.add_subparsers(dest="cmd", required=True, parser_class=_Parser)
    sub.add_parser("status", add_help=False)
    sub.add_parser("qr-png", add_help=False)
    sub.add_parser("screenshot", add_help=False)
    chats = sub.add_parser("chats", add_help=False)
    chats.add_argument("--search")
    resolve = sub.add_parser("resolve", add_help=False)
    resolve.add_argument("--name", required=True)
    resolve.add_argument("--exact", action="store_true")
    read = sub.add_parser("read", add_help=False)
    read.add_argument("--chat-id", type=int, required=True)
    read.add_argument("--limit", type=int, required=True)
    media = sub.add_parser("media", add_help=False)
    media.add_argument("--event-id", type=int, required=True)
    sub.add_parser("send", add_help=False)
    return p


def _emit(out: BinaryIO, obj: object) -> None:
    out.write(json.dumps(obj, ensure_ascii=False).encode("utf-8") + b"\n")


def _store_ready(deps: Deps) -> Path:
    """read.not-linked; `starting` until the shim has captured the key."""
    profile = find_profile(deps.profile_root) if deps.probe.linked() else None
    if profile is None:
        raise HelperError(
            "not_linked", "Viber is not linked; run homelab message link --via viber"
        )
    if not deps.probe.key_present():
        raise HelperError("starting", "Viber is starting")
    return profile


def _parse_send_request(stdin: TextIO) -> tuple[int, str]:
    try:
        req = json.loads(stdin.read())
    except ValueError as exc:
        raise HelperError("bad_request", "stdin is not JSON") from exc
    if not isinstance(req, dict):
        raise HelperError("bad_request", "stdin must be a JSON object")
    chat_id, text = req.get("chat_id"), req.get("text")
    if not isinstance(chat_id, int) or isinstance(chat_id, bool):
        raise HelperError("bad_request", "chat_id must be an integer")
    if not isinstance(text, str) or not text.strip():
        raise HelperError("bad_request", "text must be a non-empty string")
    return chat_id, text


def _dispatch(
    args: argparse.Namespace, deps: Deps, stdin: TextIO, out: BinaryIO
) -> None:
    cmd: str = args.cmd
    if cmd == "status":
        state = compute_status(deps.probe)
        if state["state"] == "qr":
            state["qr_utf8"] = deps.qr_utf8(_str(state["qr"]))
        _emit(out, state)
        return
    if cmd == "qr-png":
        payload = deps.probe.qr_payload()
        if not is_auth_qr(payload) or payload is None:
            raise HelperError("bad_request", "no Viber login QR code on screen")
        out.write(deps.render_qr(payload))
        return
    if cmd == "screenshot":
        out.write(deps.capture_screen())
        return

    profile = _store_ready(deps)
    roots = media_roots(deps.profile_root, deps.home)
    if cmd == "chats":
        for chat in filter_chats(list_chats(deps.query), args.search):
            _emit(out, chat_json(chat))
    elif cmd == "resolve":
        chat = resolve_chat(list_chats(deps.query), args.name, exact=args.exact)
        _emit(out, {"chat_id": chat.chat_id, "name": chat.name})
    elif cmd == "read":
        check_limit(args.limit)
        messages = read_messages(deps.query, args.chat_id, args.limit, profile, roots)
        remember_media(deps.run_dir / "media", messages)
        for msg in messages:
            _emit(out, message_json(msg))
    elif cmd == "media":
        path = media_file(
            deps.query, args.event_id, profile, roots, deps.run_dir / "media"
        )
        with open(path, "rb") as fh:
            shutil.copyfileobj(fh, out)
    elif cmd == "send":
        chat_id, text = _parse_send_request(stdin)
        target = next((c for c in list_chats(deps.query) if c.chat_id == chat_id), None)
        if target is None:
            raise HelperError("bad_request", f"no chat with id {chat_id}")
        event_id = send_message(
            deps.query,
            deps.ui_factory(),
            target,
            text,
            deps.run_dir / "send.lock",
            clock=deps.clock,
            sleep=deps.sleep,
        )
        _emit(out, {"result": "sent", "event_id": event_id})


def main(argv: list[str], deps: Deps, stdin: TextIO, out: BinaryIO) -> int:
    deps.run_dir.mkdir(parents=True, exist_ok=True)
    (
        deps.run_dir / "last-call"
    ).touch()  # sleep.idle-stop: the watchdog reads its mtime
    try:
        _dispatch(_parser().parse_args(argv), deps, stdin, out)
    except HelperError as err:
        _emit(out, err.as_json())
        out.flush()
        return 1
    out.flush()
    return 0


# --- the pod: real I/O -----------------------------------------------------------------

HOME = Path(os.environ.get("HOME", "/data"))
RUN_DIR = Path(os.environ.get("VIBER_RUN_DIR", "/run/viber"))
PROFILE_ROOT = HOME / ".ViberPC"
KEY_FILE = RUN_DIR / "key"
VIBER_DIR = HOME / "viber-pkg" / os.environ.get("VIBER_VERSION", "") / "opt" / "viber"
HARNESS = "/usr/local/bin/viber-store-dump"
DISPLAY = ":1"
DBUS_ADDRESS = f"unix:path={RUN_DIR}/dbus.sock"


def _x_env() -> dict[str, str]:
    env = dict(os.environ)
    env["DISPLAY"] = DISPLAY
    env["DBUS_SESSION_BUS_ADDRESS"] = DBUS_ADDRESS
    return env


def read_key() -> str | None:
    try:
        return extract_hexkey(KEY_FILE.read_bytes())
    except OSError:
        return None


COPY_ATTEMPTS = 5


def _file_state(path: Path) -> tuple[int, int] | None:
    try:
        st = path.stat()
    except FileNotFoundError:
        return None
    return st.st_size, st.st_mtime_ns


def _copy_store(
    profile: Path, dest: Path, copy: Callable[[Path, Path], object] = shutil.copyfile
) -> Path:
    """Copy the WAL, then the database, into a private scratch folder.

    The live files are opened read-only (read.no-writes). The -shm file is a
    cache of the WAL index that SQLite rebuilds from the WAL when it opens the
    copy; a copy of the live one can be half-updated, so it is left out.
    Viber writes while the copy runs: a checkpoint between the two copies
    leaves database pages newer than the copied WAL, a torn snapshot. So the
    copy counts only when neither file changed size or mtime while it ran;
    otherwise it is taken again, up to COPY_ATTEMPTS times.
    """
    dest.mkdir(mode=0o700, parents=True, exist_ok=True)
    wal, db = profile / "viber.db-wal", profile / "viber.db"
    for _attempt in range(COPY_ATTEMPTS):
        before = (_file_state(wal), _file_state(db))
        (dest / "viber.db-wal").unlink(missing_ok=True)
        if wal.is_file():
            copy(wal, dest / "viber.db-wal")
        copy(db, dest / "viber.db")
        if (_file_state(wal), _file_state(db)) == before:
            return dest / "viber.db"
    raise HelperError(
        "store_unavailable",
        "the Viber message store kept changing during the copy; try again",
    )


def harness_query(sql: str) -> list[Row]:
    """Run one SQL statement on a fresh copy of the store through the harness."""
    profile = find_profile(PROFILE_ROOT)
    key = read_key()
    if profile is None:
        raise HelperError(
            "not_linked", "Viber is not linked; run homelab message link --via viber"
        )
    if key is None:
        raise HelperError("starting", "Viber is starting")
    env = {
        "PATH": "/usr/bin:/bin",
        "HOME": str(RUN_DIR),
        "LD_LIBRARY_PATH": str(VIBER_DIR / "lib"),
        "QT_PLUGIN_PATH": str(VIBER_DIR / "plugins"),
        "VIBER_HEXKEY": key,
    }
    last_error = ""
    for _attempt in range(2):  # a copy taken mid-write can fail once
        scratch = RUN_DIR / "tmp" / secrets.token_hex(8)
        # One copy at a time: two copies of a large store do not fit the
        # memory-backed /run/viber.
        with exclusive_lock(RUN_DIR / "store.lock"):
            try:
                db = _copy_store(profile, scratch)
                proc = subprocess.run(
                    [HARNESS, str(db), sql],
                    env=env,
                    capture_output=True,
                    timeout=60,
                    check=False,
                )
            except (OSError, subprocess.TimeoutExpired) as exc:
                if isinstance(exc, OSError) and exc.errno == errno.ENOSPC:
                    print(
                        "viber-helper: store copy failed: /run/viber is full",
                        file=sys.stderr,
                    )
                    raise HelperError(
                        "store_unavailable",
                        "cannot open the Viber message store: no room in /run/viber to copy it"
                        " (raise the /run/viber size_limit and the memory limit in stacks/viber)",
                    ) from exc
                last_error = type(exc).__name__
                continue
            finally:
                shutil.rmtree(scratch, ignore_errors=True)
        if proc.returncode == 0:
            return [
                json.loads(line)
                for line in proc.stdout.decode("utf-8").splitlines()
                if line
            ]
        last_error = f"harness exit {proc.returncode}"
    print(f"viber-helper: store query failed ({last_error})", file=sys.stderr)
    raise HelperError("store_unavailable", "cannot open the Viber message store")


def _pids(comm: str) -> list[int]:
    pids = []
    for entry in Path("/proc").iterdir():
        if not entry.name.isdigit():
            continue
        try:
            if (entry / "comm").read_text().strip() == comm:
                pids.append(int(entry.name))
        except OSError:
            continue
    return pids


def capture_screen() -> bytes:
    return subprocess.run(
        ["import", "-display", DISPLAY, "-window", "root", "png:-"],
        capture_output=True,
        check=True,
        timeout=20,
    ).stdout


def decode_qr(png: bytes) -> list[str]:
    proc = subprocess.run(
        ["zbarimg", "--quiet", "--raw", "-Sdisable", "-Sqrcode.enable", "-"],
        input=png,
        capture_output=True,
        timeout=20,
        check=False,
    )
    return [
        line for line in proc.stdout.decode("utf-8", "replace").splitlines() if line
    ]


def render_qr(payload: str) -> bytes:
    return subprocess.run(
        ["qrencode", "-t", "PNG", "-s", "8", "-o", "-"],
        input=payload.encode(),
        capture_output=True,
        check=True,
        timeout=10,
    ).stdout


def qr_utf8(payload: str) -> str:
    return subprocess.run(
        ["qrencode", "-t", "UTF8", "-o", "-"],
        input=payload.encode(),
        capture_output=True,
        check=True,
        timeout=10,
    ).stdout.decode("utf-8")


class PodProbe:
    def processes_running(self) -> bool:
        return bool(_pids("Xvfb")) and bool(_pids("Viber"))

    def viber_age_seconds(self) -> float:
        pids = _pids("Viber")
        if not pids:
            return 0.0
        try:
            stat = Path(f"/proc/{min(pids)}/stat").read_text()
            start_ticks = int(stat.rsplit(")", 1)[1].split()[19])
            uptime = float(Path("/proc/uptime").read_text().split()[0])
        except (OSError, ValueError, IndexError):
            return 0.0
        return uptime - start_ticks / os.sysconf("SC_CLK_TCK")

    def linked(self) -> bool:
        return find_profile(PROFILE_ROOT) is not None

    def key_present(self) -> bool:
        return read_key() is not None

    def qr_payload(self) -> str | None:
        try:
            codes = decode_qr(capture_screen())
        except (OSError, subprocess.SubprocessError):
            return None
        auth = [c for c in codes if is_auth_qr(c)]
        found = auth or codes
        return found[0] if found else None

    def chat_view_shown(self) -> bool:
        try:
            return pick_search_box(viber_a11y_items()) is not None
        except (HelperError, ImportError, OSError, RuntimeError):
            return False

    def newest_event(self) -> int:
        return newest_event(harness_query)


def _run(cmd: list[str], *, failure: str = "wrong_chat") -> str:
    """Run an xdotool command. A failure before the text is typed is
    `wrong_chat` (nothing typed); while typing it is `not_confirmed`."""
    try:
        proc = subprocess.run(
            cmd, capture_output=True, env=_x_env(), timeout=10, check=False
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise HelperError(failure, f"{cmd[0]} failed", open="") from exc
    if proc.returncode != 0:
        raise HelperError(failure, f"{cmd[0]} failed", open="")
    return proc.stdout.decode("utf-8", "replace")


def set_clipboard(text: str, *, failure: str = "wrong_chat") -> None:
    """Put `text` on the X clipboard with xclip.

    xclip forks a child that serves the selection until the next copy. The
    child inherits stdout and stderr, so they go to /dev/null: with pipes,
    subprocess.run would wait for an EOF that never comes (send.text-only).
    """
    try:
        proc = subprocess.run(
            ["xclip", "-selection", "clipboard", "-in"],
            input=text.encode("utf-8"),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env=_x_env(),
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise HelperError(failure, "xclip failed", open="") from exc
    if proc.returncode != 0:
        raise HelperError(failure, "xclip failed", open="")


@dataclass(frozen=True)
class A11yItem:
    """One node of Viber's AT-SPI tree, in screen coordinates. `text` is the
    content of an editable node, when AT-SPI exposes it; `focused` is its
    keyboard focus state."""

    role: str
    name: str
    x: int
    y: int
    width: int
    height: int
    text: str = ""
    focused: bool = False


EDIT_ROLES = frozenset({"entry", "text", "password text"})
TITLE_ROLES = frozenset({"label", "heading", "static"})
# The conversation header: right of the chat list, at the top of the window.
CHAT_LIST_SHARE = 0.3
HEADER_HEIGHT = 100


def main_frame(items: list[A11yItem]) -> A11yItem | None:
    """Viber's main window: the largest frame. Popups are frames too."""
    frames = [i for i in items if i.role == "frame" and i.width > 0 and i.height > 0]
    return max(frames, key=lambda i: i.width * i.height) if frames else None


def _shown_in(item: A11yItem, frame: A11yItem) -> bool:
    """A node with a real size whose centre lies inside the main window.
    Hidden and stale nodes report zero or off-window extents."""
    cx, cy = centre(item)
    return (
        item.width > 0
        and item.height > 0
        and frame.x <= cx < frame.x + frame.width
        and frame.y <= cy < frame.y + frame.height
    )


def centre(item: A11yItem) -> tuple[int, int]:
    return item.x + item.width // 2, item.y + item.height // 2


def _search_boxes(items: list[A11yItem]) -> list[A11yItem]:
    frame = main_frame(items)
    if frame is None:
        return []
    left = frame.x + int(frame.width * CHAT_LIST_SHARE)
    return sorted(
        (
            i
            for i in items
            if i.role in EDIT_ROLES
            and "search" in i.name.casefold()
            and i.x < left
            and _shown_in(i, frame)
        ),
        key=lambda i: (i.y, i.x),
    )


def pick_search_box(items: list[A11yItem]) -> A11yItem | None:
    """Viber's chat-list search box: the top editable named "Search" in the
    chat list of the main window, with a real on-screen size."""
    boxes = _search_boxes(items)
    return boxes[0] if boxes else None


def focused_search_box(items: list[A11yItem]) -> A11yItem | None:
    """The chat-list search box when it holds the keyboard focus, else None.
    The chat name is typed only then, so it cannot land in a message box."""
    return next((i for i in _search_boxes(items) if i.focused), None)


def pick_composer(items: list[A11yItem]) -> A11yItem | None:
    """The open chat's message box: the lowest shown editable right of the
    chat list that is not a search box."""
    frame = main_frame(items)
    if frame is None:
        return None
    left = frame.x + int(frame.width * CHAT_LIST_SHARE)
    boxes = [
        i
        for i in items
        if i.role in EDIT_ROLES
        and i.x >= left
        and "search" not in i.name.casefold()
        and _shown_in(i, frame)
    ]
    return max(boxes, key=lambda i: (i.y, i.x)) if boxes else None


def pick_main_window(geometry: dict[str, tuple[int, int]]) -> str | None:
    """The X window with the largest area among those xdotool found."""
    shown = {wid: wh for wid, wh in geometry.items() if wh[0] > 0 and wh[1] > 0}
    return max(shown, key=lambda wid: shown[wid][0] * shown[wid][1]) if shown else None


def parse_geometry(shell: str) -> tuple[int, int]:
    """WIDTH and HEIGHT from `xdotool getwindowgeometry --shell`."""
    values = dict(line.split("=", 1) for line in shell.splitlines() if "=" in line)
    try:
        return int(values.get("WIDTH", "0")), int(values.get("HEIGHT", "0"))
    except ValueError:
        return 0, 0


def pick_chat_title(items: list[A11yItem]) -> str | None:
    """send.checks-open-chat: the open chat's title is the topmost text in the
    conversation header. None when nothing qualifies; the caller then types
    nothing."""
    frame = main_frame(items)
    if frame is None:
        return None
    left = frame.x + int(frame.width * CHAT_LIST_SHARE)
    header = sorted(
        (
            i
            for i in items
            if i.role in TITLE_ROLES
            and i.name.strip()
            and i.x >= left
            and frame.y <= i.y < frame.y + HEADER_HEIGHT
        ),
        key=lambda i: (i.y, i.x),
    )
    return header[0].name.strip() if header else None


class _Extents(Protocol):
    x: int
    y: int
    width: int
    height: int


class _Component(Protocol):
    def getExtents(self, coord_type: int) -> _Extents: ...


class _Text(Protocol):
    def getText(self, start: int, end: int) -> str: ...


class _StateSet(Protocol):
    def contains(self, state: object) -> bool: ...


class _Accessible(Protocol):
    name: str

    def getRoleName(self) -> str: ...
    def getState(self) -> _StateSet: ...
    def queryComponent(self) -> _Component: ...
    def queryText(self) -> _Text: ...
    def __iter__(self) -> Iterator[_Accessible | None]: ...


class _Desktop(Protocol):
    def __iter__(self) -> Iterator[_Accessible | None]: ...


class _Registry(Protocol):
    def getDesktop(self, index: int) -> _Desktop: ...


DESKTOP_COORDS = 0  # pyatspi.DESKTOP_COORDS


def viber_a11y_items() -> list[A11yItem]:
    """Walk Viber's accessibility tree (QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1).
    pyatspi exists only in the image, so it is imported here."""
    os.environ["DBUS_SESSION_BUS_ADDRESS"] = DBUS_ADDRESS
    os.environ["DISPLAY"] = DISPLAY
    import importlib

    pyatspi = importlib.import_module("pyatspi")
    registry = cast(_Registry, pyatspi.Registry)
    state_focused: object = pyatspi.STATE_FOCUSED
    items: list[A11yItem] = []

    def walk(node: _Accessible | None, depth: int) -> None:
        if node is None or depth > 60:
            return
        try:
            role = node.getRoleName()
            ext = node.queryComponent().getExtents(DESKTOP_COORDS)
        except Exception:  # a node without a component interface still has children
            pass
        else:
            text, focused = "", False
            if role in EDIT_ROLES:
                try:
                    text = node.queryText().getText(0, -1) or ""
                except Exception:  # no Text interface: the draft is cleared blind
                    text = ""
                try:
                    focused = node.getState().contains(state_focused)
                except (
                    Exception
                ):  # no state: treated as not focused, so nothing is typed
                    focused = False
            items.append(
                A11yItem(
                    role,
                    node.name or "",
                    ext.x,
                    ext.y,
                    ext.width,
                    ext.height,
                    text,
                    focused,
                )
            )
        for child in node:
            walk(child, depth + 1)

    for app in registry.getDesktop(0):
        if app is not None and "viber" in (app.name or "").casefold():
            walk(app, 0)
    return items


class _Runner(Protocol):
    def __call__(self, cmd: list[str], *, failure: str = "wrong_chat") -> str: ...


class _Clipper(Protocol):
    def __call__(self, text: str, *, failure: str = "wrong_chat") -> None: ...


class XdoChatUI:
    """Drives Viber Desktop on Xvfb :1 with xdotool and xclip.

    Opening a chat: the chat-list search box is found through AT-SPI (a shown
    editable whose accessible name holds "Search", left of the conversation)
    and clicked. No window manager runs on Xvfb, so nothing else proves the
    click moved the keyboard focus: AT-SPI must then report the search box
    focused, or nothing is typed. The name is pasted, and Down, Return opens
    the first result only when the search box still holds the focus and, when
    AT-SPI exposes its text, that text is the name. The title check
    (pick_chat_title) follows. The message box (pick_composer) is clicked and
    emptied with ctrl+a, Delete; the text is pasted only when the message box
    holds the focus, so a per-chat draft or a wrong field gets nothing.
    """

    def __init__(
        self,
        run: _Runner = _run,
        items: Callable[[], list[A11yItem]] = viber_a11y_items,
        clip: _Clipper = set_clipboard,
        pause: Callable[[float], None] = time.sleep,
    ) -> None:
        self._run, self._items, self._clip, self._pause = run, items, clip, pause
        ids = self._run(
            ["xdotool", "search", "--onlyvisible", "--name", "Viber"]
        ).split()
        geometry = {
            wid: parse_geometry(
                self._run(["xdotool", "getwindowgeometry", "--shell", wid])
            )
            for wid in ids
        }
        window = pick_main_window(geometry)
        if window is None:
            raise HelperError(
                "wrong_chat", "no Viber window on screen; nothing typed", open=""
            )
        self._window = window

    def _key(self, *keys: str, failure: str = "wrong_chat") -> None:
        self._run(["xdotool", "key", "--clearmodifiers", *keys], failure=failure)

    def _click(self, item: A11yItem) -> None:
        x, y = centre(item)
        self._run(["xdotool", "mousemove", "--sync", str(x), str(y), "click", "1"])

    def _focus(self) -> None:
        # No window manager runs on Xvfb, so focus is set directly.
        self._run(["xdotool", "windowraise", self._window])
        self._run(["xdotool", "windowfocus", "--sync", self._window])

    def open_chat(self, name: str) -> None:
        self._focus()
        box = pick_search_box(self._items())
        if box is None:
            raise HelperError(
                "wrong_chat", "Viber's search box was not found; nothing typed", open=""
            )
        self._click(box)
        self._pause(0.3)
        if focused_search_box(self._items()) is None:
            raise HelperError(
                "wrong_chat",
                "the cursor is not in Viber's search box; nothing typed",
                open="",
            )
        self._key("ctrl+a")
        self._clip(name)
        self._key("ctrl+v")
        self._pause(1.5)
        after = focused_search_box(self._items())
        if after is None or (after.text and _norm(after.text) != _norm(name)):
            raise HelperError(
                "wrong_chat",
                "the chat name did not land in Viber's search box; no chat opened, nothing sent",
                open="",
            )
        self._key("Down", "Return")
        self._pause(1.5)

    def open_chat_title(self) -> str:
        return pick_chat_title(self._items()) or ""

    def clear_composer(self) -> str:
        box = pick_composer(self._items())
        if box is None:
            raise HelperError(
                "wrong_chat",
                "Viber's message box was not found; nothing typed",
                open="",
            )
        self._click(box)
        self._key("ctrl+a")
        self._key("Delete")
        self._pause(0.3)
        after = pick_composer(self._items())
        return after.text if after is not None else ""

    def paste_and_send(self, text: str) -> None:
        box = pick_composer(self._items())
        if box is None or not box.focused:
            raise HelperError(
                "wrong_chat",
                "the cursor is not in Viber's message box; nothing typed",
                open="",
            )
        fail = "not_confirmed"
        self._clip(text, failure=fail)
        self._key("ctrl+v", failure=fail)
        self._pause(0.5)
        # The paste can deliver an older clipboard (xclip's child takes the
        # selection asynchronously) or nothing. Return is pressed only when
        # the box holds exactly the approved text; otherwise it is emptied.
        after = pick_composer(self._items())
        held = after.text if after is not None else ""
        if not _same_text(held, text):
            self._key("ctrl+a", failure=fail)
            self._key("Delete", failure=fail)
            raise HelperError(
                "wrong_chat",
                "Viber's message box did not hold the approved text; it was emptied and nothing was sent",
                open="",
            )
        self._key("Return", failure=fail)


def pod_deps() -> Deps:
    return Deps(
        run_dir=RUN_DIR,
        profile_root=PROFILE_ROOT,
        home=HOME,
        probe=PodProbe(),
        query=harness_query,
        ui_factory=XdoChatUI,
        capture_screen=capture_screen,
        render_qr=render_qr,
        qr_utf8=qr_utf8,
        clock=time.monotonic,
        sleep=time.sleep,
    )


if __name__ == "__main__":
    # key.memory-only: no core file of this process or the store harness.
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    sys.exit(main(sys.argv[1:], pod_deps(), sys.stdin, sys.stdout.buffer))
