"""Tests for send_later.py. Each docstring starts with the spec ID it covers (specs/011-send-later)."""

import email
import email.policy
import imaplib
import os
import re
import smtplib
import tracemalloc
import unittest
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from email.message import EmailMessage
from unittest import mock

import send_later as sl

UTC = timezone.utc
MONDAY = datetime(2026, 12, 28, 14, 5, tzinfo=UTC)
PASSWORD = "hunter2-very-secret"
FOLDER = "Send Later"
FAILED = "Send Later/Failed"


def mail(subject, to="alice@example.com", cc=None, bcc=None, frm="me@viktorbarzin.me",
         body="Hello there.\n", attachment=None, extra=None):
    msg = EmailMessage()
    msg["From"] = frm
    msg["To"] = to
    if cc:
        msg["Cc"] = cc
    if bcc:
        msg["Bcc"] = bcc
    msg["Subject"] = subject
    msg["Date"] = "Sun, 27 Dec 2026 10:00:00 +0000"
    msg["Message-ID"] = "<draft-1@viktorbarzin.me>"
    for name, value in (extra or {}).items():
        msg[name] = value
    msg.set_content(body)
    if attachment:
        msg.add_attachment(attachment, maintype="application", subtype="octet-stream", filename="a.bin")
    return msg.as_bytes(policy=email.policy.SMTP)


def parse(raw):
    return email.message_from_bytes(raw, policy=email.policy.default)


def body_of(raw):
    return re.split(rb"\r\n\r\n", raw, maxsplit=1)[1]


class Clock:
    def __init__(self, now):
        self.now = now

    def __call__(self):
        return self.now

    def advance(self, seconds):
        self.now += timedelta(seconds=seconds)


class Stop(BaseException):
    pass


class Msg:
    def __init__(self, uid, raw, flags, internaldate):
        self.uid, self.raw, self.flags, self.internaldate = uid, raw, set(flags), internaldate


def unquote(name):
    if isinstance(name, bytes):
        name = name.decode()
    if len(name) >= 2 and name[0] == name[-1] == '"':
        return name[1:-1].replace('\\"', '"').replace("\\\\", "\\")
    return name


def flag_list(text):
    return [f for f in unquote(text).strip("()").split() if f]


class FakeIMAP:
    """In-memory IMAP server speaking imaplib.IMAP4's method-level API and return shapes."""

    def __init__(self, clock, folders=("INBOX", "Drafts", "Sent", FOLDER, FAILED),
                 capabilities=("IMAP4REV1", "IDLE", "UIDPLUS", "MOVE"), keepalive=None):
        self.clock = clock
        self.folders = {name: {} for name in folders}
        # Like Dovecot: the greeting lists only what works before LOGIN; UIDPLUS and MOVE appear after it.
        # self.capabilities is imaplib's attribute, the client's view, which login() leaves as it was.
        self.server_capabilities = tuple(capabilities)
        self.capabilities = ("IMAP4REV1", "IDLE", "AUTH=PLAIN")
        self.logged_in = False
        # Seconds between "* OK Still here" during IDLE (Dovecot's imap_idle_notify_interval is 2 minutes).
        self.keepalive = keepalive
        self.attrs = {"Sent": ["\\Sent"]}
        self.subscribed = set()
        self.created = []
        self.selected = None
        self.untagged_responses = {}
        self.next_uid = 100
        self.commands = []
        self.idle_durations = []
        self.events = []
        self.stop_at = None
        self.refuse_append = set()
        self.on_search = None
        self.logins = []
        self.full_fetches = 0

    def put(self, folder, raw, flags=("\\Seen", "\\Draft"), internaldate='"27-Dec-2026 10:00:00 +0000"'):
        self.next_uid += 1
        self.folders[folder][self.next_uid] = Msg(self.next_uid, imaplib.MapCRLF.sub(b"\r\n", raw), flags, internaldate)
        return self.next_uid

    def messages(self, folder):
        return [self.folders[folder][uid] for uid in sorted(self.folders[folder])]

    def login(self, user, password):
        self.logins.append(user)
        self.logged_in = True
        return "OK", [b"Logged in"]

    def capability(self):
        caps = self.server_capabilities if self.logged_in else self.capabilities
        return "OK", [" ".join(caps).encode()]

    def logout(self):
        return "BYE", [b"bye"]

    def select(self, mailbox, readonly=False):
        name = unquote(mailbox)
        self.commands.append(("EXAMINE" if readonly else "SELECT", name))
        if name not in self.folders:
            return "NO", [b"Mailbox doesn't exist"]
        self.selected = name
        self.untagged_responses = {"EXISTS": [str(len(self.folders[name])).encode()], "RECENT": [b"0"]}
        return "OK", [str(len(self.folders[name])).encode()]

    def list(self, directory='""', pattern="*"):
        lines = []
        for name in self.folders:
            attrs = " ".join(["\\HasNoChildren"] + self.attrs.get(name, []))
            lines.append(f'({attrs}) "/" "{name}"'.encode())
        return "OK", lines

    def create(self, mailbox):
        name = unquote(mailbox)
        self.commands.append(("CREATE", name))
        if name in self.folders:
            return "NO", [b"[ALREADYEXISTS] Mailbox already exists"]
        self.folders[name] = {}
        self.created.append(name)
        return "OK", [b"Create completed."]

    def subscribe(self, mailbox):
        self.subscribed.add(unquote(mailbox))
        return "OK", [b"Subscribe completed."]

    def append(self, mailbox, flags, date_time, message):
        name = unquote(mailbox)
        self.commands.append(("APPEND", name))
        if name in self.refuse_append or name not in self.folders:
            return "NO", [b"[TRYCREATE] Mailbox doesn't exist"]
        uid = self.put(name, message, flag_list(flags or "()"), date_time)
        if name == self.selected:
            self.untagged_responses.setdefault("EXISTS", []).append(str(len(self.folders[name])).encode())
        return "OK", [f"[APPENDUID 1 {uid}] Append completed.".encode()]

    def _uids(self, uidset):
        return [int(u) for u in str(uidset).split(",")]

    def _fetch_item(self, msg, parts):
        meta = (f'{msg.uid} (UID {msg.uid} FLAGS ({" ".join(sorted(msg.flags))}) INTERNALDATE {msg.internaldate} '
                f'RFC822.SIZE {len(msg.raw)} ')
        match = re.search(r"BODY\.PEEK\[HEADER\.FIELDS \(([^)]*)\)\]", parts)
        if match:
            wanted = {n.lower() for n in match.group(1).split()}
            head = msg.raw.split(b"\r\n\r\n", 1)[0]
            fields = re.split(rb"\r\n(?![ \t])", head)
            literal = b"".join(f + b"\r\n" for f in fields if f.split(b":", 1)[0].decode().lower() in wanted) + b"\r\n"
            meta += f"BODY[HEADER.FIELDS ({match.group(1)})] {{{len(literal)}}}"
        else:
            self.full_fetches += 1
            literal = msg.raw
            meta += f"BODY[] {{{len(literal)}}}"
        return (meta.encode(), literal)

    def uid(self, command, *args):
        command = command.upper()
        box = self.folders[self.selected]
        self.commands.append(("UID " + command, self.selected))
        if command == "SEARCH":
            uids = [u for u in sorted(box) if "\\Deleted" not in box[u].flags or "ALL" in args]
            if self.on_search and self.selected == FOLDER:
                hook, self.on_search = self.on_search, None
                hook()
            return "OK", [" ".join(map(str, uids)).encode()]
        if command == "FETCH":
            uidset, parts = args
            data = []
            for u in self._uids(uidset):
                if u in box:
                    data += [self._fetch_item(box[u], parts), b")"]
            return "OK", data or [None]
        if command == "STORE":
            uidset, op, flags = args
            for u in self._uids(uidset):
                if u in box:
                    if op.startswith("+"):
                        box[u].flags |= set(flag_list(flags))
                    else:
                        box[u].flags -= set(flag_list(flags))
            return "OK", [None]
        if command == "COPY":
            uidset, mailbox = args
            for u in self._uids(uidset):
                if u in box:
                    self.put(unquote(mailbox), box[u].raw, box[u].flags, box[u].internaldate)
            return "OK", [None]
        if command == "MOVE":
            if "MOVE" not in self.server_capabilities:
                raise imaplib.IMAP4.error("UID MOVE needs MOVE")
            uidset, mailbox = args
            for u in self._uids(uidset):
                if u in box:
                    self.put(unquote(mailbox), box[u].raw, box[u].flags, box[u].internaldate)
                    del box[u]
            return "OK", [None]
        if command == "EXPUNGE":
            if "UIDPLUS" not in self.server_capabilities:
                raise imaplib.IMAP4.error("UID EXPUNGE needs UIDPLUS")
            for u in self._uids(args[0]):
                if u in box and "\\Deleted" in box[u].flags:
                    del box[u]
            return "OK", [None]
        raise AssertionError(f"unexpected UID {command}")

    def expunge(self):
        self.commands.append(("EXPUNGE", self.selected))
        box = self.folders[self.selected]
        for u in [u for u, m in box.items() if "\\Deleted" in m.flags]:
            del box[u]
        return "OK", [None]

    def idle(self, duration=None):
        return FakeIdler(self, duration)


