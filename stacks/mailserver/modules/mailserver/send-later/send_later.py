"""Send later: send mail from me@viktorbarzin.me's "Send Later" IMAP folder at the time its subject starts with.

The service watches the folder with IMAP IDLE, rewrites each subject to its exact send time, sends due
messages through authenticated submission, files a copy in Sent and moves failures to "Send Later/Failed"
with the reason in an X-Send-Later-Error header. Prometheus metrics and /healthz are served over HTTP.
Behaviour, subject grammar and state model: specs/011-send-later.
"""

import email
import email.policy
import email.utils
import imaplib
import math
import os
import re
import smtplib
import ssl
import threading
import time
import zoneinfo
from collections import Counter
from dataclasses import dataclass, field, replace
from datetime import date, datetime, timedelta, timezone
from datetime import time as clock_time
from email.message import EmailMessage
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UTC = timezone.utc
SEEN = "$SendLaterSeen"
SENDING = "$SendLaterSending"
REWRITING = "$SendLaterRewriting"
FAILING = "$SendLaterFailing"
MOVING = {REWRITING, FAILING}
# Sending peaks at about 7 times the message size on top of the interpreter's 25 MiB: the fetched and edited
# copies stay held while smtplib's dot-stuffing and imaplib.append's CRLF rewrite of the Sent copy each build
# more. A 25 MiB message peaks near 195 MiB, so the pod's 256Mi limit in send_later.tf caps the size. A bigger
# message is never fetched: it is copied to Failed on the server with the TOO_LARGE keyword as its reason.
MAX_SIZE = 25 * 2**20
TOO_LARGE = "$SendLaterTooLarge"
TOO_LARGE_REASON = "too large, over 25 MiB"
ERROR_HEADER = "X-Send-Later-Error"
# Headers a mail client writes on a draft for its own use. None belongs in the sent mail or its Sent copy.
DRAFT_HEADERS = (
    "X-Mozilla-Draft-Info", "X-Identity-Key", "X-Account-Key", "X-Mozilla-Keys", "X-Uniform-Type-Identifier",
    "X-Apple-Mail-Remote-Attachments", "X-Apple-Base-Url", "X-Universally-Unique-Identifier",
    "X-Apple-Windows-Friendly", ERROR_HEADER,
)
LATE_LIMIT = timedelta(minutes=60)
IDLE_REFRESH = 25 * 60
# While idle, Dovecot sends "* OK Still here" every 2 minutes (imap_idle_notify_interval), and each one moves
# the heartbeat, so a heartbeat 5 minutes old means the loop or the connection is stuck.
HEALTHY_FOR = 5 * 60
BACKOFF_START = 5
BACKOFF_MAX = 300
SOCKET_TIMEOUT = 60
LABEL_MAX = 120
CHANGES = ("EXISTS", "EXPUNGE", "FETCH")

WEEKDAYS = {"mon": 0, "tue": 1, "wed": 2, "thu": 3, "fri": 4, "sat": 5, "sun": 6}
DAY_WORDS = {"today", "tomorrow", *WEEKDAYS}
FULL_WEEKDAYS = {"monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"}
UNITS = {"m": "minutes", "h": "hours", "d": "days"}

TOKEN = re.compile(r"\s*(\S*)\s*(.*)", re.S)
DATE = re.compile(r"(\d{4})-(\d{2})-(\d{2})")
CLOCK = re.compile(r"(\d{1,2}):(\d{2})")
RELATIVE = re.compile(r"(\d+)([mhd])", re.I)
OFFSET = re.compile(r"([+-])(\d{2}):(\d{2})")
LIST_LINE = re.compile(rb'\((?P<attrs>[^)]*)\) (?:NIL|"(?:[^"\\]|\\.)*") (?P<name>.*)')


@dataclass(frozen=True)
class Fail:
    reason: str


