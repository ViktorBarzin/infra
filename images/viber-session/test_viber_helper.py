"""Tests for viber_helper.py (specs/003-viber, contracts/pod-helper.md).

The store is a plain SQLite file with the columns of Viber's tables, built in
each test; Python's sqlite3 stands in for the Qt harness as the query runner.
Every name below is invented. Run: python3 -m pytest images/viber-session
"""

from __future__ import annotations

import shutil
import io
import json
import os
import sqlite3
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path

import pytest

import viber_helper as vh

SCHEMA = """
CREATE TABLE ChatInfo (ChatID INTEGER PRIMARY KEY, Name TEXT, TimeStamp INTEGER);
CREATE TABLE ChatRelation (ChatID INTEGER, ContactID INTEGER);
CREATE TABLE Contact (ContactID INTEGER PRIMARY KEY, Name TEXT, ClientName TEXT, Number TEXT);
CREATE TABLE Events (
  EventID INTEGER PRIMARY KEY, TimeStamp INTEGER, Direction INTEGER,
  ChatID INTEGER, ContactID INTEGER, MessageType INTEGER, Body TEXT,
  PayloadPath TEXT, Duration INTEGER, Info TEXT
);
"""

FAKE_NUMBER = "+10000000001"


@dataclass
class Store:
    path: Path
    profile: Path
    next_event: int = 1

    @property
    def home(self) -> Path:
        return self.profile.parent.parent

    @property
    def roots(self) -> tuple[Path, ...]:
        return vh.media_roots(self.profile.parent, self.home)

    def query(self, sql: str) -> list[vh.Row]:
        con = sqlite3.connect(self.path)
        con.row_factory = sqlite3.Row
        try:
            return [dict(r) for r in con.execute(sql).fetchall()]
        finally:
            con.close()

    def exec(self, sql: str, params: tuple[object, ...] = ()) -> None:
        con = sqlite3.connect(self.path)
        try:
            con.execute(sql, params)
            con.commit()
        finally:
            con.close()

    def contact(self, cid: int, name: str | None, client: str | None = None) -> None:
        self.exec(
            "INSERT INTO Contact VALUES (?,?,?,?)", (cid, name, client, FAKE_NUMBER)
        )

    def chat(self, chat_id: int, name: str | None, ts: int, members: list[int]) -> None:
        self.exec("INSERT INTO ChatInfo VALUES (?,?,?)", (chat_id, name, ts))
        for m in members:
            self.exec("INSERT INTO ChatRelation VALUES (?,?)", (chat_id, m))

    def event(
        self,
        chat_id: int,
        *,
        ts: int,
        direction: int = 0,
        contact: int | None = None,
        mtype: int = 1,
        body: str | None = "",
        payload: str | None = None,
        duration: int = 0,
        info: object = None,
    ) -> int:
        eid = self.next_event
        self.next_event += 1
        info_text = info if isinstance(info, str) or info is None else json.dumps(info)
        self.exec(
            "INSERT INTO Events VALUES (?,?,?,?,?,?,?,?,?,?)",
            (
                eid,
                ts,
                direction,
                chat_id,
                contact,
                mtype,
                body,
                payload,
                duration,
                info_text,
            ),
        )
        return eid


@pytest.fixture
def store(tmp_path: Path) -> Store:
    profile = tmp_path / ".ViberPC" / "100000"
    profile.mkdir(parents=True)
    path = profile / "viber.db"
    con = sqlite3.connect(path)
    con.executescript(SCHEMA)
    con.close()
    return Store(path=path, profile=profile)


@pytest.fixture
def family(store: Store) -> Store:
    """A group "Family" (two members), 1:1 chats "Anna Petrova" and "Ivan", a "Notes" group."""
    store.contact(1, "Anna Petrova")
    store.contact(2, None, "Ivan")
    store.contact(3, "Boris")
    store.chat(10, "Family", 1000, [1, 2])
    store.chat(11, None, 2000, [1])
    store.chat(12, "", 3000, [2])
    store.chat(13, "Notes", 500, [])
    return store


def names(chats: list[vh.Chat]) -> list[str]:
    return [c.name for c in chats]


# --- chats and name matching ---------------------------------------------------


def test_chats_newest_activity_first__contacts_lists_chats(family: Store) -> None:
    family.event(13, ts=9000, direction=1, body="newest")
    assert names(vh.list_chats(family.query)) == [
        "Notes",
        "Ivan",
        "Anna Petrova",
        "Family",
    ]


def test_one_to_one_chat_takes_contact_name_else_client_name__read_chat_by_name(
    family: Store,
) -> None:
    chats = {c.chat_id: c.name for c in vh.list_chats(family.query)}
    assert chats[11] == "Anna Petrova"
    assert chats[12] == "Ivan"


def test_chats_search_is_case_insensitive__contacts_lists_chats(family: Store) -> None:
    chats = vh.list_chats(family.query)
    assert names(vh.filter_chats(chats, "ANNA")) == ["Anna Petrova"]
    assert names(vh.filter_chats(chats, None)) == names(chats)


def test_exact_match_wins_over_partial__read_chat_by_name(family: Store) -> None:
    family.chat(14, "Family trip", 100, [])
    chats = vh.list_chats(family.query)
    assert vh.resolve_chat(chats, "family", exact=False).chat_id == 10


def test_unique_partial_match_is_accepted__read_chat_by_name(family: Store) -> None:
    chats = vh.list_chats(family.query)
    assert vh.resolve_chat(chats, "petrov", exact=False).name == "Anna Petrova"


def test_no_match_lists_every_name_newest_first__read_unknown_chat_lists_names(
    family: Store,
) -> None:
    chats = vh.list_chats(family.query)
    with pytest.raises(vh.HelperError) as err:
        vh.resolve_chat(chats, "zzz", exact=False)
    assert err.value.code == "no_chat"
    assert err.value.extra["candidates"] == ["Ivan", "Anna Petrova", "Family", "Notes"]


