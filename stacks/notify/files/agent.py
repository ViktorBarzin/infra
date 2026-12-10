"""The Agent switch: which alerts the alert fixer leaves alone.

The alert fixer in claude-agent-service gives every firing warning and
critical alert to an agent, which fixes the root cause, silences an outside
outage, or opens a T3 thread for Viktor (docs/architecture/alert-fixer.md).
Every alert starts on. An admin switches one off, per alertname and for
everyone, on the settings page (page.py).

This keeps the alertnames switched off in STATE_DIR/agent-off.json as
{"off": [...]}. The adapter serves the same document at GET /agent-off on
the webhook port, where the fixer reads it before each run. A missing or
damaged file means nothing is off.
"""

import json
import logging
import threading

import subs

log = logging.getLogger("notify-agent")

SEVERITIES = ("warning", "critical")


def switchable(severity) -> bool:
    """Only warning and critical alerts go to the agent, so only they get a switch."""
    return severity in SEVERITIES


class AgentOff:
    def __init__(self, path=None):
        self.path = path
        self._lock = threading.Lock()
        self._off = set()
        if path:
            try:
                with open(path) as f:
                    loaded = json.load(f)
                names = loaded.get("off") if isinstance(loaded, dict) else None
                self._off = {n for n in names or [] if isinstance(n, str) and subs.ALERTNAME.fullmatch(n)}
            except (OSError, ValueError) as e:
                if not isinstance(e, FileNotFoundError):
                    log.warning("ignoring %s: %s", path, e)

    def on(self, name: str) -> bool:
        with self._lock:
            return name not in self._off

    def names(self) -> list:
        with self._lock:
            return sorted(self._off)

    def document(self) -> dict:
        return {"off": self.names()}

    def switch(self, name: str, on: bool, was: bool):
        """Turn the agent on or off for one alertname. `was` is the state the
        page showed; if it no longer holds, someone else switched it since,
        and this raises subs.Conflict without changing anything. A failed
        save raises subs.Unavailable and also changes nothing."""
        with self._lock:
            current = name not in self._off
            if current != was:
                raise subs.Conflict("Someone switched the agent for %s since you opened the page. It is %s now."
                                    % (name, "on" if current else "off"))
            new = self._off - {name} if on else self._off | {name}
            if self.path:
                try:
                    subs.write_private(self.path, {"off": sorted(new)})
                except OSError as e:
                    raise subs.Unavailable("could not save %s: %s" % (self.path, e)) from e
            self._off = new