class FakeIdler:
    def __init__(self, imap, duration):
        self.imap, self.duration, self.done = imap, duration, False

    def __enter__(self):
        imap = self.imap
        if imap.stop_at is not None and imap.clock() >= imap.stop_at:
            raise Stop
        imap.idle_durations.append(self.duration)
        imap.commands.append(("IDLE", imap.selected))
        self.deadline = imap.clock() + timedelta(seconds=self.duration)
        return self

    def __exit__(self, *exc):
        return False

    def __iter__(self):
        return self

    def __next__(self):
        if self.done:
            raise StopIteration
        imap = self.imap
        deadline = self.deadline
        limit = deadline if imap.stop_at is None else min(deadline, imap.stop_at)
        due = [e for e in imap.events if e[0] <= limit]
        tick = imap.clock() + timedelta(seconds=imap.keepalive) if imap.keepalive else None
        if due and (tick is None or min(e[0] for e in due) <= tick):
            self.done = True
            event = min(due, key=lambda e: e[0])
            imap.events.remove(event)
            imap.clock.now = max(imap.clock(), event[0])
            event[1]()
            return "EXISTS", [b"1"]
        if tick is not None and tick < limit:
            imap.clock.now = tick
            return "OK", [b"Still here"]
        if imap.stop_at is not None and deadline > imap.stop_at:
            imap.clock.now = imap.stop_at
            raise Stop
        imap.clock.now = deadline
        raise StopIteration


class FakeSMTP:
    def __init__(self):
        self.sent = []
        self.connects = 0
        self.connect_errors = []
        self.send_errors = []
        self.refused = {}

    def connect(self):
        self.connects += 1
        if self.connect_errors:
            raise self.connect_errors.pop(0)
        return self

    def sendmail(self, from_addr, to_addrs, msg):
        if self.send_errors:
            raise self.send_errors.pop(0)
        self.sent.append((from_addr, list(to_addrs), msg))
        return dict(self.refused)

    def quit(self):
        return 221, b"bye"


class Harness:
    def __init__(self, now=MONDAY, **imap_kwargs):
        self.clock = Clock(now)
        self.imap = FakeIMAP(self.clock, **imap_kwargs)
        self.smtp = FakeSMTP()
        self.logs = []
        self.sleeps = []
        self.imap_connect_errors = []
        self.metrics = sl.Metrics(started=now.timestamp())
        self.config = sl.Config(host="mail.viktorbarzin.me", user="me@viktorbarzin.me", password=PASSWORD,
                                folder=FOLDER, failed_folder=FAILED, metrics_port=0)

    def connect_imap(self):
        if self.imap_connect_errors:
            raise self.imap_connect_errors.pop(0)
        self.imap.logged_in = False
        with mock.patch.object(sl.imaplib, "IMAP4_SSL", return_value=self.imap):
            return sl.connect_imap(self.config)

    def sleep(self, seconds):
        self.sleeps.append(seconds)
        self.clock.advance(seconds)

    def run_until(self, until):
        self.imap.stop_at = until
        with self.assertRaisesStop():
            sl.run(self.config, self.metrics, connect_imap=self.connect_imap, connect_smtp=self.smtp.connect,
                   clock=self.clock, sleep=self.sleep, log=self.logs.append)

    class assertRaisesStop:
        def __enter__(self):
            return self

        def __exit__(self, exc_type, exc, tb):
            if exc_type is not Stop:
                raise AssertionError(f"run() ended with {exc_type}: {exc}")
            return True

    def queue(self):
        return self.imap.messages(FOLDER)

    def failed(self):
        return self.imap.messages(FAILED)

    def sent_folder(self):
        return self.imap.messages("Sent")


def at(*args):
    return datetime(*args, tzinfo=UTC)