def test_several_partial_matches_fail_with_the_matches__read_ambiguous_chat(
    family: Store,
) -> None:
    chats = vh.list_chats(family.query)
    with pytest.raises(vh.HelperError) as err:
        vh.resolve_chat(chats, "a", exact=False)
    assert err.value.code == "ambiguous"
    assert err.value.extra["candidates"] == ["Ivan", "Anna Petrova", "Family"]


def test_exact_flag_refuses_a_partial_match_and_lists_close_ones__send_exact_chat(
    family: Store,
) -> None:
    chats = vh.list_chats(family.query)
    with pytest.raises(vh.HelperError) as err:
        vh.resolve_chat(chats, "anna", exact=True)
    assert err.value.code == "no_chat"
    assert err.value.extra["candidates"] == ["Anna Petrova"]
    assert vh.resolve_chat(chats, "anna petrova", exact=True).chat_id == 11


# --- read ------------------------------------------------------------------------


def test_last_n_messages_oldest_first__read_last_n_oldest_first(family: Store) -> None:
    for i in range(30):
        family.event(13, ts=10_000 + i, direction=1, body=f"m{i}")
    msgs = vh.read_messages(family.query, 13, 5, family.profile, family.roots)
    assert [m.text for m in msgs] == ["m25", "m26", "m27", "m28", "m29"]


@pytest.mark.parametrize("limit", [0, -1, 501])
def test_limit_outside_1_to_500_is_refused__read_last_n_oldest_first(
    limit: int,
) -> None:
    with pytest.raises(vh.HelperError) as err:
        vh.check_limit(limit)
    assert err.value.code == "bad_request"


@pytest.mark.parametrize("limit", [1, 500])
def test_limit_bounds_are_accepted__read_last_n_oldest_first(limit: int) -> None:
    vh.check_limit(limit)


def test_owner_messages_show_me_and_others_their_names__read_line_format(
    family: Store,
) -> None:
    family.event(10, ts=1, direction=1, contact=None, body="hello")
    family.event(10, ts=2, direction=0, contact=1, body="hi")
    family.event(10, ts=3, direction=0, contact=2, body="yo")
    family.event(10, ts=4, direction=0, contact=99, body="who")
    msgs = vh.read_messages(family.query, 10, 20, family.profile, family.roots)
    assert [(m.sender, m.dir) for m in msgs] == [
        ("me", "out"),
        ("Anna Petrova", "in"),
        ("Ivan", "in"),
        ("unknown", "in"),
    ]
    assert msgs[0].ts == 1


def test_no_output_carries_a_phone_number__read_line_format(family: Store) -> None:
    family.contact(4, None, None)
    family.chat(15, None, 1, [4])
    family.event(15, ts=1, contact=4, body="x")
    out = json.dumps([vh.chat_json(c) for c in vh.list_chats(family.query)])
    out += json.dumps(
        [
            vh.message_json(m)
            for m in vh.read_messages(family.query, 15, 5, family.profile, family.roots)
        ]
    )
    assert FAKE_NUMBER not in out
    assert "chat 15" in out


@pytest.mark.parametrize(
    "info",
    [
        {"generalFwdInfo": {"num_forwards": 1}},
        {"generalFwdInfo": json.dumps({"num_forwards": 3})},
        json.dumps({"generalFwdInfo": {"num_forwards": 2, "origin": "x"}}),
    ],
)
def test_forwarded_when_general_fwd_info_counts_forwards__read_forwarded_mark(
    family: Store, info: object
) -> None:
    family.event(13, ts=1, contact=1, body="fwd", info=info)
    (msg,) = vh.read_messages(family.query, 13, 1, family.profile, family.roots)
    assert msg.forwarded is True


@pytest.mark.parametrize(
    "info",
    [None, "", "not json", {"generalFwdInfo": {"num_forwards": 0}}, {"other": 1}],
)
def test_not_forwarded_otherwise__read_forwarded_mark(
    family: Store, info: object
) -> None:
    family.event(13, ts=1, contact=1, body="plain", info=info)
    (msg,) = vh.read_messages(family.query, 13, 1, family.profile, family.roots)
    assert msg.forwarded is False


@pytest.mark.parametrize(
    ("mtype", "kind"),
    [
        (1, "text"),
        (2, "photo"),
        (3, "video"),
        (4, "sticker"),
        (9, "link"),
        (10, "contact"),
        (11, "voice"),
        (15, "text"),
        (72, "deleted"),
        (42, "type42"),
    ],
)
def test_kind_follows_message_type__read_line_format(mtype: int, kind: str) -> None:
    assert vh.kind_for(mtype) == kind


def test_deleted_for_everyone_has_no_text__read_deleted(family: Store) -> None:
    family.event(13, ts=1, contact=1, mtype=72, body="gone")
    (msg,) = vh.read_messages(family.query, 13, 1, family.profile, family.roots)
    assert (msg.kind, msg.text, msg.media) == ("deleted", "", None)


def test_downloaded_photo_reports_name_and_ext__read_media_saved(family: Store) -> None:
    photo = family.profile / "media" / "IMG_1.jpg"
    photo.parent.mkdir()
    photo.write_bytes(b"\xff\xd8")
    family.event(13, ts=1, contact=1, mtype=2, body="caption", payload=str(photo))
    (msg,) = vh.read_messages(family.query, 13, 1, family.profile, family.roots)
    assert msg.text == "caption"
    assert msg.media == vh.Media(
        kind="photo", path=photo.resolve(), name="IMG_1.jpg", ext="jpg", duration=0
    )
    assert msg.media.downloaded


def test_relative_payload_path_resolves_under_the_profile__read_media_saved(
    family: Store,
) -> None:
    (family.profile / "a.mp4").write_bytes(b"v")
    family.event(13, ts=1, contact=1, mtype=3, payload="a.mp4")
    (msg,) = vh.read_messages(family.query, 13, 1, family.profile, family.roots)
    assert msg.media is not None and msg.media.downloaded


def test_missing_media_reports_not_downloaded__read_media_missing(
    family: Store,
) -> None:
    family.event(13, ts=1, contact=1, mtype=11, payload="", duration=12)
    family.event(13, ts=2, contact=1, mtype=2, payload=str(family.profile / "gone.jpg"))
    voice, photo = vh.read_messages(family.query, 13, 2, family.profile, family.roots)
    assert voice.media == vh.Media(
        kind="voice", path=None, name="", ext="", duration=12
    )
    assert photo.media is not None and photo.media.downloaded is False


