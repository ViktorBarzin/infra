#!/usr/bin/env python3
"""Read Viber messages from a plaintext export DB produced on the Viber host.

Read-only. The DB is created on the Windows box that runs Viber Desktop (the
frida live-export, see message_viber_sync.py) and synced here; this helper only
reads it. Actions:

  contacts        list chats, most recent first
  read --to NAME  print the last N messages of one chat, oldest first

Output mirrors `homelab message read` on the other platforms: one line per
message, `[YYYY-MM-DD HH:MM] who: text`, with media/sticker/voice/link/reaction
rendered as a short tag rather than a path.

Message-type and direction semantics come from the ViberPC-Export project and
were confirmed against real data:
  Direction 0 = received (IN), 1 = sent (OUT)
  MessageType 0/1 text, 2 image, 3 video, 4 sticker (id in Body), 9 link,
              11 file (voice notes are files under a \\PTT\\ folder)
  Events.ContactID is the author; the peer/group is computed from ChatRelation.
"""
import argparse
import json
import os
import sqlite3
import sys
import unicodedata
from datetime import datetime

MEDIA_KIND = {2: "image", 3: "video", 11: "file"}
AUDIO_EXT = {".m4a", ".mp3", ".aac", ".ogg", ".opus", ".wav", ".amr"}
REACTION_EMOJI = {
    "1": "\U0001F44D", "2": "\u2764\ufe0f", "3": "\U0001F602",
    "4": "\U0001F62E", "5": "\U0001F622", "6": "\U0001F621", "7": "\U0001F44E",
}


def clean(s):
    """Drop Unicode format/bidi control chars Viber embeds in names."""
    if not s:
        return ""
    return "".join(ch for ch in s if unicodedata.category(ch) != "Cf").strip()


def fmt(ms):
    try:
        return datetime.fromtimestamp(ms / 1000).strftime("%Y-%m-%d %H:%M")
    except Exception:
        return str(ms)


def parse_info(raw):
    if not raw:
        return {}
    try:
        v = json.loads(raw)
        return v if isinstance(v, dict) else {}
    except Exception:
        return {}


def is_voice(p):
    if not p:
        return False
    low = p.replace("\\", "/").lower()
    return "/ptt/" in low and os.path.splitext(low)[1] in AUDIO_EXT


def describe(row):
    """One-line body for a message row, or None to skip (bare reaction tokens)."""
    mtype = row["MessageType"]
    body = (row["Body"] or "").strip()
    info = parse_info(row["Info"])
    payload = (row["PayloadPath"] or "").strip()

    if mtype == 4 and body and body not in ("0", ""):
        return "[sticker]"
    if mtype == 9:
        url = (info.get("URL") or body).strip()
        title = (info.get("Title") or "").strip()
        return f"[link] {url}" + (f" \u2014 {title}" if title else "")
    if payload or mtype in MEDIA_KIND:
        kind = MEDIA_KIND.get(mtype, "file")
        if kind == "file" and is_voice(payload):
            return "[voice message]"
        tag = {"image": "[photo]", "video": "[video]", "file": "[file]"}[kind]
        return f"{tag} {body}".strip()
    one = info.get("1on1reactions")
    if isinstance(one, dict):
        rid = one.get("reaction") or one.get("reaction_v1")
        e = REACTION_EMOJI.get(str(rid))
        return f"[reacted {e}]" if e else "[reaction removed]"
    if mtype == 0 and body.isdigit() and len(body) >= 16:
        return None
    if body:
        return body
    return None


def self_number():
    """The account's own Viber number, used to tell 1:1 chats from groups.
    From $VIBER_SELF_NUMBER, else a self_number.txt next to the DB."""
    n = os.environ.get("VIBER_SELF_NUMBER", "").strip()
    if n:
        return n
    side = os.path.join(os.path.dirname(os.environ.get("VIBER_DB", "")), "self_number.txt")
    if os.path.exists(side):
        return open(side, encoding="utf-8").read().strip()
    return ""


def load(db):
    con = sqlite3.connect(db)
    con.row_factory = sqlite3.Row
    c = con.cursor()
    contacts = {
        r["ContactID"]: (clean(r["Name"]), clean(r["Number"] or ""), clean(r["ClientName"] or ""))
        for r in c.execute("SELECT ContactID,Name,Number,ClientName FROM Contact")
    }
    chatinfo = {r["ChatID"]: clean(r["Name"] or "") for r in c.execute("SELECT ChatID,Name FROM ChatInfo")}
    chatrel = {}
    for r in c.execute("SELECT ChatID,ContactID FROM ChatRelation"):
        chatrel.setdefault(r["ChatID"], []).append(r["ContactID"])
    sn = self_number()
    selfids = {cid for cid, (nm, num, cl) in contacts.items() if num and sn and sn in num}
    return con, contacts, chatinfo, chatrel, selfids