@dataclass(frozen=True)
class Parsed:
    send_at: datetime
    zone: str
    rest: str
    exact: bool

    @property
    def subject(self):
        prefix = format_exact(self.send_at, self.zone)
        return f"{prefix} {self.rest}" if self.rest else prefix


@dataclass(frozen=True)
class Rewrite:
    subject: str


@dataclass(frozen=True)
class Wait:
    send_at: datetime


@dataclass(frozen=True)
class Send:
    subject: str


class ZoneIndex:
    def __init__(self, names):
        self.full = {name.lower(): name for name in names}
        self.cities = {}
        for name in sorted(names):
            self.cities.setdefault(name.rsplit("/", 1)[-1].lower(), []).append(name)

    def resolve(self, token):
        """IANA name for token, or Fail: a word with no '/' may be a mistyped city or the subject's first word."""
        key = token.lower()
        if key in self.full:
            return self.full[key]
        matches = self.cities.get(key, [])
        if len(matches) == 1:
            return matches[0]
        if matches:
            return Fail("ambiguous zone")
        if "/" in token:
            return Fail("unknown zone")
        return Fail("missing or unknown zone")


ZONES = ZoneIndex(zoneinfo.available_timezones())


def zone_info(zone):
    offset = OFFSET.fullmatch(zone)
    if offset:
        sign = -1 if offset[1] == "-" else 1
        return timezone(sign * timedelta(hours=int(offset[2]), minutes=int(offset[3])))
    return zoneinfo.ZoneInfo(zone)


def resolve_zone(token):
    if not token:
        return None
    if re.match(r"[+-]\d", token):
        offset = OFFSET.fullmatch(token)
        if offset and int(offset[2]) <= 23 and int(offset[3]) <= 59:
            return token
        return Fail("unknown zone")
    return ZONES.resolve(token)


def format_exact(send_at, zone):
    local = send_at.astimezone(zone_info(zone))
    return f"{local:%Y-%m-%d %H:%M} {zone}"


def _take(text):
    match = TOKEN.fullmatch(text)
    return match[1], match[2]


def _day(first, word, today):
    if word == "today":
        return today
    if word == "tomorrow":
        return today + timedelta(days=1)
    if word in WEEKDAYS:
        return today + timedelta(days=(WEEKDAYS[word] - today.weekday()) % 7 or 7)
    year, month, day = DATE.fullmatch(first).groups()
    try:
        return date(int(year), int(month), int(day))
    except ValueError:
        return None


def _parsed(subject, send_at, zone, rest):
    parsed = Parsed(send_at, zone, rest, False)
    return replace(parsed, exact=parsed.subject == subject)


def parse_subject(subject, now):
    """Read the send time at the start of subject (contracts/subject-grammar.md); now is an aware UTC datetime."""
    try:
        return _parse_subject(subject, now)
    except OverflowError:
        return Fail("unreadable time")


def _parse_subject(subject, now):
    first, after_first = _take(subject)
    word = first.lower()
    if word == "in":
        amount, rest = _take(after_first)
        relative = RELATIVE.fullmatch(amount)
        if relative and int(relative[1]) > 0:
            delta = timedelta(**{UNITS[relative[2].lower()]: int(relative[1])})
            return _parsed(subject, now + delta, "UTC", rest)
        return Fail("unreadable time") if re.match(r"[+-]?\d", amount) else Fail("no time")
    if DATE.fullmatch(first) or word in DAY_WORDS:
        clock_token, after_clock = _take(after_first)
        hhmm = CLOCK.fullmatch(clock_token)
        if not hhmm or int(hhmm[1]) > 23 or int(hhmm[2]) > 59:
            return Fail("unreadable time")
        zone_token, rest = _take(after_clock)
        zone = resolve_zone(zone_token)
        if zone is None:
            return Fail("missing zone")
        if isinstance(zone, Fail):
            return zone
        tz = zone_info(zone)
        day = _day(first, word, now.astimezone(tz).date())
        if day is None:
            return Fail("unreadable time")
        local = datetime.combine(day, clock_time(int(hhmm[1]), int(hhmm[2])), tzinfo=tz)
        return _parsed(subject, local.astimezone(UTC), zone, rest)
    if first[:1].isdigit() or word in FULL_WEEKDAYS:
        return Fail("unreadable time")
    return Fail("no time")