class ParseSubjectTests(unittest.TestCase):
    def test_absolute(self):
        """time.absolute: YYYY-MM-DD HH:MM <zone> is that local time in that zone."""
        p = sl.parse_subject("2026-12-29 09:00 Europe/Sofia Hello", MONDAY)
        self.assertEqual(p, sl.Parsed(at(2026, 12, 29, 7, 0), "Europe/Sofia", "Hello", True))

    def test_day_word_tomorrow(self):
        """time.day-words: tomorrow HH:MM <zone> is that time on the next day in that zone (US2-AS1)."""
        p = sl.parse_subject("tomorrow 09:00 London Hello", MONDAY)
        self.assertEqual(p, sl.Parsed(at(2026, 12, 29, 9, 0), "Europe/London", "Hello", False))

    def test_day_word_today(self):
        """time.day-words: today HH:MM <zone> is today in that zone."""
        p = sl.parse_subject("today 18:00 Europe/Sofia x", MONDAY)
        self.assertEqual(p.send_at, at(2026, 12, 28, 16, 0))

    def test_day_word_today_is_the_zones_today(self):
        """time.day-words: 'today' is the date in the written zone, not in UTC."""
        p = sl.parse_subject("today 09:00 Pacific/Auckland x", at(2026, 12, 28, 23, 0))
        self.assertEqual(p.send_at, at(2026, 12, 28, 20, 0))

    def test_weekday_next_occurrence(self):
        """time.day-words: a weekday is its next occurrence after today, never today (US2-AS2)."""
        self.assertEqual(sl.parse_subject("mon 08:30 +02:00 Hi", MONDAY).send_at, at(2027, 1, 4, 6, 30))
        self.assertEqual(sl.parse_subject("tue 08:30 +02:00 Hi", MONDAY).send_at, at(2026, 12, 29, 6, 30))
        self.assertEqual(sl.parse_subject("sun 08:30 UTC Hi", MONDAY).send_at, at(2027, 1, 3, 8, 30))

    def test_relative(self):
        """time.relative: in <N>m/h/d is that long after first sight, no zone needed (US2-AS3)."""
        self.assertEqual(sl.parse_subject("in 2h Hi", MONDAY), sl.Parsed(at(2026, 12, 28, 16, 5), "UTC", "Hi", False))
        self.assertEqual(sl.parse_subject("in 90m Hi", MONDAY).send_at, at(2026, 12, 28, 15, 35))
        self.assertEqual(sl.parse_subject("in 3d Hi", MONDAY).send_at, at(2026, 12, 31, 14, 5))

    def test_relative_zero_or_negative_is_unreadable(self):
        """time.relative: in 0m or a negative number is 'unreadable time' (edge case)."""
        for subject in ("in 0m x", "in -1h x", "in 0d", "in 2w x", "in 1.5h x"):
            self.assertEqual(sl.parse_subject(subject, MONDAY), sl.Fail("unreadable time"), subject)

    def test_case_insensitive(self):
        """time.case-insensitive: day words, units and zone names match regardless of case."""
        self.assertEqual(sl.parse_subject("TOMORROW 09:00 lONDON Hi", MONDAY).zone, "Europe/London")
        self.assertEqual(sl.parse_subject("In 2H Hi", MONDAY).send_at, at(2026, 12, 28, 16, 5))
        self.assertEqual(sl.parse_subject("MON 08:30 europe/sofia Hi", MONDAY).zone, "Europe/Sofia")
        self.assertEqual(sl.parse_subject("2026-12-29 09:00 utc Hi", MONDAY).zone, "UTC")

    def test_zone_forms(self):
        """zone.forms: IANA name, unique last part of one, or a UTC offset."""
        self.assertEqual(sl.parse_subject("2026-12-29 09:00 Europe/Sofia x", MONDAY).zone, "Europe/Sofia")
        self.assertEqual(sl.parse_subject("2026-12-29 09:00 Sofia x", MONDAY).zone, "Europe/Sofia")
        self.assertEqual(sl.parse_subject("2026-12-29 09:00 New_York x", MONDAY).zone, "America/New_York")
        p = sl.parse_subject("2026-12-29 09:00 -05:30 x", MONDAY)
        self.assertEqual((p.zone, p.send_at), ("-05:30", at(2026, 12, 29, 14, 30)))

    def test_zone_unknown(self):
        """zone.forms: an IANA-like name or offset that does not resolve is an unknown zone."""
        for subject in ("2026-12-29 09:00 Europe/Atlantis x", "2026-12-29 09:00 +25:00 x", "tomorrow 09:00 +0200 x"):
            self.assertEqual(sl.parse_subject(subject, MONDAY), sl.Fail("unknown zone"), subject)

    def test_zone_ambiguous(self):
        """zone.forms: a city matching more than one IANA name is an ambiguous zone."""
        self.assertEqual(sl.parse_subject("2026-12-29 09:00 Nicosia x", MONDAY), sl.Fail("ambiguous zone"))
        index = sl.ZoneIndex(["Europe/Foo", "Asia/Foo", "Europe/Bar"])
        self.assertEqual(index.resolve("foo"), sl.Fail("ambiguous zone"))
        self.assertEqual(index.resolve("BAR"), "Europe/Bar")

    def test_zone_required(self):
        """zone.required: an absolute or day-word time with nothing after it fails with 'missing zone' (US3-AS1)."""
        for subject in ("2026-12-29 09:00", "mon 10:00", "tomorrow 09:00 "):
            self.assertEqual(sl.parse_subject(subject, MONDAY), sl.Fail("missing zone"), subject)

    def test_zone_missing_or_unknown(self):
        """zone.required zone.forms: a word after the time that is no zone and has no '/' may be a mistyped zone
        or the subject's first word, so the reason is 'missing or unknown zone' (US3-AS1)."""
        for subject in ("2026-12-29 09:00 Hello", "tomorrow 09:00 Hello", "mon 10:00 Sofiaa x", "today 08:00 Londn"):
            self.assertEqual(sl.parse_subject(subject, MONDAY), sl.Fail("missing or unknown zone"), subject)

    def test_no_time(self):
        """fail.moves-to-failed: a subject with no time at the start fails with 'no time'."""
        for subject in ("Hello", "", "Re: tomorrow 09:00 London", "in the morning"):
            self.assertEqual(sl.parse_subject(subject, MONDAY), sl.Fail("no time"), subject)

    def test_unreadable_time(self):
        """fail.moves-to-failed: a time-like start that does not match is 'unreadable time' (US3-AS1)."""
        for subject in ("09:00 Hello", "2026-13-01 09:00 UTC x", "2026-02-30 09:00 UTC x",
                        "tomorrow 24:00 UTC x", "tomorrow 09:60 UTC x", "2026-12-29 9.00 UTC x", "monday 09:00 UTC x"):
            self.assertEqual(sl.parse_subject(subject, MONDAY), sl.Fail("unreadable time"), subject)

    def test_out_of_range_time_is_unreadable(self):
        """fail.moves-to-failed: a time past the calendar's range is 'unreadable time', not a crash."""
        for subject in ("in 9999999d Hi", "in 99999999999999999999m Hi",
                        "9999-12-31 23:30 -05:00 Hi", "0001-01-01 00:30 +05:00 Hi"):
            self.assertEqual(sl.parse_subject(subject, MONDAY), sl.Fail("unreadable time"), subject)

    def test_grammar_examples(self):
        """rewrite.exact-time: the examples table in contracts/subject-grammar.md."""
        table = [
            ("2026-12-29 09:00 Europe/Sofia Hello", "2026-12-29 09:00 Europe/Sofia Hello"),
            ("tomorrow 09:00 London Hello", "2026-12-29 09:00 Europe/London Hello"),
            ("mon 08:30 +02:00 Hi", "2027-01-04 08:30 +02:00 Hi"),
            ("in 2h Hi", "2026-12-28 16:05 UTC Hi"),
            ("09:00 Hello", sl.Fail("unreadable time")),
            ("2026-12-29 09:00 Hello", sl.Fail("missing or unknown zone")),
            ("Hello", sl.Fail("no time")),
        ]
        for typed, expected in table:
            p = sl.parse_subject(typed, MONDAY)
            got = p if isinstance(p, sl.Fail) else p.subject
            self.assertEqual(got, expected, typed)

    def test_rest_kept_as_written(self):
        """send.strips-time: the rest of the subject is kept as written and may be empty."""
        self.assertEqual(sl.parse_subject("in 2h", MONDAY).rest, "")
        self.assertEqual(sl.parse_subject("in  2h   Hi  there", MONDAY).rest, "Hi  there")
        self.assertEqual(sl.parse_subject("in  2h   Hi", MONDAY).subject, "2026-12-28 16:05 UTC Hi")

    def test_exact_form_only_when_canonical(self):
        """rewrite.exact-time: only the canonical form counts as exact; others are rewritten to it."""
        self.assertTrue(sl.parse_subject("2026-12-29 09:00 UTC x", MONDAY).exact)
        self.assertTrue(sl.parse_subject("2026-12-29 09:00 +02:00", MONDAY).exact)
        self.assertFalse(sl.parse_subject("2026-12-29 09:00 Sofia x", MONDAY).exact)
        self.assertFalse(sl.parse_subject("2026-12-29 9:00 UTC x", MONDAY).exact)
        self.assertFalse(sl.parse_subject("2026-12-29  09:00 UTC x", MONDAY).exact)

    def test_dst_gap(self):
        """edge DST: a time in the spring gap resolves by the zone's rules and the rewrite shows the result."""
        p = sl.parse_subject("2027-03-28 01:30 Europe/London x", MONDAY)
        self.assertEqual(p.send_at, at(2027, 3, 28, 1, 30))
        self.assertEqual(p.subject, "2027-03-28 02:30 Europe/London x")
        self.assertFalse(p.exact)

    def test_dst_repeat(self):
        """edge DST: a repeated autumn time takes its first occurrence and stays as written."""
        p = sl.parse_subject("2027-10-31 01:30 Europe/London x", MONDAY)
        self.assertEqual(p.send_at, at(2027, 10, 31, 0, 30))
        self.assertTrue(p.exact)

    def test_summer_offset(self):
        """time.absolute: summer time applies on summer dates."""
        self.assertEqual(sl.parse_subject("2027-07-01 09:00 London x", MONDAY).send_at, at(2027, 7, 1, 8, 0))

    def test_format_exact(self):
        """rewrite.exact-time: format_exact writes YYYY-MM-DD HH:MM <zone> in the zone's local time."""
        self.assertEqual(sl.format_exact(at(2026, 12, 29, 7, 0), "Europe/Sofia"), "2026-12-29 09:00 Europe/Sofia")
        self.assertEqual(sl.format_exact(at(2026, 12, 29, 7, 0), "+02:00"), "2026-12-29 09:00 +02:00")
        self.assertEqual(sl.format_exact(at(2026, 12, 29, 7, 0, 59), "UTC"), "2026-12-29 07:00 UTC")


