#!/usr/bin/env python3
"""Fixture test for message_viber.py: build a small 29.5+-shaped export DB and
check that contacts/read render correctly. Prints OK on success, else raises.
Run via: uv run python message_viber_test.py (invoked by TestMessageViberPy)."""
import importlib.util
import io
import os
import sqlite3
import sys
import tempfile
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("mv", os.path.join(HERE, "message_viber.py"))
mv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mv)


def build(path):
    con = sqlite3.connect(path)
    c = con.cursor()
    c.execute("CREATE TABLE Contact(ContactID INTEGER PRIMARY KEY, Name TEXT, Number TEXT, ClientName TEXT)")
    c.execute("CREATE TABLE ChatInfo(ChatID INTEGER PRIMARY KEY, Name TEXT)")
    c.execute("CREATE TABLE ChatRelation(ChatID INTEGER, ContactID INTEGER)")
    c.execute("CREATE TABLE Events(EventID INTEGER PRIMARY KEY, TimeStamp INTEGER, Direction INTEGER, "
              "ChatID INTEGER, ContactID INTEGER, MessageType INTEGER, Body TEXT, Info TEXT, "
              "PayloadPath TEXT, ThumbnailPath TEXT, Duration INTEGER)")
    # me = 1 (number matches VIBER_SELF_NUMBER), peers 2 and 3
    c.executemany("INSERT INTO Contact VALUES(?,?,?,?)", [
        (1, "Me", "+447824102615", ""),
        (2, "Alice", "+359888000111", ""),
        (3, "Bob", "+359888000222", ""),
    ])
    # chat 10 = 1:1 with Alice; chat 20 = group with Alice+Bob
    c.executemany("INSERT INTO ChatInfo VALUES(?,?)", [(10, ""), (20, "Family")])
    c.executemany("INSERT INTO ChatRelation VALUES(?,?)", [
        (10, 1), (10, 2), (20, 1), (20, 2), (20, 3)])
    base = 1_700_000_000_000
    rows = [
        # EventID, ts, dir, chat, author, type, body, info, payload, thumb, dur
        (1, base + 1000, 0, 10, 2, 1, "Hi there", None, None, None, None),
        (2, base + 2000, 1, 10, 1, 1, "Hello Alice", None, None, None, None),
        (3, base + 3000, 0, 10, 2, 2, "", None, r"C:\pics\x.jpg", None, None),           # photo
        (4, base + 4000, 0, 10, 2, 11, "", None, r"C:\ViberDownloads\PTT\v.m4a", None, 5000),  # voice
        (5, base + 5000, 0, 20, 3, 1, "Group hi", None, None, None, None),
        (6, base + 6000, 1, 20, 1, 1, "Group reply", None, None, None, None),
    ]
    c.executemany("INSERT INTO Events VALUES(?,?,?,?,?,?,?,?,?,?,?)", rows)
    con.commit()
    con.close()


def capture(fn, *a):
    buf = io.StringIO()
    with redirect_stdout(buf):
        fn(*a)
    return buf.getvalue()


def main():
    os.environ["VIBER_SELF_NUMBER"] = "447824102615"
    d = tempfile.mkdtemp()
    db = os.path.join(d, "viber_export.db")
    build(db)

    contacts = capture(mv.cmd_contacts, db, "")
    assert "[1:1] Alice" in contacts, contacts
    assert "[group] Family" in contacts, contacts

    one = capture(mv.cmd_read, db, "Alice", 20)
    assert "--- Alice" in one, one
    assert "Alice: Hi there" in one, one
    assert "Me: Hello Alice" in one, one
    assert "[photo]" in one, one
    assert "[voice message]" in one, one

    grp = capture(mv.cmd_read, db, "Family", 20)
    assert "Bob: Group hi" in grp, grp
    assert "Me: Group reply" in grp, grp

    # substring resolution picks the group
    search = capture(mv.cmd_contacts, db, "fam")
    assert "Family" in search and "Alice" not in search, search

    print("OK")


if __name__ == "__main__":
    try:
        main()
    except AssertionError as e:
        print("FAIL:", e, file=sys.stderr)
        sys.exit(1)