def decide(subject, flags, now):
    """What to do with one message in Send Later: Rewrite, Wait, Send or Fail."""
    if SENDING in flags:
        return Fail("interrupted send, check Sent")
    parsed = parse_subject(subject, now)
    if isinstance(parsed, Fail):
        return parsed
    if now - parsed.send_at > LATE_LIMIT:
        return Fail("more than 60 minutes late")
    if not parsed.exact and SEEN not in flags:
        return Rewrite(parsed.subject)
    if parsed.send_at <= now:
        return Send(parsed.rest)
    return Wait(parsed.send_at)


@dataclass(frozen=True)
class Outgoing:
    envelope_from: str
    recipients: list
    raw: bytes = field(repr=False)
    edits: dict

    def for_smtp(self):
        """What the recipients get: no Bcc header (send.hides-bcc)."""
        return set_headers(self.raw, self.edits | {"Bcc": None})

    def for_sent(self):
        """The copy filed in Sent keeps Bcc, as mail clients do. Built after the send, so one copy is held at a time."""
        return set_headers(self.raw, self.edits)


def _head_end(raw):
    """Where the header block ends: at the blank line before the body, or at the end of a body-less message."""
    split = re.search(rb"\r?\n\r?\n", raw)
    return split.start() if split else len(raw)


def prepare_for_send(raw, subject, now, default_from="me@viktorbarzin.me"):
    """Envelope and header edits. Only the header block is parsed and edited, so memory stays near the raw size."""
    msg = email.message_from_bytes(raw[:_head_end(raw)] + b"\r\n\r\n", _class=EmailMessage, policy=email.policy.default)
    recipients, seen = [], set()
    for name in ("To", "Cc", "Bcc"):
        for header in msg.get_all(name, []):
            for address in header.addresses:
                if address.addr_spec and address.addr_spec.lower() not in seen:
                    seen.add(address.addr_spec.lower())
                    recipients.append(address.addr_spec)
    senders = msg["From"].addresses if msg["From"] else ()
    envelope_from = senders[0].addr_spec if senders else default_from
    edits = {name: None for name in DRAFT_HEADERS}
    edits |= {"Subject": subject or None, "Date": email.utils.format_datetime(now)}
    if msg["Message-ID"] is None:
        edits["Message-ID"] = email.utils.make_msgid(domain=envelope_from.rpartition("@")[2] or None)
    return Outgoing(envelope_from, recipients, raw, edits)


def set_header(raw, name, value):
    return set_headers(raw, {name: value})


def set_headers(raw, edits):
    """For each name: value, replace (in place), add (at the top) or with value None remove that header.

    The body bytes stay as they are and are copied once, whatever the number of edits."""
    end = _head_end(raw)
    head, body = raw[:end], memoryview(raw)[end:]
    new = {name.lower().encode(): None if value is None else
           email.policy.SMTP.fold(name, " ".join(value.split())).rstrip("\r\n").encode("ascii")
           for name, value in edits.items()}
    fields, placed = [], set()
    for f in re.split(rb"\r?\n(?![ \t])", head):
        key = f.split(b":", 1)[0].strip().lower()
        if key in new:
            if new[key] is not None and key not in placed:
                fields.append(new[key])
                placed.add(key)
            continue
        fields.append(f)
    fields[:0] = [v for k, v in new.items() if v is not None and k not in placed]
    return b"\r\n".join(fields) + body


