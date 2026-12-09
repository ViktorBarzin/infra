"""Forgejo issues for critical alerts: the notify pipe's issue Channel.

A firing alert files an issue on viktor/infra labelled `broken`, which
dispatches the issue-responder fixer (.claude/agents/issue-responder.md),
when all of these hold (Viktor, 2026-12-09):

- the alert has severity="critical";
- an admin turned issues on for its alertname on the settings page (page.py).
  This is one switch per alertname for everyone, kept in STATE_DIR
  (Switches). Every alert starts off;
- no open issue carries its marker, "[alert: <alertname>]", at the end of
  the title. With one open, a firing adds at most one comment per 6 h;
- no issue with the marker was closed in the last 6 h;
- fewer than 5 issues were filed in the last hour, across all alerts. A
  skipped one is logged, and the next notification tries again.

A resolve comments once on the open issue, saying when it resolved, and
leaves it open: the fixer closes it. The `alert` label goes on too when
viktor/infra has one.

Most repos here are public, infra included. The body holds the alert's
labels and its summary, description and runbook_url annotations, and drops
any value that holds an email address or a public IP address, and any label
that names a person or a secret.

The token is error-bot's (Vault secret/error-bridge, forgejo_token):
write:issue on viktor/infra, and not the fixer's own account, whose issues
the fixer ignores.
"""

import datetime
import ipaddress
import json
import logging
import re
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

import subs
from subs import Unavailable

log = logging.getLogger("notify-issues")

WINDOW_S = 6 * 3600
CAP = 5
CAP_WINDOW_S = 3600
LABELS = ("broken", "alert")
PAGES = 10

EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}")
IPV4 = re.compile(r"(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?![\d.])")
IPV6 = re.compile(r"(?<![0-9A-Fa-f:])(?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}(?![0-9A-Fa-f:])")
# Label names that point at a person or a secret: dropped whatever the value.
PRIVATE_KEY = re.compile(r"(?i)^(recipient|user|username|email|person)$|token|secret|passw|api_?key")
ANNOTATIONS = (("summary", "Summary"), ("description", "Description"), ("runbook_url", "Runbook"))
RESULTS = ("filed", "commented", "resolved", "quiet", "closed_recently", "capped", "no_issue", "failed")


def marker(name: str) -> str:
    return "[alert: %s]" % name


def safe(value: str) -> bool:
    """False when the text holds an email address or an IP address that is
    not private."""
    if EMAIL.search(value):
        return False
    for found in IPV4.findall(value) + IPV6.findall(value):
        try:
            ip = ipaddress.ip_address(found)
        except ValueError:
            continue
        if not ip.is_private:
            return False
    return True


def _text(value: str, limit: int = 2000) -> str:
    """Plain text for Markdown: no mentions, no code fences, bounded."""
    value = "".join(c for c in value if c == "\n" or c >= " ")
    return value.replace("@", "@​").replace("```", "'''")[:limit]


def _title(summary: str, limit: int = 120) -> str:
    """A summary's first sentence, cut at a word to at most `limit` characters."""
    text = " ".join(summary.split())
    first = re.split(r"(?<=[.!?])\s", text, maxsplit=1)[0]
    if len(first) > limit:
        first = first[:limit].rsplit(" ", 1)[0] + "\u2026"
    return _text(first, limit + 1)


def clean(mapping: dict) -> dict:
    return {
        k: v for k, v in sorted((mapping or {}).items())
        if isinstance(v, str) and not PRIVATE_KEY.search(k) and safe(k) and safe(v)
    }


def alertname(payload: dict) -> str:
    for source in (payload.get("groupLabels"), payload.get("commonLabels")):
        if (source or {}).get("alertname"):
            return source["alertname"]
    alerts = payload.get("alerts") or [{}]
    return (alerts[0].get("labels") or {}).get("alertname", "")