class DecideTests(unittest.TestCase):
    def test_rewrite_on_first_sight(self):
        """rewrite.exact-time: a new message in a short form is rewritten to the exact time."""
        self.assertEqual(sl.decide("in 2h Hi", set(), MONDAY), sl.Rewrite("2026-12-28 16:05 UTC Hi"))

    def test_exact_form_left_alone(self):
        """rewrite.exact-time: a subject already in exact form is not rewritten (US2-AS4)."""
        self.assertEqual(sl.decide("2026-12-29 09:00 Europe/Sofia Hello", set(), MONDAY), sl.Wait(at(2026, 12, 29, 7, 0)))

    def test_seen_message_not_rewritten(self):
        """rewrite.exact-time: a message carrying $SendLaterSeen keeps its first resolution."""
        self.assertEqual(sl.decide("2026-12-28 16:05 UTC Hi", {sl.SEEN}, MONDAY + timedelta(hours=1)),
                         sl.Wait(at(2026, 12, 28, 16, 5)))
        self.assertEqual(sl.decide("2026-12-29 9:00 UTC x", {sl.SEEN}, MONDAY), sl.Wait(at(2026, 12, 29, 9, 0)))

    def test_late_within_sixty_minutes_sends(self):
        """late.sixty-minutes: up to 60 minutes late sends at once (US3-AS3)."""
        self.assertEqual(sl.decide("2026-12-28 13:45 UTC x", set(), MONDAY), sl.Send("x"))
        self.assertEqual(sl.decide("2026-12-28 13:05 UTC x", set(), MONDAY), sl.Send("x"))
        self.assertEqual(sl.decide("2026-12-28 14:05 UTC x", set(), MONDAY), sl.Send("x"))

    def test_late_over_sixty_minutes_fails(self):
        """late.sixty-minutes: more than 60 minutes late is a failure (US3-AS2)."""
        self.assertEqual(sl.decide("2026-12-28 12:05 UTC x", set(), MONDAY), sl.Fail("more than 60 minutes late"))
        self.assertEqual(sl.decide("2026-12-28 13:04 UTC x", set(), MONDAY), sl.Fail("more than 60 minutes late"))

    def test_today_already_passed(self):
        """edge today-passed: a day word time already passed today follows the 60-minute rule."""
        ten = at(2026, 12, 28, 10, 0)
        self.assertEqual(sl.decide("today 08:00 London x", set(), ten), sl.Fail("more than 60 minutes late"))
        half_past = at(2026, 12, 28, 8, 30)
        rewrite = sl.decide("today 08:00 London x", set(), half_past)
        self.assertEqual(rewrite, sl.Rewrite("2026-12-28 08:00 Europe/London x"))
        self.assertEqual(sl.decide(rewrite.subject, {sl.SEEN}, half_past), sl.Send("x"))

    def test_parse_failure(self):
        """fail.moves-to-failed: a parse failure is a Fail with its reason."""
        self.assertEqual(sl.decide("Hello", set(), MONDAY), sl.Fail("no time"))

    def test_interrupted_send(self):
        """send.interrupted-fails: a message carrying $SendLaterSending fails as an interrupted send."""
        self.assertEqual(sl.decide("2026-12-28 14:00 UTC x", {sl.SENDING, sl.SEEN}, MONDAY),
                         sl.Fail("interrupted send, check Sent"))


class PrepareTests(unittest.TestCase):
    def test_recipients_and_bcc(self):
        """send.hides-bcc: envelope recipients are To+Cc+Bcc; the Bcc header is removed from what goes over SMTP
        and kept on the Sent copy, as mail clients do (US1-AS2)."""
        raw = mail("2026-12-28 14:00 UTC Hi", to="A <a@example.com>, b@example.com", cc="c@example.com",
                   bcc="Secret <s@example.com>")
        out = sl.prepare_for_send(raw, "Hi", MONDAY)
        self.assertEqual(out.recipients, ["a@example.com", "b@example.com", "c@example.com", "s@example.com"])
        self.assertNotIn(b"s@example.com", out.for_smtp())
        self.assertIsNone(parse(out.for_smtp())["Bcc"])
        self.assertEqual(parse(out.for_sent())["Bcc"], "Secret <s@example.com>")

    def test_draft_headers_stripped(self):
        """send.as-written: headers a client writes on a draft for itself are dropped from the sent mail and the
        Sent copy; every other header stays."""
        drafty = {name: "x" for name in sl.DRAFT_HEADERS}
        raw = mail("2026-12-28 14:00 UTC Hi", extra={**drafty, "X-Mailer": "Thunderbird", "X-Custom": "keep"})
        out = sl.prepare_for_send(raw, "Hi", MONDAY)
        self.assertIn("X-Mozilla-Draft-Info", sl.DRAFT_HEADERS)
        for data in (out.for_smtp(), out.for_sent()):
            msg = parse(data)
            for name in sl.DRAFT_HEADERS:
                self.assertIsNone(msg[name], name)
            self.assertEqual((msg["X-Mailer"], msg["X-Custom"]), ("Thunderbird", "keep"))

    def test_strips_time_and_dates(self):
        """send.strips-time: Subject loses the time prefix, Date is fresh, Message-ID kept, error header gone."""
        raw = mail("2026-12-28 14:00 UTC Hi there", extra={"X-Send-Later-Error": "missing zone"})
        out = parse(sl.prepare_for_send(raw, "Hi there", MONDAY).for_smtp())
        self.assertEqual(out["Subject"], "Hi there")
        self.assertEqual(out["Date"], "Mon, 28 Dec 2026 14:05:00 +0000")
        self.assertEqual(out["Message-ID"], "<draft-1@viktorbarzin.me>")
        self.assertIsNone(out["X-Send-Later-Error"])

    def test_other_from_kept(self):
        """send.as-written: a From of another @viktorbarzin.me address goes out with that From (US1-AS3)."""
        out = sl.prepare_for_send(mail("x", frm="Docs <docs@viktorbarzin.me>"), "x", MONDAY)
        self.assertEqual(out.envelope_from, "docs@viktorbarzin.me")
        self.assertEqual(parse(out.for_smtp())["From"], "Docs <docs@viktorbarzin.me>")

    def test_body_and_attachments_kept(self):
        """send.as-written: body and attachments are sent unchanged."""
        blob = bytes(range(256)) * 10
        raw = mail("x", body="Hej, Привет\n", attachment=blob)
        out = parse(sl.prepare_for_send(raw, "x", MONDAY).for_smtp())
        self.assertEqual(out.get_body(("plain",)).get_content(), parse(raw).get_body(("plain",)).get_content())
        self.assertIn("Привет", out.get_body(("plain",)).get_content())
        self.assertEqual([a.get_content() for a in out.iter_attachments()], [blob])

    def test_photo_memory(self):
        """send.as-written: a 5 MiB photo is sent with its body bytes unchanged and about one extra copy in memory."""
        raw = mail("2026-12-28 14:00 UTC x", bcc="s@example.com", attachment=os.urandom(4 * 2**20))
        tracemalloc.start()
        try:
            data = sl.prepare_for_send(raw, "x", MONDAY).for_smtp()
            peak = tracemalloc.get_traced_memory()[1]
        finally:
            tracemalloc.stop()
        self.assertEqual(body_of(data), body_of(raw))
        self.assertLess(peak, 1.5 * len(raw))

    def test_non_ascii_subject(self):
        """send.strips-time: a non-ASCII rest is encoded correctly."""
        out = parse(sl.prepare_for_send(mail("2026-12-28 14:00 UTC Привет"), "Привет", MONDAY).for_smtp())
        self.assertEqual(out["Subject"], "Привет")


class HeaderEditTests(unittest.TestCase):
    def test_set_and_remove_header_keeps_body(self):
        """fail.moves-to-failed: header edits leave the body bytes unchanged."""
        raw = mail("Hello", attachment=b"\x00\x01" * 50)
        edited = sl.set_header(raw, "X-Send-Later-Error", "no time")
        self.assertEqual(body_of(edited), body_of(raw))
        self.assertEqual(parse(edited)["X-Send-Later-Error"], "no time")
        self.assertEqual(parse(edited)["Subject"], "Hello")
        again = sl.set_header(edited, "X-Send-Later-Error", "unknown zone")
        self.assertEqual(parse(again).get_all("X-Send-Later-Error"), ["unknown zone"])
        removed = sl.set_header(again, "X-Send-Later-Error", None)
        self.assertIsNone(parse(removed)["X-Send-Later-Error"])

    def test_subject_replaced_in_place(self):
        """rewrite.exact-time: the rewrite changes only the Subject header."""
        raw = mail("in 2h Привет")
        edited = sl.set_header(raw, "Subject", "2026-12-28 16:05 UTC Привет")
        self.assertEqual(parse(edited)["Subject"], "2026-12-28 16:05 UTC Привет")
        self.assertEqual(body_of(edited), body_of(raw))
        self.assertEqual(list(parse(edited).keys()), list(parse(raw).keys()))

    def test_reason_is_one_line(self):
        """fail.moves-to-failed: a multi-line server answer is recorded as one header line."""
        edited = sl.set_header(mail("x"), "X-Send-Later-Error", "refused: 550 5.1.1\r\nBcc: injected")
        self.assertIsNone(parse(edited)["Bcc"])
        self.assertEqual(parse(edited)["X-Send-Later-Error"], "refused: 550 5.1.1 Bcc: injected")