class Metrics:
    def __init__(self, started):
        self.started = started
        self.heartbeat = None
        self.sent = 0
        self.queue = 0
        self.failed = []
        self.lock = threading.Lock()

    def render(self):
        with self.lock:
            heartbeat, sent, queue, failed = self.heartbeat, self.sent, self.queue, list(self.failed)
        lines = [
            "# HELP send_later_heartbeat_timestamp_seconds Unix time of the last pass or the last server response while idle.",
            "# TYPE send_later_heartbeat_timestamp_seconds gauge",
        ]
        if heartbeat is not None:
            lines.append(f"send_later_heartbeat_timestamp_seconds {heartbeat:.3f}")
        lines += [
            "# HELP send_later_sent_total Messages sent since the service started.",
            "# TYPE send_later_sent_total counter",
            f"send_later_sent_total {sent}",
            "# HELP send_later_queue_messages Messages waiting in Send Later.",
            "# TYPE send_later_queue_messages gauge",
            f"send_later_queue_messages {queue}",
            "# HELP send_later_failed_message Messages in Send Later/Failed, by subject and reason.",
            "# TYPE send_later_failed_message gauge",
        ]
        counts = Counter((_label(subject), _label(reason)) for subject, reason in failed)
        for (subject, reason), count in counts.items():
            lines.append(f'send_later_failed_message{{subject="{subject}",reason="{reason}"}} {count}')
        return "\n".join(lines) + "\n"

    def healthy(self, now):
        last = self.heartbeat if self.heartbeat is not None else self.started
        return now - last < HEALTHY_FOR