def clabel(contacts, cid):
    ct = contacts.get(cid)
    if not ct:
        return None
    nm, num, cl = ct
    nm = nm or cl
    return nm or num or None


def chat_label(contacts, chatinfo, chatrel, selfids, chat):
    members = [m for m in chatrel.get(chat, []) if m]
    non_self = [m for m in members if m not in selfids]
    name = chatinfo.get(chat) or ""
    if len(non_self) > 1:
        return (name or "(group)"), True
    if len(non_self) == 1:
        return (clabel(contacts, non_self[0]) or name or f"ChatID={chat}"), False
    return (name or f"ChatID={chat}"), False


def cmd_contacts(db, search):
    con, contacts, chatinfo, chatrel, selfids = load(db)
    rows = con.execute(
        "SELECT ChatID, COUNT(*) n, MAX(TimeStamp) last FROM Events GROUP BY ChatID"
    ).fetchall()
    items = []
    for r in rows:
        label, grp = chat_label(contacts, chatinfo, chatrel, selfids, r["ChatID"])
        items.append((r["last"] or 0, label, grp, r["n"]))
    items.sort(reverse=True)
    for last, label, grp, n in items:
        if search and search.lower() not in label.lower():
            continue
        tag = "group" if grp else "1:1"
        print(f"{fmt(last)}  [{tag}] {label}  ({n})")


def resolve_chat(con, contacts, chatinfo, chatrel, selfids, to):
    cand = {}
    for row in con.execute("SELECT DISTINCT ChatID FROM Events"):
        chat = row["ChatID"]
        label, _ = chat_label(contacts, chatinfo, chatrel, selfids, chat)
        cand[chat] = label
    exact = [cid for cid, l in cand.items() if l.lower() == to.lower()]
    match = exact or [cid for cid, l in cand.items() if to.lower() in l.lower()]
    if not match:
        print(f"no chat matches {to!r}. Known chats:", file=sys.stderr)
        for cid, l in sorted(cand.items(), key=lambda kv: -kv[0]):
            print("  " + l, file=sys.stderr)
        sys.exit(2)
    if len(match) > 1:
        print(f"{to!r} is ambiguous: " + ", ".join(cand[m] for m in match), file=sys.stderr)
        sys.exit(2)
    return match[0]


def cmd_read(db, to, limit):
    con, contacts, chatinfo, chatrel, selfids = load(db)
    chat = resolve_chat(con, contacts, chatinfo, chatrel, selfids, to)
    label, _ = chat_label(contacts, chatinfo, chatrel, selfids, chat)
    rows = con.execute(
        "SELECT * FROM Events WHERE ChatID=? AND MessageType IS NOT NULL "
        "ORDER BY TimeStamp DESC LIMIT ?",
        (chat, limit),
    ).fetchall()
    rows = list(reversed(rows))
    print(f"--- {label} (last {len(rows)}) ---")
    for r in rows:
        txt = describe(r)
        if txt is None:
            continue
        who = "Me" if r["Direction"] == 1 else (clabel(contacts, r["ContactID"]) or "?")
        print(f"[{fmt(r['TimeStamp'])}] {who}: {txt}")


def main():
    ap = argparse.ArgumentParser(description="Read a Viber export DB (read-only)")
    ap.add_argument("action", choices=["contacts", "read"])
    ap.add_argument("--db", required=True)
    ap.add_argument("--to", default="")
    ap.add_argument("--search", default="")
    ap.add_argument("--limit", type=int, default=20)
    a = ap.parse_args()
    if not os.path.exists(a.db):
        print(f"no Viber export at {a.db}; run `homelab message viber-sync` first", file=sys.stderr)
        sys.exit(2)
    os.environ.setdefault("VIBER_DB", a.db)
    if a.action == "contacts":
        cmd_contacts(a.db, a.search)
    else:
        if not a.to:
            print("read requires --to <chat>", file=sys.stderr)
            sys.exit(2)
        cmd_read(a.db, a.to, a.limit)


if __name__ == "__main__":
    main()