def test_unknown_type_with_file_info_is_a_file__read_media_saved_read_media_missing(
    family: Store,
) -> None:
    """Spec scenario: a file prints `[file] <path>`. Viber's file MessageType
    is not known yet (research.md R4), so Info.fileInfo marks a file."""
    family.event(
        13, ts=1, contact=1, mtype=8, info={"fileInfo": {"FileName": "report.pdf"}}
    )
    pdf = family.profile / "report2.pdf"
    pdf.write_bytes(b"%PDF")
    family.event(
        13,
        ts=2,
        contact=1,
        mtype=8,
        payload=str(pdf),
        info={"fileInfo": {"FileName": "x.pdf"}},
    )
    missing, saved = vh.read_messages(family.query, 13, 2, family.profile, family.roots)
    assert missing.kind == "file"
    assert missing.media == vh.Media(
        kind="file", path=None, name="report.pdf", ext="pdf", duration=0
    )
    assert saved.media == vh.Media(
        kind="file", path=pdf.resolve(), name="report2.pdf", ext="pdf", duration=0
    )


def test_unknown_type_without_file_info_keeps_its_number__read_line_format(
    family: Store,
) -> None:
    family.event(13, ts=1, contact=1, mtype=42, body="?")
    (msg,) = vh.read_messages(family.query, 13, 1, family.profile, family.roots)
    assert (msg.kind, msg.media) == ("type42", None)


def test_newest_event_is_the_highest_event_id__sleep_wake_on_call(
    family: Store,
) -> None:
    assert vh.newest_event(family.query) == 0
    family.event(10, ts=5, body="a")
    last = family.event(11, ts=1, body="b")
    assert vh.newest_event(family.query) == last


def media(store: Store, event_id: int, index: Path) -> Path:
    return vh.media_file(store.query, event_id, store.profile, store.roots, index)


def test_media_file_is_served_only_under_viber_s_media_roots__read_media_saved(
    family: Store, tmp_path: Path
) -> None:
    inside = family.profile / "IMG_2.jpg"
    inside.write_bytes(b"x")
    outside = tmp_path / "secret.txt"
    outside.write_bytes(b"x")
    ok = family.event(13, ts=1, mtype=2, payload=str(inside))
    bad = family.event(13, ts=2, mtype=2, payload=str(outside))
    sneaky = family.event(13, ts=3, mtype=2, payload="../../secret.txt")
    none = family.event(13, ts=4, mtype=2, payload="")
    index = tmp_path / "run" / "media"
    assert media(family, ok, index) == inside.resolve()
    for eid in (bad, sneaky, none, 999):
        with pytest.raises(vh.HelperError) as err:
            media(family, eid, index)
        assert err.value.code == "not_downloaded"


def test_file_in_viber_downloads_is_downloaded_and_served__read_media_saved(
    family: Store, tmp_path: Path
) -> None:
    """Viber Desktop saves downloads to ~/Documents/ViberDownloads by default."""
    photo = family.home / "Documents" / "ViberDownloads" / "IMG_3.jpg"
    photo.parent.mkdir(parents=True)
    photo.write_bytes(b"x")
    eid = family.event(13, ts=1, mtype=2, payload=str(photo))
    (msg,) = vh.read_messages(family.query, 13, 1, family.profile, family.roots)
    assert msg.media == vh.Media(
        kind="photo", path=photo.resolve(), name="IMG_3.jpg", ext="jpg", duration=0
    )
    assert media(family, eid, tmp_path / "run" / "media") == photo.resolve()


def test_file_outside_media_roots_reads_as_not_downloaded__read_media_missing(
    family: Store, tmp_path: Path
) -> None:
    """A file `media` will not serve must not read as downloaded, or the CLI
    asks for it and fails."""
    elsewhere = family.home / "Downloads" / "IMG_4.jpg"
    elsewhere.parent.mkdir(parents=True)
    elsewhere.write_bytes(b"x")
    eid = family.event(13, ts=1, mtype=2, payload=str(elsewhere))
    (msg,) = vh.read_messages(family.query, 13, 1, family.profile, family.roots)
    assert msg.media is not None and not msg.media.downloaded
    with pytest.raises(vh.HelperError) as err:
        media(family, eid, tmp_path / "run" / "media")
    assert err.value.code == "not_downloaded"


def test_media_after_read_does_not_query_the_store__outcome_read_awake_under_10s(
    family: Store, tmp_path: Path
) -> None:
    """Each store query copies the whole store; `read` already knows the paths."""
    photo = family.profile / "IMG_5.jpg"
    photo.write_bytes(b"x")
    eid = family.event(13, ts=1, mtype=2, payload=str(photo))
    index = tmp_path / "run" / "media"
    vh.remember_media(
        index, vh.read_messages(family.query, 13, 1, family.profile, family.roots)
    )
    queries: list[str] = []

    def counting(sql: str) -> list[vh.Row]:
        queries.append(sql)
        return family.query(sql)

    assert (
        vh.media_file(counting, eid, family.profile, family.roots, index)
        == photo.resolve()
    )
    assert queries == []


def test_remembered_path_is_checked_like_a_stored_one__read_media_saved(
    family: Store, tmp_path: Path
) -> None:
    outside = tmp_path / "secret.txt"
    outside.write_bytes(b"x")
    eid = family.event(13, ts=1, mtype=2, payload="")
    index = tmp_path / "run" / "media"
    index.mkdir(parents=True)
    (index / str(eid)).write_text(str(outside))
    with pytest.raises(vh.HelperError) as err:
        media(family, eid, index)
    assert err.value.code == "not_downloaded"


# --- link state and key ----------------------------------------------------------


def test_linked_profile_is_a_digits_folder_with_viber_db__link_reports_linked(
    tmp_path: Path,
) -> None:
    root = tmp_path / ".ViberPC"
    assert vh.find_profile(root) is None
    (root / "config").mkdir(parents=True)
    (root / "config" / "viber.db").write_bytes(b"")
    (root / "200").mkdir()
    assert vh.find_profile(root) is None
    (root / "200" / "viber.db").write_bytes(b"")
    assert vh.find_profile(root) == root / "200"