def _label(value):
    return value[:LABEL_MAX].replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def serve_metrics(metrics, port, now=time.time, bind=""):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/metrics":
                code, text = 200, metrics.render()
            elif self.path == "/healthz":
                code, text = (200, "ok\n") if metrics.healthy(now()) else (500, "heartbeat too old\n")
            else:
                code, text = 404, "not found\n"
            data = text.encode()
            self.send_response(code)
            self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *args):
            pass

    server = ThreadingHTTPServer((bind, port), Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


@dataclass(frozen=True)
class Config:
    host: str = "mail.viktorbarzin.me"
    user: str = "me@viktorbarzin.me"
    password: str = field(default="", repr=False)
    folder: str = "Send Later"
    failed_folder: str = "Send Later/Failed"
    metrics_port: int = 9100

    @classmethod
    def from_env(cls, env):
        password = env.get("SEND_LATER_PASSWORD")
        if not password:
            raise SystemExit("SEND_LATER_PASSWORD is not set")
        return cls(
            host=env.get("SEND_LATER_HOST", cls.host),
            user=env.get("SEND_LATER_USER", cls.user),
            password=password,
            folder=env.get("SEND_LATER_FOLDER", cls.folder),
            failed_folder=env.get("SEND_LATER_FAILED_FOLDER", cls.failed_folder),
            metrics_port=int(env.get("SEND_LATER_METRICS_PORT", cls.metrics_port)),
        )


def connect_imap(config):
    imap = imaplib.IMAP4_SSL(config.host, 993, ssl_context=ssl.create_default_context(), timeout=SOCKET_TIMEOUT)
    try:
        imap.login(config.user, config.password)
        # Dovecot lists UIDPLUS and MOVE only after LOGIN. Older imaplib releases keep the greeting's list, and
        # without UIDPLUS a plain EXPUNGE would also purge messages another client marked \Deleted.
        typ, data = imap.capability()
        _check(typ, data, "CAPABILITY")
        imap.capabilities = tuple(_text(data[-1]).upper().split())
    except BaseException:
        imap.shutdown()
        raise
    return imap


def connect_smtp(config):
    smtp = smtplib.SMTP(config.host, 587, timeout=SOCKET_TIMEOUT)
    try:
        smtp.starttls(context=ssl.create_default_context())
        smtp.login(config.user, config.password)
    except BaseException:
        smtp.close()
        raise
    return smtp


class ImapError(imaplib.IMAP4.error):
    pass


def _text(data):
    if isinstance(data, (list, tuple)):
        return " ".join(_text(d) for d in data if d is not None)
    return data.decode("utf-8", "replace") if isinstance(data, bytes) else str(data)


def _check(typ, data, what):
    if typ != "OK":
        raise ImapError(f"{what}: {typ} {_text(data)}")
    return data


def _quote(name):
    return '"' + name.replace("\\", "\\\\").replace('"', '\\"') + '"'


def _refusals(refused):
    return "; ".join(f"{code} {_text(reply)} ({address})" for address, (code, reply) in refused.items())


def _quietly(action):
    try:
        action()
    except Exception:
        pass


def _fetch_records(data):
    records = []
    for item in data:
        if isinstance(item, tuple):
            records.append([item[0], item[1]])
        elif isinstance(item, bytes) and records and not re.match(rb"\d+ \(", item):
            records[-1][0] += item
    return records


@dataclass
class Item:
    uid: str
    flags: set
    headers: EmailMessage
    size: int = 0
    received: float | None = None

    @property
    def subject(self):
        return str(self.headers["Subject"] or "")

    @property
    def key(self):
        """Message-ID and INTERNALDATE, both kept by a rewrite or a move to Failed: finds the copy of a moved message."""
        return str(self.headers["Message-ID"] or "").strip() or None, self.received


@dataclass
class Full:
    flags: set
    internaldate: str
    raw: bytes


class SendLater:
    def __init__(self, imap, connect_smtp, config, metrics, clock, log):
        self.imap = imap
        self.connect_smtp = connect_smtp
        self.config = config
        self.metrics = metrics
        self.clock = clock
        self.log = log
        self.sent_folder = "Sent"
        self.failed_keys = set()

    def ensure_folders(self):
        listing = {}
        for item in _check(*self.imap.list(), "LIST"):
            if isinstance(item, tuple):
                line, name = item[0], item[1].decode("utf-8", "replace")
            elif item:
                line, name = item, None
            else:
                continue
            match = LIST_LINE.match(line)
            if not match:
                continue
            if name is None:
                name = match["name"].decode("utf-8", "replace")
                if name.startswith('"'):
                    name = name[1:-1].replace('\\"', '"').replace("\\\\", "\\")
            listing[name] = match["attrs"].decode().lower().split()
        for name in (self.config.folder, self.config.failed_folder):
            if name not in listing:
                _check(*self.imap.create(_quote(name)), f"CREATE {name}")
                self.log(f"created folder {name!r}")
            _check(*self.imap.subscribe(_quote(name)), f"SUBSCRIBE {name}")
        self.sent_folder = next((name for name, attrs in listing.items() if "\\sent" in attrs), "Sent")

    def process(self):
        """One pass over Send Later. Returns (changed anything, next due time or None)."""
        now = self.clock()
        self._refresh_failed()
        self._select(self.config.folder)
        items = self._headers(self._search(), "SUBJECT", "MESSAGE-ID")
        self.metrics.queue = len(items)
        copies = {item.key for item in items if SEEN in item.flags and not item.flags & MOVING}
        dirty, next_due = False, None
        for item in items:
            if (REWRITING in item.flags and item.key in copies) or (FAILING in item.flags and item.key in self.failed_keys):
                self._delete(item.uid)
                self.log(f"finish move of {item.subject!r}")
                dirty = True
                continue
            decision = Fail(TOO_LARGE_REASON) if item.size > MAX_SIZE else decide(item.subject, item.flags, now)
            match decision:
                case Wait(send_at):
                    next_due = send_at if next_due is None else min(next_due, send_at)
                case Rewrite(subject):
                    self._rewrite(item, subject)
                case Send(subject):
                    self._send(item, subject, now)
                case Fail(reason):
                    self._fail(item, reason)
            dirty = dirty or not isinstance(decision, Wait)
        self.metrics.heartbeat = now.timestamp()
        return dirty, next_due

    def wait(self, timeout):
        """IDLE on Send Later until it changes or timeout seconds pass. Every response the server sends moves the
        heartbeat, so a live connection keeps /healthz passing on a quiet mailbox."""
        if any(self.imap.untagged_responses.get(kind) for kind in CHANGES):
            return
        with self.imap.idle(duration=timeout) as idler:
            for kind, _ in idler:
                self.metrics.heartbeat = self.clock().timestamp()
                if kind in CHANGES:
                    break

    def _select(self, folder, readonly=False):
        _check(*self.imap.select(_quote(folder), readonly), f"SELECT {folder}")
        self.imap.untagged_responses.clear()

    def _search(self):
        data = _check(*self.imap.uid("SEARCH", "UNDELETED"), "SEARCH")
        return [uid.decode() for uid in data[0].split()] if data and data[0] else []

    def _headers(self, uids, *names):
        if not uids:
            return []
        parts = f"(UID FLAGS INTERNALDATE RFC822.SIZE BODY.PEEK[HEADER.FIELDS ({' '.join(names)})])"
        data = _check(*self.imap.uid("FETCH", ",".join(uids), parts), "FETCH headers")
        items = []
        for meta, literal in _fetch_records(data):
            uid = re.search(rb"UID (\d+)", meta)
            if uid:
                flags = {f.decode() for f in imaplib.ParseFlags(meta)}
                headers = email.message_from_bytes(literal, _class=EmailMessage, policy=email.policy.default)
                size = re.search(rb"RFC822\.SIZE (\d+)", meta)
                received = imaplib.Internaldate2tuple(meta)
                items.append(Item(uid[1].decode(), flags, headers, int(size[1]) if size else 0,
                                  received and time.mktime(received)))
        return items

    def _full(self, uid):
        data = _check(*self.imap.uid("FETCH", uid, "(UID FLAGS INTERNALDATE BODY.PEEK[])"), "FETCH message")
        for meta, literal in _fetch_records(data):
            internaldate = re.search(rb'INTERNALDATE ("[^"]*")', meta)
            return Full({f.decode() for f in imaplib.ParseFlags(meta)},
                        internaldate[1].decode() if internaldate else None, literal)
        return None

    def _append(self, folder, flags, internaldate, raw):
        flag_list = "(" + " ".join(sorted(flags)) + ")" if flags else None
        _check(*self.imap.append(_quote(folder), flag_list, internaldate, raw), f"APPEND {folder}")

    def _store(self, uid, op, flag):
        _check(*self.imap.uid("STORE", uid, op, f"({flag})"), f"STORE {op} {flag}")

    def _delete(self, uid):
        self._store(uid, "+FLAGS.SILENT", "\\Deleted")
        if "UIDPLUS" in self.imap.capabilities:
            _check(*self.imap.uid("EXPUNGE", uid), "UID EXPUNGE")
        else:
            _check(*self.imap.expunge(), "EXPUNGE")

    def _rewrite(self, item, subject):
        full = self._full(item.uid)
        if full is None:
            return
        raw = set_headers(full.raw, {"Subject": subject, ERROR_HEADER: None})
        self._store(item.uid, "+FLAGS.SILENT", REWRITING)
        flags = full.flags - {"\\Recent", "\\Deleted"} - MOVING | {SEEN}
        self._append(self.config.folder, flags, full.internaldate, raw)
        self._delete(item.uid)
        self.log(f"rewrite {item.subject!r} -> {subject!r}")

    def _fail(self, item, reason, full=None):
        if item.size > MAX_SIZE:
            return self._fail_too_large(item)
        full = full or self._full(item.uid)
        if full is None:
            return
        flags = full.flags - {"\\Recent", "\\Deleted", SEEN, SENDING} - MOVING
        self._store(item.uid, "+FLAGS.SILENT", FAILING)
        self._append(self.config.failed_folder, flags, full.internaldate, set_header(full.raw, ERROR_HEADER, reason))
        self._delete(item.uid)
        self.log(f"fail {item.subject!r}: {reason}")

    def _fail_too_large(self, item):
        self._store(item.uid, "-FLAGS.SILENT", f"{SEEN} {SENDING}")
        self._store(item.uid, "+FLAGS.SILENT", TOO_LARGE)
        self._move(item.uid, self.config.failed_folder)
        self.log(f"fail {item.subject!r}: {TOO_LARGE_REASON} ({item.size} bytes)")

    def _move(self, uid, folder):
        """UID MOVE (RFC 6851) where the server lists MOVE: one atomic step that touches no other message."""
        if "MOVE" in self.imap.capabilities:
            _check(*self.imap.uid("MOVE", uid, _quote(folder)), f"MOVE {folder}")
        else:
            _check(*self.imap.uid("COPY", uid, _quote(folder)), f"COPY {folder}")
            self._delete(uid)

    def _send(self, item, subject, now):
        full = self._full(item.uid)
        if full is None:
            return
        out = prepare_for_send(full.raw, subject, now, default_from=self.config.user)
        if not out.recipients:
            return self._fail(item, "refused: no recipients", full)
        self._store(item.uid, "+FLAGS.SILENT", SENDING)
        try:
            smtp = self.connect_smtp()
        except (OSError, smtplib.SMTPException):
            self._store(item.uid, "-FLAGS.SILENT", SENDING)
            raise
        try:
            refused = smtp.sendmail(out.envelope_from, out.recipients, out.for_smtp())
        except smtplib.SMTPRecipientsRefused as e:
            return self._fail(item, "refused: " + _refusals(e.recipients), full)
        except smtplib.SMTPResponseException as e:
            return self._fail(item, f"refused: {e.smtp_code} {_text(e.smtp_error)}", full)
        finally:
            _quietly(smtp.quit)
        self.metrics.sent += 1
        self.log(f"send {item.subject!r} to {len(out.recipients)} recipients")
        try:
            self._append(self.sent_folder, {"\\Seen"}, None, out.for_sent())
        except ImapError:
            return self._fail(item, "sent, but filing in Sent failed", full)
        if refused:
            return self._fail(item, "sent, but refused for: " + _refusals(refused), full)
        self._delete(item.uid)

    def _refresh_failed(self):
        self._select(self.config.failed_folder, readonly=True)
        items = self._headers(self._search(), "SUBJECT", "MESSAGE-ID", ERROR_HEADER.upper())
        self.metrics.failed = [(item.subject, str(item.headers[ERROR_HEADER] or "")
                                or (TOO_LARGE_REASON if TOO_LARGE in item.flags else "unknown")) for item in items]
        self.failed_keys = {item.key for item in items}


def idle_timeout(now, next_due):
    if next_due is None:
        return IDLE_REFRESH
    return min(IDLE_REFRESH, max(1, math.ceil((next_due - now).total_seconds())))


def run(config, metrics, *, connect_imap, connect_smtp, clock, sleep, log):
    delay = BACKOFF_START
    while True:
        imap = None
        try:
            imap = connect_imap()
            service = SendLater(imap, connect_smtp, config, metrics, clock, log)
            service.ensure_folders()
            log(f"connected to {config.host} as {config.user}")
            while True:
                dirty, next_due = service.process()
                delay = BACKOFF_START
                if not dirty:
                    service.wait(idle_timeout(clock(), next_due))
        except (imaplib.IMAP4.error, smtplib.SMTPException, OSError) as e:
            log(f"reconnect in {delay}s after {type(e).__name__}: {e}")
            if imap is not None:
                _quietly(imap.logout)
            sleep(delay)
            delay = min(delay * 2, BACKOFF_MAX)


def main():
    config = Config.from_env(os.environ)
    metrics = Metrics(started=time.time())
    serve_metrics(metrics, config.metrics_port)
    run(config, metrics,
        connect_imap=lambda: connect_imap(config),
        connect_smtp=lambda: connect_smtp(config),
        clock=lambda: datetime.now(UTC),
        sleep=time.sleep,
        log=lambda line: print(line, flush=True))


if __name__ == "__main__":
    main()