def critical_alerts(payload: dict) -> list:
    alerts = payload.get("alerts") or []
    if payload.get("status") != "resolved":
        alerts = [a for a in alerts if a.get("status") == "firing"]
    return [a for a in alerts if (a.get("labels") or {}).get("severity") == "critical"]


def when(stamp) -> str:
    """An Alertmanager time or epoch seconds -> "2026-12-09 11:30 UTC"."""
    if isinstance(stamp, (int, float)):
        at = datetime.datetime.fromtimestamp(stamp, datetime.timezone.utc)
    else:
        try:
            at = datetime.datetime.fromisoformat(str(stamp).replace("Z", "+00:00"))
        except ValueError:
            return str(stamp)
        if at.year < 2000:
            return "unknown"
    return at.astimezone(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M UTC")


def render(payload: dict) -> dict:
    """-> {"title", "body", "labels"}: the issue a firing group files."""
    name = alertname(payload)
    alerts = critical_alerts(payload) or payload.get("alerts") or [{}]
    first = alerts[0]
    labels = clean(first.get("labels"))
    annotations = clean(first.get("annotations"))
    title = "%s %s" % (_title(annotations.get("summary", "")) or "%s is firing" % name, marker(name))
    lines = [
        "Prometheus alert **%s** is firing with severity **%s**. The notify adapter filed this issue "
        "because issues are turned on for this alert at https://notify.viktorbarzin.me/a/%s."
        % (name, labels.get("severity", "critical"), urllib.parse.quote(name)),
        "",
        "- Alertname: `%s`" % name,
        "- Severity: %s" % labels.get("severity", "critical"),
    ]
    for key, label in ANNOTATIONS:
        if annotations.get(key):
            lines.append("- %s: %s" % (label, _text(annotations[key]).replace("\n", " ")))
    lines.append("- Started: %s" % _text(str(first.get("startsAt") or "unknown")))
    generator = str(first.get("generatorURL") or "")
    if generator and safe(generator):
        lines.append("- Source: %s" % _text(generator))
    lines += [
        "- Alerts in the group: %d" % len(alerts),
        "",
        "Labels of the first alert:",
        "",
        "```",
    ] + ["%s=%s" % (_text(k, 100), _text(v, 300)) for k, v in labels.items()] + [
        "```",
        "",
        "One open issue per alert: the `%s` marker in the title finds it. While the alert keeps firing, "
        "this issue gets at most one comment per 6 hours. A resolve adds a comment and leaves the issue "
        "open. After a close, nothing is filed for this alert for 6 hours." % marker(name),
    ]
    return {"title": title, "body": "\n".join(lines), "labels": list(LABELS)}


def firing_comment(payload: dict) -> str:
    alerts = critical_alerts(payload)
    return "The alert is still firing (%d alert%s in the group), %s." % (
        len(alerts), "" if len(alerts) == 1 else "s", when(time.time()))


def resolved_comment(payload: dict) -> str:
    ends = [a.get("endsAt") for a in payload.get("alerts") or [] if a.get("endsAt")]
    return "The alert resolved at %s. This issue stays open until someone closes it." % (
        when(max(ends)) if ends else when(time.time()))


class _Stored:
    """A small JSON document in STATE_DIR, saved privately on every change."""

    def __init__(self, path=None):
        self.path = path
        self.lock = threading.Lock()
        self.data = {}
        if path:
            try:
                with open(path) as f:
                    loaded = json.load(f)
                if isinstance(loaded, dict):
                    self.data = loaded
            except (OSError, ValueError):
                pass

    def save(self):
        if self.path:
            try:
                subs.write_private(self.path, self.data)
            except OSError as e:
                log.warning("could not save %s: %s", self.path, e)


class Switches(_Stored):
    """Which alertnames may file issues: {alertname: {"at": epoch, "by": username}}."""

    def on(self, name: str) -> bool:
        with self.lock:
            return name in self.data

    def names(self) -> list:
        with self.lock:
            return sorted(self.data)

    def set(self, name: str, on: bool, by: str):
        with self.lock:
            if on:
                self.data[name] = {"at": time.time(), "by": by}
            else:
                self.data.pop(name, None)
            self.save()


class Ledger(_Stored):
    """What the filer did: filing times (for the cap) and, per issue number,
    when it last wrote, last saw a firing and last noted a resolve."""

    def filed_since(self, since: float) -> int:
        with self.lock:
            return sum(1 for t in self.data.get("filed", []) if t > since)

    def issue(self, number: int) -> dict:
        with self.lock:
            return dict(self.data.get("issues", {}).get(str(number), {}))

    def record(self, number: int, now: float, filed=False, **fields):
        with self.lock:
            if filed:
                self.data["filed"] = [t for t in self.data.get("filed", []) if now - t < CAP_WINDOW_S] + [now]
            entries = self.data.setdefault("issues", {})
            entries.setdefault(str(number), {}).update(fields)
            # Forget issues nobody has touched in 30 days.
            for key in [k for k, v in entries.items() if now - max(v.values(), default=now) > 30 * 86400]:
                del entries[key]
            self.save()


class Forgejo:
    """The viktor/infra calls the filer makes. Issue times come back as
    epoch seconds in `created_at` and `closed_at`."""

    def __init__(self, api: str, repo: str, token_file: str, timeout: float = 10):
        self.base = "%s/repos/%s" % (api.rstrip("/"), repo)
        self.token_file = token_file
        self.timeout = timeout

    def _call(self, method, path, params=None, data=None):
        try:
            with open(self.token_file) as f:
                token = f.read().strip()
        except OSError as e:
            raise Unavailable("no Forgejo token: %s" % e) from e
        url = self.base + path + ("?" + urllib.parse.urlencode(params) if params else "")
        headers = {"Authorization": "token " + token, "Accept": "application/json"}
        body = None
        if data is not None:
            body = json.dumps(data).encode()
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(url, data=body, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                raw = resp.read()
        except urllib.error.HTTPError as e:
            raise Unavailable("%s %s returned %d" % (method, path, e.code)) from e
        except (urllib.error.URLError, OSError) as e:
            raise Unavailable("%s %s: %s" % (method, path, e)) from e
        return json.loads(raw) if raw else None

    @staticmethod
    def _epoch(stamp):
        if not stamp:
            return None
        return datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp()

    def _issues(self, params) -> list:
        out = []
        for page in range(1, PAGES + 1):
            batch = self._call("GET", "/issues", dict(params, type="issues", limit=50, page=page)) or []
            out += [dict(i, created_at=self._epoch(i.get("created_at")), closed_at=self._epoch(i.get("closed_at")))
                    for i in batch]
            if len(batch) < 50:
                break
        return out

    def label_ids(self) -> dict:
        return {l["name"]: l["id"] for l in self._call("GET", "/labels", {"limit": 50}) or []}

    def open_issues(self) -> list:
        return self._issues({"state": "open"})

    def closed_since(self, since: float) -> list:
        stamp = datetime.datetime.fromtimestamp(since, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        return [i for i in self._issues({"state": "closed", "since": stamp}) if (i["closed_at"] or 0) >= since]

    def create(self, title: str, body: str, label_ids: list) -> dict:
        return self._call("POST", "/issues", data={"title": title, "body": body, "labels": label_ids}) or {}

    def comment(self, number: int, body: str):
        self._call("POST", "/issues/%d/comments" % number, data={"body": body})


def _with_marker(found: list, name: str):
    """The newest issue whose title ends with this alert's marker."""
    hits = [i for i in found if str(i.get("title") or "").rstrip().endswith(marker(name))]
    return max(hits, key=lambda i: i.get("number") or 0) if hits else None


class Filer:
    def __init__(self, forgejo, switches: Switches, ledger: Ledger, clock=time.time):
        self.forgejo = forgejo
        self.switches = switches
        self.ledger = ledger
        self.clock = clock
        self._lock = threading.Lock()
        self.counts = {r: 0 for r in RESULTS}

    def handle(self, payload: dict) -> str:
        """Act on one Alertmanager group. -> what happened (RESULTS, or
        "not_critical" / "off" without asking Forgejo anything)."""
        name = alertname(payload)
        if not critical_alerts(payload):
            return "not_critical"
        if not self.switches.on(name):
            return "off"
        with self._lock:
            try:
                result = self._act(name, payload)
            except Unavailable as e:
                log.error("issue for %s: forgejo unavailable: %s", name, e)
                result = "failed"
            self.counts[result] = self.counts.get(result, 0) + 1
        log.info("issue %s alertname=%s status=%s", result, name, payload.get("status"))
        return result

    def _act(self, name: str, payload: dict) -> str:
        now = self.clock()
        current = _with_marker(self.forgejo.open_issues(), name)
        if payload.get("status") == "resolved":
            if current is None:
                return "no_issue"
            seen = self.ledger.issue(current["number"])
            if seen.get("noted_resolve", 0) >= seen.get("firing", current.get("created_at") or 0):
                return "quiet"
            self.forgejo.comment(current["number"], resolved_comment(payload))
            self.ledger.record(current["number"], now, noted_resolve=now)
            return "resolved"
        if current is not None:
            number = current["number"]
            last = self.ledger.issue(number).get("wrote", current.get("created_at") or 0)
            if now - last < WINDOW_S:
                self.ledger.record(number, now, firing=now)
                return "quiet"
            self.forgejo.comment(number, firing_comment(payload))
            self.ledger.record(number, now, firing=now, wrote=now)
            return "commented"
        if _with_marker(self.forgejo.closed_since(now - WINDOW_S), name) is not None:
            return "closed_recently"
        if self.ledger.filed_since(now - CAP_WINDOW_S) >= CAP:
            log.warning("issue cap: %d issues filed in the last hour, not filing %s", CAP, name)
            return "capped"
        ids = self.forgejo.label_ids()
        if "broken" not in ids:
            log.error("issue for %s: viktor/infra has no broken label", name)
            return "failed"
        issue = render(payload)
        created = self.forgejo.create(issue["title"], issue["body"], [ids[l] for l in LABELS if l in ids])
        number = created.get("number")
        if not number:
            raise Unavailable("forgejo filed no issue")
        self.ledger.record(number, now, filed=True, firing=now, wrote=now)
        log.info("filed issue #%s for %s", number, name)
        return "filed"

    def dry_run(self, payload: dict) -> dict:
        """The issue handle() would file for this payload, and the checks it
        can make without Forgejo. Calls nothing."""
        name = alertname(payload)
        critical = bool(critical_alerts(payload))
        enabled = self.switches.on(name)
        filed = self.ledger.filed_since(self.clock() - CAP_WINDOW_S)
        if not critical:
            decision = "never files: no firing alert in the group has severity critical"
        elif not enabled:
            decision = "files nothing: issues are off for %s" % name
        elif filed >= CAP:
            decision = "files nothing now: the cap of %d issues an hour is reached" % CAP
        else:
            decision = ("files this issue unless one with the marker is open (then at most a comment "
                        "per 6 h) or closed in the last 6 h; Forgejo was not asked")
        return {"alertname": name, "critical": critical, "enabled": enabled, "filed_last_hour": filed,
                "cap": CAP, "decision": decision, "issue": render(payload)}

    def metrics(self) -> list:
        lines = [
            "# HELP notify_issues_total Alert groups the issue Channel acted on, by result.",
            "# TYPE notify_issues_total counter",
        ]
        with self._lock:
            for r in RESULTS:
                lines.append('notify_issues_total{result="%s"} %d' % (r, self.counts.get(r, 0)))
        lines += [
            "# HELP notify_issue_alerts Alertnames that may file issues.",
            "# TYPE notify_issue_alerts gauge",
            "notify_issue_alerts %d" % len(self.switches.names()),
        ]
        return lines