def test_hexkey_is_extracted_from_the_captured_buffer__key_memory_only() -> None:
    key = "ab" * 32
    assert vh.extract_hexkey(f"\x00junk PRAGMA hexkey='{key}';".encode()) == key
    utf16 = f"PRAGMA hexkey='{key.upper()}'".encode("utf-16-le")
    assert vh.extract_hexkey(utf16) == key.upper()
    assert vh.extract_hexkey(b"PRAGMA hexkey='%1'") is None
    assert vh.extract_hexkey(b"") is None


@dataclass
class FakeProbe:
    xvfb: bool = True
    viber: bool = True
    viber_age: float = 300.0
    profile: bool = False
    key: bool = False
    qr: str | None = None
    newest: int = 7
    store_ok: bool = True
    chat_view: bool = False

    def processes_running(self) -> bool:
        return self.xvfb and self.viber

    def viber_age_seconds(self) -> float:
        return self.viber_age

    def linked(self) -> bool:
        return self.profile

    def key_present(self) -> bool:
        return self.key

    def qr_payload(self) -> str | None:
        return self.qr

    def chat_view_shown(self) -> bool:
        return self.chat_view

    def newest_event(self) -> int:
        if not self.store_ok:
            raise vh.HelperError(
                "store_unavailable", "cannot open the Viber message store"
            )
        return self.newest


QR = "viber://auth?u=x&k=y&r=1&v=2"


@pytest.mark.parametrize(
    ("probe", "state"),
    [
        (FakeProbe(xvfb=False), {"state": "starting"}),
        (FakeProbe(viber=False), {"state": "starting"}),
        (FakeProbe(qr=QR), {"state": "qr", "qr": QR}),
        (FakeProbe(qr="https://example.org"), {"state": "no_qr"}),
        (FakeProbe(), {"state": "no_qr"}),
        (FakeProbe(viber_age=10), {"state": "starting"}),
        (FakeProbe(profile=True), {"state": "starting"}),
        (FakeProbe(profile=True, key=True), {"state": "linked", "newest_event": 7}),
        # A login code over an existing profile: the phone removed this device.
        (FakeProbe(profile=True, key=True, qr=QR), {"state": "logged_out"}),
        (FakeProbe(profile=True, key=False, qr=QR), {"state": "logged_out"}),
        # A login code inside an open chat (someone posted one) is not ours.
        (
            FakeProbe(profile=True, key=True, qr=QR, chat_view=True),
            {"state": "linked", "newest_event": 7},
        ),
        (FakeProbe(qr=QR, chat_view=True), {"state": "no_qr"}),
    ],
)
def test_status_states__link_shows_qr_link_reports_linked_link_no_auto_refresh(
    probe: FakeProbe, state: dict[str, object]
) -> None:
    assert vh.compute_status(probe) == state


def test_status_reports_a_store_that_will_not_open__read_not_linked() -> None:
    with pytest.raises(vh.HelperError) as err:
        vh.compute_status(FakeProbe(profile=True, key=True, store_ok=False))
    assert err.value.code == "store_unavailable"


# --- send --------------------------------------------------------------------------


@dataclass
class FakeUI:
    """Records what would be typed. On paste it adds the event Viber would
    record: (chat, direction, body); body None means the pasted text."""

    store: Store
    title: str
    echo: tuple[int, int, str | None] | None = (13, 1, None)
    draft_left: str = ""
    calls: list[str] = field(default_factory=list)

    def open_chat(self, name: str) -> None:
        self.calls.append(f"open:{name}")

    def open_chat_title(self) -> str:
        self.calls.append("title")
        return self.title

    def clear_composer(self) -> str:
        self.calls.append("clear")
        return self.draft_left

    def paste_and_send(self, text: str) -> None:
        self.calls.append(f"paste:{text}")
        if self.echo is not None:
            chat, direction, body = self.echo
            self.store.event(
                chat,
                ts=99,
                direction=direction,
                contact=1,
                body=text if body is None else body,
            )


@dataclass
class FakeClock:
    now: float = 0.0
    sleeps: list[float] = field(default_factory=list)

    def time(self) -> float:
        return self.now

    def sleep(self, s: float) -> None:
        self.sleeps.append(s)
        self.now += s


def send(
    store: Store,
    ui: FakeUI,
    text: str,
    lock: Path,
    clock: FakeClock,
    chat: vh.Chat = vh.Chat(chat_id=13, name="Notes", last=0),
) -> int:
    return vh.send_message(
        store.query, ui, chat, text, lock, clock=clock.time, sleep=clock.sleep
    )


def test_send_confirms_the_outgoing_event_in_the_store__send_confirmed_in_store(
    family: Store, tmp_path: Path
) -> None:
    family.event(13, ts=1, direction=1, body="Привет 👋\nвтори ред")
    ui = FakeUI(family, title="Notes")
    text = "Привет 👋\nвтори ред"
    eid = send(family, ui, text, tmp_path / "send.lock", FakeClock())
    assert eid == 2
    assert ui.calls == ["open:Notes", "title", "clear", f"paste:{text}"]


def test_a_draft_left_in_the_message_box_stops_the_send__send_checks_open_chat(
    family: Store, tmp_path: Path
) -> None:
    """A per-chat draft would go out with the approved text."""
    ui = FakeUI(family, title="Notes", draft_left="meet at 5")
    with pytest.raises(vh.HelperError) as err:
        send(family, ui, "meet at 6", tmp_path / "send.lock", FakeClock())
    assert err.value.code == "wrong_chat"
    assert ui.calls == ["open:Notes", "title", "clear"]


def test_one_to_one_chat_with_a_unique_name_sends__send_checks_open_chat(
    family: Store, tmp_path: Path
) -> None:
    anna = vh.Chat(chat_id=11, name="Anna Petrova", last=0)
    ui = FakeUI(family, title="Anna Petrova", echo=(11, 1, None))
    assert send(family, ui, "hi", tmp_path / "send.lock", FakeClock(), anna) == 1