class FlowTests(unittest.TestCase):
    def test_send_at_time(self):
        """US1-AS1 send.files-sent: the mail goes out at its time without the prefix; Sent holds a copy."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-29 09:00 Europe/Sofia Hello", attachment=b"PDF"))
        h.run_until(at(2026, 12, 29, 8, 0))
        self.assertEqual(len(h.smtp.sent), 1)
        frm, rcpts, data = h.smtp.sent[0]
        self.assertEqual((frm, rcpts), ("me@viktorbarzin.me", ["alice@example.com"]))
        self.assertEqual(parse(data)["Subject"], "Hello")
        self.assertEqual(h.queue(), [])
        [copy] = h.sent_folder()
        self.assertEqual(copy.raw, data)
        self.assertIn("\\Seen", copy.flags)
        self.assertIn("send_later_sent_total 1", h.metrics.render())

    def test_sent_on_time_not_early(self):
        """outcome.on-time-devices-off: nothing goes out before the time; it goes out at the time."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-28 16:05 UTC x"))
        h.run_until(at(2026, 12, 28, 16, 4, 59))
        self.assertEqual(h.smtp.sent, [])
        h.run_until(at(2026, 12, 28, 16, 6))
        self.assertEqual(len(h.smtp.sent), 1)
        self.assertEqual(parse(h.smtp.sent[0][2])["Date"], "Mon, 28 Dec 2026 16:05:00 +0000")

    def test_bcc_hidden(self):
        """US1-AS2 send.hides-bcc: To, Cc and Bcc all get it; the sent mail does not name Bcc, and the Sent copy
        keeps the Bcc header, as mail clients do."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-28 14:00 UTC x", cc="c@example.com", bcc="hidden@example.com"))
        h.run_until(MONDAY + timedelta(seconds=1))
        _, rcpts, data = h.smtp.sent[0]
        self.assertEqual(rcpts, ["alice@example.com", "c@example.com", "hidden@example.com"])
        self.assertNotIn(b"hidden@", data)
        self.assertEqual(parse(h.sent_folder()[0].raw)["Bcc"], "hidden@example.com")

    def test_other_from(self):
        """US1-AS3: a message from another @viktorbarzin.me address is sent with that From."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-28 14:00 UTC x", frm="docs@viktorbarzin.me"))
        h.run_until(MONDAY + timedelta(seconds=1))
        self.assertEqual(h.smtp.sent[0][0], "docs@viktorbarzin.me")
        self.assertEqual(parse(h.smtp.sent[0][2])["From"], "docs@viktorbarzin.me")

    def test_only_send_later_folder(self):
        """US1-AS4 queue.folder-only outcome.only-send-later: a timed draft elsewhere is never sent or touched."""
        h = Harness()
        draft = h.imap.put("Drafts", mail("2026-12-28 14:00 UTC x"))
        inbox = h.imap.put("INBOX", mail("in 1m x"))
        h.run_until(MONDAY + timedelta(hours=3))
        self.assertEqual(h.smtp.sent, [])
        self.assertEqual([m.uid for m in h.imap.messages("Drafts")], [draft])
        self.assertEqual([m.uid for m in h.imap.messages("INBOX")], [inbox])
        touched = {box for cmd, box in h.imap.commands if cmd in ("SELECT", "EXAMINE")}
        self.assertEqual(touched, {FOLDER, FAILED})
        self.assertNotIn(("EXAMINE", FOLDER), h.imap.commands)

    def test_creates_folders(self):
        """queue.creates-folders: Send Later and Send Later/Failed are created and subscribed when missing."""
        h = Harness(folders=("INBOX", "Sent"))
        h.run_until(MONDAY + timedelta(seconds=1))
        self.assertEqual(h.imap.created, [FOLDER, FAILED])
        self.assertEqual(h.imap.subscribed, {FOLDER, FAILED})
        h2 = Harness()
        h2.run_until(MONDAY + timedelta(seconds=1))
        self.assertEqual(h2.imap.created, [])

    def test_rewrite_quickly(self):
        """US2-AS1 rewrite.exact-time outcome.rewrite-under-30s: rewritten on the first pass, flags and date kept."""
        h = Harness()
        h.imap.put(FOLDER, mail("tomorrow 09:00 London Hello", attachment=b"x" * 100),
                   flags=("\\Seen", "\\Draft", "$label1"), internaldate='"28-Dec-2026 14:00:00 +0000"')
        original = h.queue()[0].raw
        h.run_until(MONDAY)
        [msg] = h.queue()
        self.assertEqual(parse(msg.raw)["Subject"], "2026-12-29 09:00 Europe/London Hello")
        self.assertEqual(msg.flags, {"\\Seen", "\\Draft", "$label1", sl.SEEN})
        self.assertEqual(msg.internaldate, '"28-Dec-2026 14:00:00 +0000"')
        self.assertEqual(body_of(msg.raw), body_of(original))
        self.assertIn("rewrite", " ".join(h.logs))

    def test_weekday_rewrite(self):
        """US2-AS2: 'mon 08:30 +02:00 Hi' moved in on Monday is rewritten to the next Monday."""
        h = Harness()
        h.imap.put(FOLDER, mail("mon 08:30 +02:00 Hi"))
        h.run_until(MONDAY)
        self.assertEqual(parse(h.queue()[0].raw)["Subject"], "2027-01-04 08:30 +02:00 Hi")

    def test_relative_keeps_first_resolution(self):
        """US2-AS3 time.relative: 'in 2h' resolves once at first sight and goes out at that time."""
        h = Harness()
        h.imap.put(FOLDER, mail("in 2h Hi"))
        h.run_until(MONDAY + timedelta(hours=1))
        self.assertEqual(parse(h.queue()[0].raw)["Subject"], "2026-12-28 16:05 UTC Hi")
        h.run_until(at(2026, 12, 28, 16, 10))
        self.assertEqual([parse(d)["Subject"] for _, _, d in h.smtp.sent], ["Hi"])
        self.assertEqual(parse(h.smtp.sent[0][2])["Date"], "Mon, 28 Dec 2026 16:05:00 +0000")

    def test_exact_subject_untouched(self):
        """US2-AS4: a subject already in exact form is left as it is, same message, no APPEND."""
        h = Harness()
        uid = h.imap.put(FOLDER, mail("2026-12-29 09:00 Europe/Sofia Hello"))
        h.run_until(MONDAY + timedelta(minutes=30))
        self.assertEqual([m.uid for m in h.queue()], [uid])
        self.assertNotIn(("APPEND", FOLDER), h.imap.commands)

    def test_failures_to_failed(self):
        """US3-AS1 fail.moves-to-failed: unreadable messages move to Failed unchanged with the reason; nothing is sent."""
        h = Harness()
        cases = {"09:00 Hello": "unreadable time", "2026-12-29 09:00 Hello": "missing or unknown zone", "Hello": "no time",
                 "2026-12-29 09:00 Mars/Olympus x": "unknown zone", "2026-12-29 09:00 Nicosia x": "ambiguous zone"}
        originals = {}
        for subject in cases:
            h.imap.put(FOLDER, mail(subject, attachment=b"att"), flags=("\\Seen", "\\Draft", "$custom"))
            originals[subject] = h.queue()[-1].raw
        h.run_until(MONDAY + timedelta(seconds=1))
        self.assertEqual(h.smtp.sent, [])
        self.assertEqual(h.queue(), [])
        got = {}
        for msg in h.failed():
            m = parse(msg.raw)
            got[m["Subject"]] = m["X-Send-Later-Error"]
            self.assertEqual(body_of(msg.raw), body_of(originals[m["Subject"]]))
            self.assertEqual(msg.flags, {"\\Seen", "\\Draft", "$custom"})
        self.assertEqual(got, cases)
        for subject in cases:
            self.assertTrue(any(subject in line and cases[subject] in line for line in h.logs), subject)

    def test_too_large_copied_unread(self):
        """fail.moves-to-failed fail.alerts: a message over MAX_SIZE is never fetched or sent; the server copies it
        to Failed unchanged with the TOO_LARGE keyword, and the metric names the reason."""
        h = Harness()
        small = mail("2026-12-28 14:00 UTC small")
        big = mail("tomorrow 09:00 London big", attachment=b"x" * 3000)
        h.imap.put(FOLDER, small)
        h.imap.put(FOLDER, big, flags=("\\Seen", "$custom"))
        original = h.queue()[-1].raw
        with mock.patch.object(sl, "MAX_SIZE", len(small) + 1000):
            h.run_until(MONDAY + timedelta(seconds=1))
        self.assertEqual([parse(d)["Subject"] for _, _, d in h.smtp.sent], ["small"])
        self.assertEqual(h.imap.full_fetches, 1)
        self.assertEqual(h.queue(), [])
        [copy] = h.failed()
        self.assertEqual(copy.raw, original)
        self.assertEqual(copy.flags, {"\\Seen", "$custom", sl.TOO_LARGE})
        self.assertIn(f'send_later_failed_message{{subject="tomorrow 09:00 London big",'
                      f'reason="{sl.TOO_LARGE_REASON}"}} 1', h.metrics.render())
        self.assertIn(("UID MOVE", FOLDER), h.imap.commands)
        self.assertNotIn(("UID COPY", FOLDER), h.imap.commands)

    def test_too_large_without_move(self):
        """fail.moves-to-failed: on a server without MOVE (RFC 6851) a too-large message is copied, then deleted."""
        h = Harness(capabilities=("IMAP4REV1", "IDLE", "UIDPLUS"))
        uid = h.imap.put(FOLDER, mail("tomorrow 09:00 London big", attachment=b"x" * 3000))
        with mock.patch.object(sl, "MAX_SIZE", 1000):
            h.run_until(MONDAY + timedelta(seconds=1))
        self.assertIn(("UID COPY", FOLDER), h.imap.commands)
        self.assertNotIn(("UID MOVE", FOLDER), h.imap.commands)
        self.assertEqual(h.queue(), [])
        [copy] = h.failed()
        self.assertIn(sl.TOO_LARGE, copy.flags)
        self.assertNotIn(uid, h.imap.folders[FOLDER])

    def test_failure_metric_per_message(self):
        """fail.alerts: each message in Failed shows as one send_later_failed_message series with subject and reason."""
        h = Harness()
        h.imap.put(FOLDER, mail("Hello"))
        h.imap.put(FOLDER, mail('2026-12-28 10:00 UTC Say "hi"'))
        h.run_until(MONDAY + timedelta(seconds=1))
        text = h.metrics.render()
        self.assertIn('send_later_failed_message{subject="Hello",reason="no time"} 1', text)
        self.assertIn('send_later_failed_message{subject="2026-12-28 10:00 UTC Say \\"hi\\"",'
                      'reason="more than 60 minutes late"} 1', text)
        h.imap.folders[FAILED].clear()
        h.run_until(MONDAY + timedelta(minutes=30))
        self.assertNotIn("send_later_failed_message{", h.metrics.render())

    def test_late_two_hours(self):
        """US3-AS2: a send time 2 hours ago moves to Failed as 'more than 60 minutes late'."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-28 12:05 Europe/London late"))
        h.run_until(MONDAY + timedelta(seconds=1))
        self.assertEqual(h.smtp.sent, [])
        self.assertEqual(parse(h.failed()[0].raw)["X-Send-Later-Error"], "more than 60 minutes late")
        self.assertEqual(parse(h.failed()[0].raw)["Subject"], "2026-12-28 12:05 Europe/London late")

    def test_late_twenty_minutes(self):
        """US3-AS3: a send time 20 minutes ago is sent at once."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-28 13:45 UTC x"))
        h.run_until(MONDAY)
        self.assertEqual(len(h.smtp.sent), 1)

    def test_refused_not_retried(self):
        """US3-AS4 fail.moves-to-failed: a refused send moves to Failed with the server's answer, never retried."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-28 14:00 UTC a"))
        h.imap.put(FOLDER, mail("2026-12-28 14:00 UTC b"))
        h.smtp.send_errors = [smtplib.SMTPDataError(554, b"5.7.1 Rejected for spam"),
                              smtplib.SMTPRecipientsRefused({"alice@example.com": (550, b"5.1.1 No such user")})]
        h.run_until(MONDAY + timedelta(hours=2))
        self.assertEqual(h.smtp.sent, [])
        reasons = sorted(parse(m.raw)["X-Send-Later-Error"] for m in h.failed())
        self.assertEqual(reasons, ["refused: 550 5.1.1 No such user (alice@example.com)",
                                   "refused: 554 5.7.1 Rejected for spam"])
        self.assertEqual(h.queue(), [])
        self.assertTrue(all(sl.SENDING not in m.flags for m in h.failed()))

    def test_partially_refused_is_reported(self):
        """fail.alerts: a send some recipients refused is not resent and is reported in Failed."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-28 14:00 UTC x", cc="bad@example.com"))
        h.smtp.refused = {"bad@example.com": (550, b"No such user")}
        h.run_until(MONDAY + timedelta(hours=2))
        self.assertEqual(len(h.smtp.sent), 1)
        self.assertEqual(len(h.sent_folder()), 1)
        self.assertEqual(parse(h.failed()[0].raw)["X-Send-Later-Error"],
                         "sent, but refused for: 550 No such user (bad@example.com)")

    def test_rearm_from_failed(self):
        """US3-AS5 fail.rearm: a fixed message moved back from Failed is handled as new; the error header goes."""
        h = Harness()
        h.imap.put(FOLDER, mail("tomorrow 09:00 Hello"))
        h.run_until(MONDAY)
        [failed] = h.failed()
        fixed = failed.raw.replace(b"Subject: tomorrow 09:00 Hello", b"Subject: tomorrow 09:00 London Hello")
        del h.imap.folders[FAILED][failed.uid]
        h.imap.put(FOLDER, fixed, flags=failed.flags)
        h.run_until(MONDAY + timedelta(minutes=1))
        [msg] = h.queue()
        self.assertEqual(parse(msg.raw)["Subject"], "2026-12-29 09:00 Europe/London Hello")
        self.assertIsNone(parse(msg.raw)["X-Send-Later-Error"])
        h.run_until(at(2026, 12, 29, 9, 1))
        self.assertEqual(len(h.smtp.sent), 1)
        self.assertIsNone(parse(h.smtp.sent[0][2])["X-Send-Later-Error"])

    def test_rearm_exact_subject_strips_error_on_send(self):
        """fail.rearm: an exact-form message moved back still carries no error header when sent."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-28 15:00 UTC x", extra={"X-Send-Later-Error": "refused: 554"}))
        h.run_until(at(2026, 12, 28, 15, 1))
        self.assertIsNone(parse(h.smtp.sent[0][2])["X-Send-Later-Error"])
        self.assertIsNone(parse(h.sent_folder()[0].raw)["X-Send-Later-Error"])

    def test_interrupted_send_at_startup(self):
        """send.interrupted-fails send.at-most-once: a message found mid-send goes to Failed and is not sent."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-28 14:00 UTC x"), flags=("\\Seen", sl.SEEN, sl.SENDING))
        h.run_until(MONDAY + timedelta(hours=1))
        self.assertEqual(h.smtp.sent, [])
        [failed] = h.failed()
        self.assertEqual(parse(failed.raw)["X-Send-Later-Error"], "interrupted send, check Sent")
        self.assertEqual(failed.flags, {"\\Seen"})

    def test_move_cut_off_is_finished_not_repeated(self):
        """send.at-most-once outcome.no-double-sends: a rewrite or move to Failed cut off before the original is
        deleted is finished on the next pass, so the message is neither copied nor sent twice."""
        for subject, sent, failed in (("in 2h Hi", 1, 0), ("Hello", 0, 1)):
            h = Harness()
            h.imap.put(FOLDER, mail(subject))
            uid, cuts = h.imap.uid, []

            def cut_once(command, *args, uid=uid, cuts=cuts):
                if command.upper() == "STORE" and "\\Deleted" in args[-1] and not cuts:
                    cuts.append(args[0])
                    raise ConnectionResetError(104, "Connection reset by peer")
                return uid(command, *args)

            h.imap.uid = cut_once
            h.run_until(at(2026, 12, 28, 16, 30))
            self.assertEqual(len(cuts), 1, subject)
            self.assertEqual(len(h.smtp.sent), sent, subject)
            self.assertEqual(len(h.failed()), failed, subject)
            self.assertEqual(h.queue(), [], subject)
            self.assertTrue(any(line.startswith("finish move") for line in h.logs), subject)

    def test_connection_lost_during_send_never_resends(self):
        """send.at-most-once outcome.no-double-sends: a send cut off mid-way is never tried again."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-28 14:00 UTC x"))
        h.smtp.send_errors = [smtplib.SMTPServerDisconnected("Connection unexpectedly closed")]
        h.run_until(MONDAY + timedelta(hours=1))
        self.assertEqual(h.smtp.connects, 1)
        self.assertEqual(h.smtp.sent, [])
        self.assertEqual(parse(h.failed()[0].raw)["X-Send-Later-Error"], "interrupted send, check Sent")
        self.assertTrue(any(line.startswith("reconnect") for line in h.logs))

    def test_smtp_unreachable_is_retried(self):
        """send.at-most-once: a submission server that cannot be reached sends nothing, so the send is retried."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-28 14:00 UTC x"))
        h.smtp.connect_errors = [ConnectionRefusedError(111, "Connection refused")]
        h.run_until(MONDAY + timedelta(minutes=5))
        self.assertEqual(len(h.smtp.sent), 1)
        self.assertEqual(h.sleeps, [5])
        self.assertEqual(h.failed(), [])

    def test_sent_filing_fails(self):
        """edge sent-filing send.at-most-once: if filing in Sent fails after the send, it is not resent and is reported."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-28 14:00 UTC x"))
        h.imap.refuse_append.add("Sent")
        h.run_until(MONDAY + timedelta(hours=2))
        self.assertEqual(len(h.smtp.sent), 1)
        self.assertEqual(h.queue(), [])
        self.assertEqual(parse(h.failed()[0].raw)["X-Send-Later-Error"], "sent, but filing in Sent failed")
        self.assertIn('reason="sent, but filing in Sent failed"', h.metrics.render())

    def test_sent_folder_by_special_use(self):
        """send.files-sent: the copy goes to the folder marked \\Sent."""
        h = Harness(folders=("INBOX", "Sent Messages", FOLDER, FAILED))
        h.imap.attrs = {"Sent Messages": ["\\Sent"]}
        h.imap.put(FOLDER, mail("2026-12-28 14:00 UTC x"))
        h.run_until(MONDAY + timedelta(seconds=1))
        self.assertEqual(len(h.imap.messages("Sent Messages")), 1)

    def test_two_due_same_minute(self):
        """edge same-minute: two messages due at the same minute are both sent, each once."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-28 15:00 UTC one"))
        h.imap.put(FOLDER, mail("2026-12-28 15:00 UTC two"))
        h.run_until(at(2026, 12, 28, 18, 0))
        self.assertEqual(sorted(parse(d)["Subject"] for _, _, d in h.smtp.sent), ["one", "two"])

    def test_deleted_or_edited_before_time(self):
        """edge edited-deleted: a deleted message is not sent; an edited one goes out in its current version."""
        h = Harness()
        gone = h.imap.put(FOLDER, mail("2026-12-28 15:00 UTC gone"))
        edited = h.imap.put(FOLDER, mail("2026-12-28 15:00 UTC old text"))
        h.run_until(MONDAY + timedelta(minutes=10))
        del h.imap.folders[FOLDER][gone]
        del h.imap.folders[FOLDER][edited]
        h.imap.put(FOLDER, mail("2026-12-28 15:00 UTC new text"))
        flagged = h.imap.put(FOLDER, mail("2026-12-28 15:00 UTC flagged deleted"), flags=("\\Deleted",))
        h.run_until(at(2026, 12, 28, 16, 0))
        self.assertEqual([parse(d)["Subject"] for _, _, d in h.smtp.sent], ["new text"])
        self.assertIn(flagged, h.imap.folders[FOLDER])

    def test_idle_not_polling(self):
        """US4-AS1 watch.event-driven: idle until the next due time or 25 minutes; a new message wakes it at once."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-28 14:15 UTC soon"))
        arrival = MONDAY + timedelta(minutes=40, seconds=7)
        h.imap.events.append((arrival, lambda: h.imap.put(FOLDER, mail("in 1d new"))))
        h.run_until(arrival + timedelta(seconds=1))
        self.assertEqual(h.imap.idle_durations[:3], [600, 1500, 1500])
        self.assertEqual(len(h.smtp.sent), 1)
        self.assertEqual(parse(h.queue()[0].raw)["Subject"], "2026-12-29 14:45 UTC new")
        self.assertEqual(h.queue()[0].internaldate, '"27-Dec-2026 10:00:00 +0000"')
        self.assertTrue(all(d <= 1500 for d in h.imap.idle_durations))

    def test_change_seen_before_idle_is_not_missed(self):
        """watch.event-driven: a change the server reports just before IDLE triggers a pass instead of a 25-minute wait."""
        h = Harness()

        def arrive():
            h.imap.put(FOLDER, mail("in 1h late arrival"))
            h.imap.untagged_responses.setdefault("EXISTS", []).append(b"1")
        h.imap.on_search = arrive
        h.run_until(MONDAY + timedelta(seconds=1))
        self.assertEqual(parse(h.queue()[0].raw)["Subject"], "2026-12-28 15:05 UTC late arrival")
        self.assertLess(h.imap.commands.index(("APPEND", FOLDER)), h.imap.commands.index(("IDLE", FOLDER)))

    def test_restart_resumes(self):
        """US4-AS2 watch.resumes: after a restart the folder is reread and the message goes out on time."""
        h = Harness()
        h.imap.put(FOLDER, mail("in 5m x"))
        h.run_until(MONDAY + timedelta(minutes=1))
        self.assertEqual(h.smtp.sent, [])
        h.run_until(MONDAY + timedelta(minutes=6))
        self.assertEqual(len(h.smtp.sent), 1)
        self.assertEqual(parse(h.smtp.sent[0][2])["Date"], "Mon, 28 Dec 2026 14:10:00 +0000")

    def test_restart_late_within_hour(self):
        """US4-AS2 late.sixty-minutes: a message that fell due while the service was down goes out at once if <= 60 min late."""
        h = Harness(now=at(2026, 12, 28, 14, 50))
        h.imap.put(FOLDER, mail("2026-12-28 14:05 UTC x"), flags=(sl.SEEN,))
        h.run_until(at(2026, 12, 28, 14, 50))
        self.assertEqual(len(h.smtp.sent), 1)

    def test_reconnect_backoff(self):
        """watch.resumes: connection errors reconnect with backoff from 5 s doubling to 5 minutes."""
        h = Harness()
        h.imap_connect_errors = [OSError("network down")] * 8 + [imaplib.IMAP4.abort("socket error: EOF")]
        h.run_until(MONDAY)
        self.assertEqual(h.sleeps, [5, 10, 20, 40, 80, 160, 300, 300, 300])
        self.assertEqual(sum(line.startswith("reconnect") for line in h.logs), 9)

    def test_backoff_resets_after_success(self):
        """watch.resumes: a successful pass resets the backoff."""
        h = Harness()
        h.imap_connect_errors = [OSError("down"), OSError("down")]

        def drop():
            h.imap_connect_errors = [OSError("down")]
            raise imaplib.IMAP4.abort("socket error: EOF")
        h.imap.events.append((MONDAY + timedelta(minutes=1), drop))
        h.run_until(MONDAY + timedelta(minutes=2))
        self.assertEqual(h.sleeps, [5, 10, 5, 10])

    def test_uid_expunge_or_plain_expunge(self):
        """fail.moves-to-failed queue.folder-only: removal uses UID EXPUNGE when the server lists UIDPLUS after
        LOGIN, so a message another client marked \\Deleted stays; without UIDPLUS it falls back to EXPUNGE."""
        h = Harness()
        h.imap.put(FOLDER, mail("Hello"))
        other = h.imap.put(FOLDER, mail("2026-12-29 09:00 UTC x"), flags=("\\Deleted",))
        h.run_until(MONDAY)
        self.assertIn("UIDPLUS", h.imap.capabilities)
        self.assertIn(("UID EXPUNGE", FOLDER), h.imap.commands)
        self.assertNotIn(("EXPUNGE", FOLDER), h.imap.commands)
        self.assertIn(other, h.imap.folders[FOLDER])
        h2 = Harness(capabilities=("IMAP4REV1", "IDLE"))
        h2.imap.put(FOLDER, mail("Hello"))
        h2.run_until(MONDAY)
        self.assertIn(("EXPUNGE", FOLDER), h2.imap.commands)
        self.assertEqual(h2.queue(), [])

    def test_heartbeat_and_queue_metrics(self):
        """health.alerts-when-down US4-AS3: the heartbeat moves on every pass and IDLE refresh; queue size is exported."""
        h = Harness()
        h.imap.put(FOLDER, mail("2026-12-29 09:00 UTC x"))
        self.assertNotIn("\nsend_later_heartbeat_timestamp_seconds ", h.metrics.render())
        h.run_until(MONDAY + timedelta(minutes=50))
        text = h.metrics.render()
        self.assertIn(f"send_later_heartbeat_timestamp_seconds {(MONDAY + timedelta(minutes=50)).timestamp():.3f}", text)
        self.assertIn("send_later_queue_messages 1", text)

    def test_heartbeat_moves_while_idle(self):
        """health.alerts-when-down: each untagged response during IDLE (Dovecot's "* OK Still here" every
        2 minutes) moves the heartbeat, so a quiet mailbox keeps it under 5 minutes old."""
        h = Harness(keepalive=120)
        h.imap.put(FOLDER, mail("2026-12-29 09:00 UTC x"))
        h.run_until(MONDAY + timedelta(minutes=24))
        self.assertEqual(h.metrics.heartbeat, (MONDAY + timedelta(minutes=22)).timestamp())
        self.assertEqual(len(h.imap.idle_durations), 1)
        self.assertTrue(h.metrics.healthy((MONDAY + timedelta(minutes=24)).timestamp()))

    def test_password_never_logged(self):
        """secret.never-logged: the password appears in no log line, metric or repr."""
        h = Harness()
        h.imap_connect_errors = [imaplib.IMAP4.error("[AUTHENTICATIONFAILED] Authentication failed.")]
        h.imap.put(FOLDER, mail("Hello"))
        h.imap.put(FOLDER, mail("2026-12-28 14:00 UTC x"))
        h.smtp.connect_errors = [smtplib.SMTPAuthenticationError(535, b"5.7.8 Error: authentication failed")]
        h.run_until(MONDAY + timedelta(hours=1))
        everything = "\n".join(h.logs) + h.metrics.render() + repr(h.config)
        self.assertNotIn(PASSWORD, everything)
        self.assertTrue(h.logs)

    def test_bodies_never_logged(self):
        """secret.never-logged: message bodies are not logged."""
        h = Harness()
        h.imap.put(FOLDER, mail("Hello", body="TOP-SECRET-BODY\n"))
        h.imap.put(FOLDER, mail("2026-12-28 14:00 UTC x", body="TOP-SECRET-BODY\n"))
        h.run_until(MONDAY + timedelta(seconds=1))
        self.assertNotIn("TOP-SECRET-BODY", "\n".join(h.logs))


class MetricsTests(unittest.TestCase):
    def test_render(self):
        """fail.alerts: metrics use the Prometheus text format with escaped, truncated labels."""
        m = sl.Metrics(started=0)
        m.heartbeat = 1798466700.0
        m.sent = 3
        m.queue = 2
        m.failed = [("a\\b \"c\"\nd", "no time"), ("x" * 200, "late"), ("dup", "r"), ("dup", "r")]
        text = m.render()
        self.assertIn("# TYPE send_later_sent_total counter\nsend_later_sent_total 3\n", text)
        self.assertIn("# TYPE send_later_queue_messages gauge\nsend_later_queue_messages 2\n", text)
        self.assertIn("send_later_heartbeat_timestamp_seconds 1798466700.000\n", text)
        self.assertIn('send_later_failed_message{subject="a\\\\b \\"c\\"\\nd",reason="no time"} 1\n', text)
        self.assertIn('send_later_failed_message{subject="' + "x" * 120 + '",reason="late"} 1\n', text)
        self.assertIn('send_later_failed_message{subject="dup",reason="r"} 2\n', text)
        self.assertTrue(text.endswith("\n"))

    def test_healthz_window(self):
        """health.alerts-when-down: /healthz is healthy while the heartbeat is younger than 5 minutes."""
        m = sl.Metrics(started=1000.0)
        self.assertTrue(m.healthy(1000.0 + 4 * 60))
        self.assertFalse(m.healthy(1000.0 + 5 * 60 + 1))
        m.heartbeat = 5000.0
        self.assertTrue(m.healthy(5000.0 + 4 * 60))
        self.assertFalse(m.healthy(5000.0 + 5 * 60 + 1))

    def test_http_endpoints(self):
        """health.alerts-when-down: GET /metrics and /healthz over HTTP."""
        m = sl.Metrics(started=0)
        m.heartbeat = 100.0
        now = [100.0]
        server = sl.serve_metrics(m, 0, now=lambda: now[0], bind="127.0.0.1")
        try:
            base = f"http://127.0.0.1:{server.server_address[1]}"
            with urllib.request.urlopen(base + "/metrics") as r:
                self.assertEqual(r.status, 200)
                self.assertIn("text/plain", r.headers["Content-Type"])
                self.assertIn(b"send_later_heartbeat_timestamp_seconds 100.000", r.read())
            with urllib.request.urlopen(base + "/healthz") as r:
                self.assertEqual(r.status, 200)
            now[0] = 100.0 + 36 * 60
            for path, code in (("/healthz", 500), ("/nope", 404)):
                with self.assertRaises(urllib.error.HTTPError) as err:
                    urllib.request.urlopen(base + path)
                self.assertEqual(err.exception.code, code)
                err.exception.close()
        finally:
            server.shutdown()
            server.server_close()


class ConfigAndConnectTests(unittest.TestCase):
    def test_config_from_env(self):
        """secret.never-logged: config comes from the environment and its repr hides the password."""
        cfg = sl.Config.from_env({"SEND_LATER_PASSWORD": PASSWORD, "SEND_LATER_USER": "me@viktorbarzin.me"})
        self.assertEqual((cfg.host, cfg.folder, cfg.failed_folder, cfg.metrics_port),
                         ("mail.viktorbarzin.me", "Send Later", "Send Later/Failed", 9100))
        self.assertNotIn(PASSWORD, repr(cfg))
        with self.assertRaises(SystemExit) as err:
            sl.Config.from_env({})
        self.assertNotIn(PASSWORD, str(err.exception))

    def test_connect_imap_verifies_tls(self):
        """send.as-written: IMAP uses implicit TLS on 993 with the certificate checked against the host name."""
        cfg = sl.Config(host="mail.viktorbarzin.me", user="me@viktorbarzin.me", password=PASSWORD)
        with mock.patch.object(sl.imaplib, "IMAP4_SSL") as cls:
            cls.return_value.capability.return_value = ("OK", [b"IMAP4rev1 IDLE UIDPLUS MOVE"])
            imap = sl.connect_imap(cfg)
        args, kwargs = cls.call_args
        self.assertEqual((args[0], args[1]), ("mail.viktorbarzin.me", 993))
        ctx = kwargs["ssl_context"]
        self.assertTrue(ctx.check_hostname)
        cls.return_value.login.assert_called_once_with("me@viktorbarzin.me", PASSWORD)
        self.assertEqual(imap.capabilities, ("IMAP4REV1", "IDLE", "UIDPLUS", "MOVE"))

    def test_connect_smtp_starttls_then_login(self):
        """send.as-written: submission on 587 with STARTTLS (verified) before authenticating as me@."""
        cfg = sl.Config(host="mail.viktorbarzin.me", user="me@viktorbarzin.me", password=PASSWORD)
        with mock.patch.object(sl.smtplib, "SMTP") as cls:
            smtp = sl.connect_smtp(cfg)
        self.assertEqual(cls.call_args.args[:2], ("mail.viktorbarzin.me", 587))
        names = [c[0] for c in smtp.method_calls]
        self.assertLess(names.index("starttls"), names.index("login"))
        self.assertTrue(smtp.starttls.call_args.kwargs["context"].check_hostname)
        smtp.login.assert_called_once_with("me@viktorbarzin.me", PASSWORD)


if __name__ == "__main__":
    unittest.main()
