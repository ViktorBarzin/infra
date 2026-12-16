"""Per-link saved state: the values and the write limit (2026-12-16).

A Bundle published with ``state`` on lets whoever holds one of its public
links ``/p/<token>/`` keep up to 4096 bytes of UTF-8 text, the same on every
device. The pages shell reads and writes it for the sandboxed page
(``pages:state``) through anonymous GET and PUT ``/_state/<token>``: the link
is the capability, as it is for reading the page.

This module holds only the storage: one file per token in the state dir, a
persistent volume outside the viktor/pages clone. So a republish, which
rewrites the Bundle dir, keeps the value, and git never holds it. Whether a
token may use state is the Bundle marker's business (``bundles.state_enabled``).
"""

from __future__ import annotations

import collections
import os
import secrets
import threading
import time

MAX_STATE_BYTES = 4096
WRITES_PER_MINUTE = 30
WINDOW_SECONDS = 60.0


def now() -> float:
    """Seam for tests."""
    return time.monotonic()


def _path(state_dir: str, token: str) -> str:
    # Callers pass tokens that matched bundles.CAP_RE (32 lowercase hex), so
    # the name cannot leave the state dir. Temp files carry a dot and a
    # suffix, so they never look like a token.
    return os.path.join(state_dir, token)


def read(state_dir: str, token: str) -> str | None:
    """The saved text, or None when nothing is saved."""
    try:
        with open(_path(state_dir, token), "rb") as fh:
            data = fh.read(MAX_STATE_BYTES + 1)
    except FileNotFoundError:
        return None
    return data.decode("utf-8")


def write(state_dir: str, token: str, data: bytes) -> None:
    """Replace the saved text in one step: a reader sees the old or the new."""
    path = _path(state_dir, token)
    tmp = f"{path}.{secrets.token_hex(4)}.tmp"
    with open(tmp, "wb") as fh:
        fh.write(data)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, path)


def forget(state_dir: str, tokens: list[str]) -> None:
    """Delete the values of links that no longer exist."""
    if not state_dir:
        return
    for token in tokens:
        try:
            os.unlink(_path(state_dir, token))
        except FileNotFoundError:
            pass


class WriteLimit:
    """At most WRITES_PER_MINUTE writes per token in any 60-second window.

    In memory: pages-publish runs one replica, and a restart forgetting the
    window costs at most one extra minute of writes. Only tokens with state
    on reach it, so it holds at most one entry per such link.
    """

    def __init__(self) -> None:
        self._seen: dict[str, collections.deque[float]] = {}
        self._lock = threading.Lock()

    def allow(self, token: str) -> float:
        """0 when the write may go ahead, else the seconds until it may."""
        t = now()
        with self._lock:
            q = self._seen.setdefault(token, collections.deque())
            while q and t - q[0] >= WINDOW_SECONDS:
                q.popleft()
            if len(q) >= WRITES_PER_MINUTE:
                return WINDOW_SECONDS - (t - q[0])
            q.append(t)
            return 0.0