@pytest.mark.parametrize(
    ("chat", "clash"),
    [
        (vh.Chat(chat_id=11, name="Anna Petrova", last=0), "contact"),
        (vh.Chat(chat_id=13, name="Notes", last=0), "contact"),
        (vh.Chat(chat_id=13, name="Notes", last=0), "chat"),
    ],
)
def test_a_second_contact_or_chat_with_the_same_name_types_nothing__send_checks_open_chat(
    family: Store, tmp_path: Path, chat: vh.Chat, clash: str
) -> None:
    """Viber's search also lists contacts without a chat; the title check
    compares names, so a same-named second entry could take the message."""
    if clash == "contact":
        family.contact(7, None, chat.name.upper())
    else:
        family.chat(16, chat.name.lower(), 1, [])
    ui = FakeUI(family, title=chat.name, echo=(chat.chat_id, 1, None))
    with pytest.raises(vh.HelperError) as err:
        send(family, ui, "the code is 4411", tmp_path / "send.lock", FakeClock(), chat)
    assert err.value.code == "ambiguous"
    assert ui.calls == []


def test_wrong_open_chat_types_nothing__send_checks_open_chat(
    family: Store, tmp_path: Path
) -> None:
    ui = FakeUI(family, title="Family")
    with pytest.raises(vh.HelperError) as err:
        send(family, ui, "hi", tmp_path / "send.lock", FakeClock())
    assert err.value.code == "wrong_chat"
    assert err.value.extra["open"] == "Family"
    assert not any(c.startswith("paste:") for c in ui.calls)


def test_title_compare_ignores_case_and_outer_space__send_checks_open_chat(
    family: Store, tmp_path: Path
) -> None:
    ui = FakeUI(family, title="  notes ")
    assert send(family, ui, "hi", tmp_path / "send.lock", FakeClock()) == 1


@pytest.mark.parametrize(
    "echo",
    [None, (13, 0, None), (13, 1, "hi there"), (10, 1, None)],
    ids=["nothing", "incoming", "other_text", "other_chat"],
)
def test_send_without_a_matching_outgoing_event_is_not_confirmed__send_confirmed_in_store(
    family: Store, tmp_path: Path, echo: tuple[int, int, str | None] | None
) -> None:
    ui = FakeUI(family, title="Notes", echo=echo)
    clock = FakeClock()
    with pytest.raises(vh.HelperError) as err:
        send(family, ui, "hi", tmp_path / "send.lock", clock)
    assert err.value.code == "not_confirmed"
    assert 30 <= clock.now <= 32
    assert set(clock.sleeps) == {2}


def test_old_outgoing_event_with_the_same_text_does_not_confirm__send_confirmed_in_store(
    family: Store, tmp_path: Path
) -> None:
    family.event(13, ts=1, direction=1, body="hi")
    ui = FakeUI(family, title="Notes", echo=None)
    with pytest.raises(vh.HelperError) as err:
        send(family, ui, "hi", tmp_path / "send.lock", FakeClock())
    assert err.value.code == "not_confirmed"


def store_failing_after_paste(store: Store, ui: FakeUI, failures: int) -> vh.Query:
    """The store copy fails `failures` times once the text is typed."""
    left = [failures]

    def query(sql: str) -> list[vh.Row]:
        if any(c.startswith("paste:") for c in ui.calls) and left[0] != 0:
            left[0] -= 1
            raise vh.HelperError(
                "store_unavailable", "cannot open the Viber message store"
            )
        return store.query(sql)

    return query


def test_store_error_after_enter_is_polled_again__send_confirmed_in_store(
    family: Store, tmp_path: Path
) -> None:
    ui = FakeUI(family, title="Notes")
    clock = FakeClock()
    query = store_failing_after_paste(family, ui, failures=2)
    chat = vh.Chat(chat_id=13, name="Notes", last=0)
    eid = vh.send_message(
        query,
        ui,
        chat,
        "hi",
        tmp_path / "send.lock",
        clock=clock.time,
        sleep=clock.sleep,
    )
    assert eid == 1
    assert clock.sleeps == [2, 2]


def test_store_down_after_enter_is_not_confirmed_and_says_maybe_sent__send_confirmed_in_store(
    family: Store, tmp_path: Path
) -> None:
    """The text may be in the chat; a store error must not read as "not sent",
    or the caller retries and the chat gets it twice."""
    ui = FakeUI(family, title="Notes")
    clock = FakeClock()
    query = store_failing_after_paste(family, ui, failures=-1)
    chat = vh.Chat(chat_id=13, name="Notes", last=0)
    with pytest.raises(vh.HelperError) as err:
        vh.send_message(
            query,
            ui,
            chat,
            "hi",
            tmp_path / "send.lock",
            clock=clock.time,
            sleep=clock.sleep,
        )
    assert err.value.code == "not_confirmed"
    assert "may have been sent" in err.value.message
    assert 30 <= clock.now <= 32


def test_second_send_waits_for_the_first__send_one_at_a_time(
    family: Store, tmp_path: Path
) -> None:
    lock = tmp_path / "send.lock"
    order: list[str] = []
    with vh.exclusive_lock(lock):
        ui = FakeUI(family, title="Notes")
        worker = threading.Thread(
            target=lambda: order.append(
                str(send(family, ui, "later", lock, FakeClock()))
            )
        )
        worker.start()
        time.sleep(0.3)
        assert ui.calls == []
        order.append("first-done")
    worker.join(5)
    assert order == ["first-done", "1"]


# --- command line --------------------------------------------------------------


@dataclass
class FakeDeps:
    store: Store
    run_dir: Path
    probe: FakeProbe
    ui: FakeUI | None = None

    @property
    def last_call(self) -> Path:
        return self.run_dir / "last-call"


def run_cli(
    deps: FakeDeps, *argv: str, stdin: str = ""
) -> tuple[int, list[dict[str, object]]]:
    out = io.BytesIO()
    code = vh.main(
        list(argv),
        vh.Deps(
            run_dir=deps.run_dir,
            profile_root=deps.store.profile.parent,
            home=deps.store.home,
            probe=deps.probe,
            query=deps.store.query,
            ui_factory=lambda: deps.ui if deps.ui else FakeUI(deps.store, "Notes"),
            capture_screen=lambda: b"PNG",
            render_qr=lambda payload: b"QR:" + payload.encode(),
            qr_utf8=lambda payload: "##",
            clock=FakeClock().time,
            sleep=FakeClock().sleep,
        ),
        io.TextIOWrapper(io.BytesIO(stdin.encode()), encoding="utf-8"),
        out,
    )
    lines = [json.loads(line) for line in out.getvalue().decode().splitlines() if line]
    return code, lines


@pytest.fixture
def deps(family: Store, tmp_path: Path) -> FakeDeps:
    run = tmp_path / "run"
    run.mkdir()
    return FakeDeps(family, run, FakeProbe(profile=True, key=True))


def test_every_call_touches_last_call__sleep_idle_stop(deps: FakeDeps) -> None:
    run_cli(deps, "bogus")
    first = deps.last_call.stat().st_mtime_ns
    time.sleep(0.01)
    run_cli(deps, "chats")
    assert deps.last_call.stat().st_mtime_ns > first


def test_read_prints_json_lines_with_text_intact__outcome_forwarded_text_intact(
    deps: FakeDeps,
) -> None:
    text = "Снимки от разходката 🌲"
    deps.store.event(
        13,
        ts=1766312083000,
        contact=1,
        body=text,
        info={"generalFwdInfo": {"num_forwards": 1}},
    )
    code, lines = run_cli(deps, "read", "--chat-id", "13", "--limit", "5")
    assert code == 0
    assert lines == [
        {
            "id": 1,
            "ts": 1766312083000,
            "sender": "Anna Petrova",
            "dir": "in",
            "kind": "text",
            "text": text,
            "forwarded": True,
            "media": None,
        }
    ]


def test_read_output_is_raw_utf8__outcome_forwarded_text_intact(deps: FakeDeps) -> None:
    deps.store.event(13, ts=1, contact=1, body="Здравей")
    out = io.BytesIO()
    vh.main(
        ["read", "--chat-id", "13", "--limit", "1"],
        vh.Deps(
            run_dir=deps.run_dir,
            profile_root=deps.store.profile.parent,
            home=deps.store.home,
            probe=deps.probe,
            query=deps.store.query,
            ui_factory=lambda: FakeUI(deps.store, "Notes"),
            capture_screen=lambda: b"",
            render_qr=lambda p: b"",
            qr_utf8=lambda p: "",
            clock=time.monotonic,
            sleep=time.sleep,
        ),
        io.TextIOWrapper(io.BytesIO(b""), encoding="utf-8"),
        out,
    )
    assert "Здравей".encode() in out.getvalue()


def test_bad_arguments_are_a_json_bad_request__read_last_n_oldest_first(
    deps: FakeDeps,
) -> None:
    assert run_cli(deps, "read", "--chat-id", "13", "--limit", "501") == (
        1,
        [{"error": "bad_request", "message": "--limit must be 1..500"}],
    )
    code, lines = run_cli(deps, "read", "--chat-id", "x")
    assert code == 1 and lines[0]["error"] == "bad_request"


def test_resolve_errors_carry_candidates__read_unknown_chat_lists_names(
    deps: FakeDeps,
) -> None:
    code, lines = run_cli(deps, "resolve", "--name", "zzz")
    assert code == 1
    assert lines[0]["error"] == "no_chat"
    assert lines[0]["candidates"] == ["Ivan", "Anna Petrova", "Family", "Notes"]
    assert run_cli(deps, "resolve", "--name", "notes", "--exact") == (
        0,
        [{"chat_id": 13, "name": "Notes"}],
    )


def test_chats_search_prints_one_line_per_chat__contacts_lists_chats(
    deps: FakeDeps,
) -> None:
    assert run_cli(deps, "chats", "--search", "iv") == (
        0,
        [{"chat_id": 12, "name": "Ivan", "last": 3000}],
    )


def test_read_on_an_unlinked_pod_fails__read_not_linked(deps: FakeDeps) -> None:
    deps.probe.profile = False
    code, lines = run_cli(deps, "read", "--chat-id", "13", "--limit", "5")
    assert (code, lines[0]["error"]) == (1, "not_linked")


def test_read_before_the_key_is_captured_says_starting__sleep_wake_on_call(
    deps: FakeDeps,
) -> None:
    deps.probe.key = False
    code, lines = run_cli(deps, "chats")
    assert (code, lines[0]["error"]) == (1, "starting")


def test_status_qr_carries_the_terminal_rendering__link_shows_qr(
    deps: FakeDeps,
) -> None:
    deps.probe.profile = False
    deps.probe.qr = QR
    assert run_cli(deps, "status") == (0, [{"state": "qr", "qr": QR, "qr_utf8": "##"}])


def test_device_removed_by_the_phone_shows_the_new_qr__link_shows_qr(
    deps: FakeDeps,
) -> None:
    """The old profile folder stays on the volume: status is logged_out and
    link still gets the new code from qr-png."""
    deps.probe.qr = QR
    assert run_cli(deps, "status") == (0, [{"state": "logged_out"}])
    out = io.BytesIO()
    code = vh.main(
        ["qr-png"],
        vh.Deps(
            run_dir=deps.run_dir,
            profile_root=deps.store.profile.parent,
            home=deps.store.home,
            probe=deps.probe,
            query=deps.store.query,
            ui_factory=lambda: FakeUI(deps.store, "Notes"),
            capture_screen=lambda: b"",
            render_qr=lambda payload: b"QR:" + payload.encode(),
            qr_utf8=lambda payload: "",
            clock=time.monotonic,
            sleep=time.sleep,
        ),
        io.TextIOWrapper(io.BytesIO(b""), encoding="utf-8"),
        out,
    )
    assert (code, out.getvalue()) == (0, b"QR:" + QR.encode())


def test_send_reads_json_from_stdin__send_confirmed_in_store(deps: FakeDeps) -> None:
    payload = json.dumps({"chat_id": 13, "text": "hi"})
    assert run_cli(deps, "send", stdin=payload) == (
        0,
        [{"result": "sent", "event_id": 1}],
    )


def test_send_to_an_unknown_chat_id_is_a_bad_request__send_exact_chat(
    deps: FakeDeps,
) -> None:
    code, lines = run_cli(
        deps, "send", stdin=json.dumps({"chat_id": 999, "text": "hi"})
    )
    assert (code, lines[0]["error"]) == (1, "bad_request")
    code, lines = run_cli(deps, "send", stdin="{}")
    assert (code, lines[0]["error"]) == (1, "bad_request")


def test_send_wrong_chat_names_the_open_chat__send_checks_open_chat(
    deps: FakeDeps,
) -> None:
    deps.ui = FakeUI(deps.store, title="Family")
    code, lines = run_cli(deps, "send", stdin=json.dumps({"chat_id": 13, "text": "hi"}))
    assert code == 1
    assert lines[0]["error"] == "wrong_chat" and lines[0]["open"] == "Family"


# --- AT-SPI picks (the pure half of the real ChatUI) --------------------------------

FRAME = vh.A11yItem(
    role="frame", name="Rakuten Viber", x=100, y=50, width=1000, height=700
)


SEARCH = vh.A11yItem(role="entry", name="Search", x=110, y=100, width=200, height=30)
COMPOSER = vh.A11yItem(
    role="entry", name="Type a message", x=500, y=700, width=500, height=30
)


def test_search_box_is_the_editable_named_search__send_checks_open_chat() -> None:
    items = [
        FRAME,
        vh.A11yItem(
            role="push button", name="Search", x=110, y=60, width=20, height=20
        ),
        SEARCH,
        COMPOSER,
    ]
    assert vh.pick_search_box(items) == SEARCH
    assert vh.centre(SEARCH) == (210, 115)
    assert vh.pick_search_box([FRAME]) is None


def test_hidden_or_stale_search_boxes_are_skipped__send_checks_open_chat() -> None:
    """Zero-size, off-window and popup nodes are not Viber's search box."""
    popup = vh.A11yItem(role="frame", name="Viber", x=0, y=0, width=300, height=200)
    items = [
        popup,
        vh.A11yItem(role="entry", name="Search", x=10, y=10, width=100, height=20),
        FRAME,
        vh.A11yItem(role="entry", name="Search", x=110, y=80, width=0, height=0),
        vh.A11yItem(role="entry", name="Search", x=110, y=900, width=200, height=30),
        SEARCH,
    ]
    assert vh.main_frame(items) == FRAME
    assert vh.pick_search_box(items) == SEARCH
    assert vh.pick_search_box(items[:5]) is None


def test_search_box_counts_only_when_focused__send_checks_open_chat() -> None:
    focused = vh.A11yItem(**{**SEARCH.__dict__, "focused": True})
    assert vh.focused_search_box([FRAME, SEARCH, COMPOSER]) is None
    composer_focused = vh.A11yItem(**{**COMPOSER.__dict__, "focused": True})
    assert vh.focused_search_box([FRAME, SEARCH, composer_focused]) is None
    assert vh.focused_search_box([FRAME, focused, COMPOSER]) == focused


def test_main_window_is_the_largest__send_checks_open_chat() -> None:
    assert vh.parse_geometry("WINDOW=7\nX=0\nY=0\nWIDTH=1280\nHEIGHT=800\n") == (
        1280,
        800,
    )
    assert vh.parse_geometry("garbage") == (0, 0)
    assert vh.pick_main_window({"5": (300, 200), "7": (1280, 800), "9": (1, 1)}) == "7"
    assert vh.pick_main_window({"5": (0, 0)}) is None
    assert vh.pick_main_window({}) is None


@dataclass
class FakeScreen:
    """Stands in for xdotool, xclip and AT-SPI: records every command and
    returns AT-SPI snapshots in order (the last one repeats)."""

    snapshots: list[list[vh.A11yItem]]
    commands: list[str] = field(default_factory=list)
    clipboard: list[str] = field(default_factory=list)

    def run(self, cmd: list[str], *, failure: str = "wrong_chat") -> str:
        self.commands.append(" ".join(cmd[1:]))
        if cmd[1] == "search":
            return "5\n7\n"
        if cmd[1] == "getwindowgeometry":
            return (
                "WIDTH=1280\nHEIGHT=800\n"
                if cmd[-1] == "7"
                else "WIDTH=200\nHEIGHT=100\n"
            )
        return ""

    def items(self) -> list[vh.A11yItem]:
        return self.snapshots.pop(0) if len(self.snapshots) > 1 else self.snapshots[0]

    def clip(self, text: str, *, failure: str = "wrong_chat") -> None:
        self.clipboard.append(text)

    def ui(self) -> vh.XdoChatUI:
        return vh.XdoChatUI(
            run=self.run, items=self.items, clip=self.clip, pause=lambda s: None
        )

    def keys(self) -> list[str]:
        return [
            c.removeprefix("key --clearmodifiers ")
            for c in self.commands
            if c.startswith("key")
        ]


def focus(item: vh.A11yItem, text: str = "") -> vh.A11yItem:
    return vh.A11yItem(**{**item.__dict__, "focused": True, "text": text})


def test_open_chat_types_only_into_the_focused_search_box__send_checks_open_chat() -> (
    None
):
    screen = FakeScreen(
        [
            [FRAME, SEARCH, COMPOSER],
            [FRAME, focus(SEARCH), COMPOSER],
            [FRAME, focus(SEARCH, "Notes")],
        ]
    )
    screen.ui().open_chat("Notes")
    assert "windowfocus --sync 7" in screen.commands
    assert "mousemove --sync 210 115 click 1" in screen.commands
    assert screen.clipboard == ["Notes"]
    assert screen.keys() == ["ctrl+a", "ctrl+v", "Down Return"]


def test_click_that_misses_the_search_box_types_nothing__send_checks_open_chat() -> (
    None
):
    """Focus left in another chat's message box: the name and Return would
    otherwise go there as a message."""
    screen = FakeScreen([[FRAME, SEARCH, COMPOSER], [FRAME, SEARCH, focus(COMPOSER)]])
    with pytest.raises(vh.HelperError) as err:
        screen.ui().open_chat("Notes")
    assert err.value.code == "wrong_chat"
    assert screen.keys() == [] and screen.clipboard == []


@pytest.mark.parametrize(
    "after",
    [[FRAME, SEARCH, focus(COMPOSER, "Notes")], [FRAME, focus(SEARCH, "Family")]],
    ids=["focus_moved", "other_text"],
)
def test_name_not_in_the_search_box_presses_no_return__send_checks_open_chat(
    after: list[vh.A11yItem],
) -> None:
    screen = FakeScreen([[FRAME, SEARCH], [FRAME, focus(SEARCH)], after])
    with pytest.raises(vh.HelperError) as err:
        screen.ui().open_chat("Notes")
    assert err.value.code == "wrong_chat"
    assert "Down Return" not in screen.keys()


def test_paste_needs_the_message_box_focused__send_checks_open_chat() -> None:
    screen = FakeScreen([[FRAME, SEARCH, COMPOSER]])
    with pytest.raises(vh.HelperError) as err:
        screen.ui().paste_and_send("hi")
    assert err.value.code == "wrong_chat"
    assert screen.keys() == [] and screen.clipboard == []
    ok = FakeScreen(
        [[FRAME, SEARCH, focus(COMPOSER)], [FRAME, SEARCH, focus(COMPOSER, "hi")]]
    )
    ok.ui().paste_and_send("hi")
    assert ok.clipboard == ["hi"] and ok.keys() == ["ctrl+v", "Return"]


@pytest.mark.parametrize("pasted", ["Notes", "", "hi there"])
def test_box_not_holding_the_approved_text_presses_no_return__send_preview_confirm(
    pasted: str,
) -> None:
    """The paste can land the old clipboard (the chat name) or nothing: the
    box is checked against the approved text and cleared instead of sent."""
    screen = FakeScreen(
        [[FRAME, SEARCH, focus(COMPOSER)], [FRAME, SEARCH, focus(COMPOSER, pasted)]]
    )
    with pytest.raises(vh.HelperError) as err:
        screen.ui().paste_and_send("hi")
    assert err.value.code == "wrong_chat"
    assert "Return" not in screen.keys()
    assert screen.keys()[-2:] == ["ctrl+a", "Delete"]


def test_chat_title_is_the_top_label_right_of_the_chat_list__send_checks_open_chat() -> (
    None
):
    items = [
        FRAME,
        vh.A11yItem(role="label", name="Family", x=120, y=160, width=200, height=20),
        vh.A11yItem(
            role="push button", name="Audio call", x=1000, y=60, width=30, height=30
        ),
        vh.A11yItem(
            role="label", name="last seen today", x=420, y=85, width=200, height=15
        ),
        vh.A11yItem(role="label", name="Notes", x=420, y=62, width=200, height=20),
        vh.A11yItem(role="label", name="hello", x=500, y=400, width=200, height=20),
    ]
    assert vh.pick_chat_title(items) == "Notes"
    assert vh.pick_chat_title([FRAME, items[1]]) is None
    assert vh.pick_chat_title([]) is None


def test_composer_is_the_lowest_editable_right_of_the_chat_list__send_checks_open_chat() -> (
    None
):
    items = [
        FRAME,
        vh.A11yItem(role="entry", name="Search", x=110, y=100, width=200, height=30),
        vh.A11yItem(
            role="entry", name="Search messages", x=500, y=100, width=200, height=30
        ),
        vh.A11yItem(
            role="entry",
            name="Type a message",
            x=500,
            y=700,
            width=500,
            height=30,
            text="draft",
        ),
    ]
    box = vh.pick_composer(items)
    assert box is not None and (box.name, box.text) == ("Type a message", "draft")
    assert vh.pick_composer(items[:3]) is None
    assert vh.pick_composer([]) is None


def test_clipboard_does_not_wait_for_xclip_s_selection_child__send_text_only(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """xclip forks a child that keeps serving the selection and inherits
    stdout and stderr. Waiting on those pipes made every send time out."""
    got = tmp_path / "clipboard"
    fake = tmp_path / "xclip"
    fake.write_text(f"#!/bin/sh\ncat > {got}\n(sleep 5; echo late) &\nexit 0\n")
    fake.chmod(0o755)
    monkeypatch.setenv("PATH", f"{tmp_path}{os.pathsep}{os.environ['PATH']}")
    start = time.monotonic()
    vh.set_clipboard("Привет 👋")
    assert time.monotonic() - start < 3
    assert got.read_text(encoding="utf-8") == "Привет 👋"


# --- store copy ------------------------------------------------------------------------


def _profile(tmp_path: Path) -> Path:
    prof = tmp_path / "prof"
    prof.mkdir()
    (prof / "viber.db").write_bytes(b"db-v1")
    (prof / "viber.db-wal").write_bytes(b"wal-v1")
    return prof


def test_store_copy_retries_when_viber_writes_during_the_copy__read_no_writes(
    tmp_path: Path,
) -> None:
    """A checkpoint between the WAL copy and the DB copy tears the snapshot;
    the copy is taken again until both files held still."""
    prof = _profile(tmp_path)
    calls: list[str] = []

    def copy(src: Path, dst: Path) -> None:
        calls.append(src.name)
        if len(calls) == 1:  # Viber checkpoints while the first WAL copy runs
            (prof / "viber.db").write_bytes(b"db-v2-longer")
        shutil.copyfile(src, dst)

    db = vh._copy_store(prof, tmp_path / "out", copy=copy)
    assert db.read_bytes() == b"db-v2-longer"
    assert calls == ["viber.db-wal", "viber.db", "viber.db-wal", "viber.db"]


def test_store_copy_gives_up_on_a_store_that_never_holds_still__read_no_writes(
    tmp_path: Path,
) -> None:
    prof = _profile(tmp_path)
    n = 0

    def copy(src: Path, dst: Path) -> None:
        nonlocal n
        n += 1
        (prof / "viber.db").write_bytes(b"x" * n)
        shutil.copyfile(src, dst)

    with pytest.raises(vh.HelperError) as err:
        vh._copy_store(prof, tmp_path / "out", copy=copy)
    assert err.value.code == "store_unavailable"
