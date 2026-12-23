#!/usr/bin/env python3
"""Replay the last N days of devvm sessions into the Session viewer (spec 006).

  sudo scripts/session-viewer/backfill.py [--days 30] [--user NAME]... [--dry-run | --check]

The one-off backfill and the rebuild path when the viewer's data is lost
(backfill.last-30-days, store.archive-unharmed US4.2). It asks the Session
store which transcripts had activity in the last N days: main Claude Code
sessions from claude.lines and main Codex threads from claude.codex_lines.
It never lists a directory (backfill.disk-limit). Codex threads outside a
dated ~/.codex/sessions/YYYY/MM/DD folder (archived_sessions) are skipped:
the plugin would walk the folder three levels up, which is /home. Only users
whose own Langfuse settings exist are replayed: ~/.claude/langfuse.json for
Claude Code and ~/.codex/langfuse.json for Codex, both written by
t3-provision-users (scripts/workstation/session_viewer_client.py).

A transcript deleted from disk since the store ingested it is written back
from the store (`homelab claude-sessions restore --session`) under
~/.cache/langfuse-backfill, as its owner, and replayed from there. The hourly
ingest does not ship ~/.cache, and the copy stays, so a rerun finds it and
the plugin's records of it again.

Each transcript goes through the same plugin that traces live sessions, as
its owner, under the Session store ingest's disk read limit and a time limit
per replay. A Claude Code replay gets the environment the managed hook
(playbooks/files/devvm/langfuse-claude-hook) builds, from that hook's own
code, with a longer export timeout and span queue, on the same pre-built
Python environment. The
plugins remember what they handed on
(~/.claude/state/langfuse_state.json and <rollout>.jsonl.langfuse), so a
second run does not send a turn twice (backfill.no-duplicates). This script
keeps no state of its own beyond the restored copies, and never touches theirs.

A replay that exits 0 proves little. The Claude plugin exits 0 on every error
and records turns as sent before its flush, which it caps at 5 s; a dropped
flush loses those turns for good. So after the replays the script counts each
session's traces in the viewer (one v2 metrics request per session) against
the Session store's turn count, and names every session that is missing or
short. That comparison is the real check; --check runs it alone, later, once
ingestion has caught up. The store count is an upper bound: a prompt with no
reply, a "[Request interrupted by user]" marker and turns a fork copied from
another session make no trace, so "short by 1" is a lead, "missing" is a
failure. To resend one Claude session: delete its traces in the viewer,
remove the plugin state key the check prints from the owner's
~/.claude/state/langfuse_state.json, and run again with --user. Moving the
whole file aside resends every session of that user, duplicating the
observations of every trace still in the viewer.

Before sending it prints the counts, then makes one health call per Langfuse
address and one authenticated call per key pair, and stops at the first
answer that is not 200; the count check stops the same way. Run as root.
Exit 0 done; 1 stopped at a 401, 403, 429 or other refusal; 3 a replay
failed; 4 a session is missing from the viewer.
"""

import argparse
import base64
import dataclasses
import hashlib
import importlib.util
import json
import os
import pwd
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from types import ModuleType
from typing import Callable, Optional, Protocol, TextIO

HOMELAB = "/usr/local/bin/homelab"
CODEX_PLUGIN_ENTRY = "/opt/langfuse/codex-observability-plugin/dist/index.mjs"
# Same limits as playbooks/files/devvm/claude-sessions-ingest.service.
IO_READ_LIMIT = "/dev/mapper/ubuntu--vg-ubuntu--lv 60"
NICE = "15"
# systemd stops a replay that runs longer, so one stuck replay cannot hold the disk.
# A 9,000-turn session needed more than 10 minutes.
REPLAY_TIME_LIMIT_S = 3600
# Only a rollout in a day folder bounds the Codex plugin's subagent walk to ~/.codex/sessions.
CODEX_DATED_ROLLOUT = re.compile(r"\.codex/sessions/\d{4}/\d{2}/\d{2}/[^/]+\.jsonl")
# A transcript deleted from disk is written back here from the Session store,
# relative to the home. The hourly ingest does not ship ~/.cache, and the copy
# stays so a rerun finds it, and the plugin's records of it, again.
RESTORE_DIR = os.path.join(".cache", "langfuse-backfill")
# The managed Claude Code hook, which playbooks/devvm.yml installs as
# /usr/local/libexec/langfuse/claude-hook.
CLAUDE_WRAPPER_PATH = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))),
                                   "playbooks", "files", "devvm", "langfuse-claude-hook")
# A replay emits a whole session at once. On large sessions the OTel SDK's
# default queue of 2048 spans overflowed, and the live hook's 3 s export timeout
# (the SDK's 5 s too) timed out batches; both dropped spans the plugin had
# already marked sent.
CLAUDE_REPLAY_ENV = {"OTEL_BSP_MAX_QUEUE_SIZE": "1000000", "LANGFUSE_TIMEOUT": "60"}
STOP_STATUSES = (401, 403, 429)
STORE_TS = "%Y-%m-%d %H:%M:%S"

CLAUDE = "Claude Code"
CODEX = "Codex"


Row = dict[str, object]


def _load_claude_wrapper() -> ModuleType:
    spec = importlib.util.spec_from_loader("langfuse_claude_hook", loader=None)
    assert spec is not None
    mod = importlib.util.module_from_spec(spec)
    with open(CLAUDE_WRAPPER_PATH) as f:
        exec(compile(f.read(), CLAUDE_WRAPPER_PATH, "exec"), mod.__dict__)
    return mod


CLAUDE_WRAPPER = _load_claude_wrapper()
# The plugin on the pre-built environment, as the managed hook runs it.
CLAUDE_HOOK = [CLAUDE_WRAPPER.PYTHON, *CLAUDE_WRAPPER.HOOK_ARGS]


class SqlSource(Protocol):
    def rows(self, query: str) -> list[Row]: ...


class Http(Protocol):
    def get(self, url: str, auth: Optional[tuple[str, str]] = None) -> int: ...

    def get_json(self, url: str, auth: Optional[tuple[str, str]] = None) -> tuple[int, object]: ...


class Runner(Protocol):
    def run(self, argv: list[str], stdin: str, env: dict[str, str]) -> int: ...


class Restorer(Protocol):
    def restore(self, user: str, session_id: str, root: str) -> bool: ...


@dataclass(frozen=True)
class Keys:
    base_url: str
    public_key: str
    secret_key: str


@dataclass(frozen=True)
class UserSettings:
    home: str
    claude_env: Optional[dict[str, str]]  # the managed hook's env for ~/.claude/langfuse.json
    codex: Optional[Keys]

    def keys(self, tool: str) -> Optional[Keys]:
        if tool == CODEX:
            return self.codex
        if self.claude_env is None:
            return None
        e = self.claude_env
        return Keys(e["LANGFUSE_BASE_URL"], e["LANGFUSE_PUBLIC_KEY"], e["LANGFUSE_SECRET_KEY"])


@dataclass(frozen=True)
class Session:
    tool: str
    os_user: str
    session_id: str
    transcript: str
    first_ts: str
    last_ts: str
    turns: int  # the Session store's count for the whole transcript


@dataclass
class Deps:
    sql: SqlSource
    http: Http
    runner: Runner
    home_of: Callable[[str], str]
    out: TextIO
    restorer: Restorer


# ----- Session store -----

def parse_json_each_row(text: str) -> list[Row]:
    rows: list[Row] = []
    for line in text.splitlines():
        if line.strip():
            row = json.loads(line)
            if not isinstance(row, dict):
                raise RuntimeError(f"session store row is not an object: {line[:80]}")
            rows.append(row)
    return rows


class HomelabSql:
    """`homelab claude-sessions sql` with the reader credentials in /etc/claude-sessions/reader.env."""

    def rows(self, query: str) -> list[Row]:
        r = subprocess.run([HOMELAB, "claude-sessions", "sql", "-", "--format", "JSONEachRow"],
                           input=query, capture_output=True, text=True, check=False)
        if r.returncode != 0:
            raise RuntimeError(f"session store query failed: {r.stderr.strip()}")
        return parse_json_each_row(r.stdout)


def claude_query(days: int) -> str:
    # Sessions active in the window, counted over their whole transcript, as
    # the plugin replays it. A turn starts at a prompt that is not a tool
    # result, an injected (meta) row or a task notification. raw is not read:
    # filtering on it runs past the store gateway's 30 s timeout.
    return (
        "SELECT os_user, session_id, file, min(ts) AS first_ts, max(ts) AS last_ts, "
        "countIf(type = 'user' AND NOT is_tool_result AND NOT is_meta "
        "AND prompt_origin != 'task-notification') AS turns "
        "FROM claude.lines WHERE agent_id = '' AND (os_user, session_id) IN "
        f"(SELECT os_user, session_id FROM claude.lines WHERE ts >= now() - INTERVAL {days} DAY AND agent_id = '') "
        "GROUP BY os_user, session_id, file"
    )


def codex_query(days: int) -> str:
    # A parent thread's replay nests its subagent threads, so list main threads
    # only. The plugin makes one trace per finished turn (task_complete or
    # turn_aborted); a file read again repeats offsets, so count them once.
    return (
        "SELECT os_user, session_id, path, min(ts) AS first_ts, max(ts) AS last_ts, "
        "uniqExactIf(byte_offset, type = 'event_msg' AND item_type = 'task_complete') AS turns "
        "FROM claude.codex_lines WHERE (os_user, session_id) IN "
        f"(SELECT os_user, session_id FROM claude.codex_lines WHERE ts >= now() - INTERVAL {days} DAY) "
        "GROUP BY os_user, session_id, path HAVING max(parent_session) = ''"
    )


def _session(tool: str, r: Row, transcript: str) -> Session:
    return Session(tool, str(r["os_user"]), str(r["session_id"]), transcript,
                   str(r["first_ts"]), str(r["last_ts"]), int(str(r["turns"])))


def list_sessions(sql: SqlSource, days: int, users: Optional[set[str]],
                  home_of: Callable[[str], str], log: Callable[[str], None]) -> list[Session]:
    def wanted(user: str) -> bool:
        return users is None or user in users

    # Claude Code copies a transcript when a session is resumed in another
    # directory; the copies share their turns, so keep the newest file only.
    newest: dict[tuple[str, str], Session] = {}
    for r in sql.rows(claude_query(days)):
        s = _session(CLAUDE, r, str(r["file"]))
        if not wanted(s.os_user):
            continue
        key = (s.os_user, s.session_id)
        if key not in newest or s.last_ts > newest[key].last_ts:
            newest[key] = s
    sessions = list(newest.values())
    for r in sql.rows(codex_query(days)):
        user, path = str(r["os_user"]), str(r["path"])
        if not wanted(user):
            continue
        if not CODEX_DATED_ROLLOUT.fullmatch(path):
            log(f"skip {user} {CODEX} {r['session_id']}: {path} is not in a dated ~/.codex/sessions folder, "
                "and the plugin would walk the whole tree three folders up")
            continue
        sessions.append(_session(CODEX, r, os.path.normpath(os.path.join(home_of(user), path))))
    kept = []
    for s in sessions:
        if not s.transcript.startswith(home_of(s.os_user).rstrip("/") + "/"):
            log(f"skip {s.os_user} {s.tool} {s.session_id}: transcript is outside the user's home")
            continue
        kept.append(s)
    return sorted(kept, key=lambda s: (s.last_ts, s.os_user, s.session_id))


# ----- Per-user Langfuse settings -----

def _load_json(path: str) -> Optional[dict[str, object]]:
    try:
        with open(path) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _claude_env(home: str) -> Optional[dict[str, str]]:
    """The replay env, under the managed hook's own config() rules for the
    home's owner. Without base_url the plugin would send to cloud.langfuse.com."""
    try:
        owner = os.stat(home).st_uid
    except OSError:
        return None
    cfg = CLAUDE_WRAPPER.config(home, owner)
    if cfg is None:
        return None
    env: dict[str, str] = CLAUDE_WRAPPER.hook_env({}, cfg)
    env.update(CLAUDE_REPLAY_ENV)
    return env


def _codex_keys(home: str) -> Optional[Keys]:
    # The plugin reads snake_case keys and stays off unless enabled is true.
    cfg = _load_json(os.path.join(home, ".codex", "langfuse.json")) or {}
    pk, sk, base = cfg.get("public_key"), cfg.get("secret_key"), cfg.get("base_url")
    if cfg.get("enabled") is not True or not all(isinstance(v, str) and v for v in (pk, sk, base)):
        return None
    return Keys(str(base), str(pk), str(sk))


def load_settings(home: str) -> UserSettings:
    return UserSettings(home=home, claude_env=_claude_env(home), codex=_codex_keys(home))


# ----- Replay -----

def replay_command(s: Session, settings: UserSettings) -> tuple[list[str], str, dict[str, str]]:
    """argv, stdin and the environment systemd-run passes on by name, so keys stay off the command line."""
    argv = [
        "systemd-run", f"--uid={s.os_user}", "--wait", "--pipe", "--collect", "--quiet",
        "-p", f"IOReadIOPSMax={IO_READ_LIMIT}", "-p", f"Nice={NICE}",
        "-p", f"RuntimeMaxSec={REPLAY_TIME_LIMIT_S}",
        f"--working-directory={settings.home}",
        "--setenv=PATH=/usr/local/bin:/usr/bin:/bin",
    ]
    env: dict[str, str] = {}
    if s.tool == CLAUDE:
        env = dict(settings.claude_env or {})
        argv += [f"--setenv={k}" for k in sorted(env)]
        argv += ["--", *CLAUDE_HOOK]
        stdin = {"session_id": s.session_id, "transcript_path": s.transcript, "hook_event_name": "SessionEnd"}
    else:
        # The Codex plugin reads ~/.codex/langfuse.json itself; this setting
        # turns its swallowed export errors into a non-zero exit.
        argv += ["--setenv=LANGFUSE_CODEX_FAIL_ON_ERROR=true", "--", "node", CODEX_PLUGIN_ENTRY]
        stdin = {"transcript_path": s.transcript}
    return argv, json.dumps(stdin), env


class SystemdRunner:
    def run(self, argv: list[str], stdin: str, env: dict[str, str]) -> int:
        return subprocess.run(argv, input=stdin, text=True, env={**os.environ, **env}, check=False).returncode


# ----- Langfuse preflight -----

class UrllibHttp:
    def get(self, url: str, auth: Optional[tuple[str, str]] = None) -> int:
        return self.get_json(url, auth)[0]

    def get_json(self, url: str, auth: Optional[tuple[str, str]] = None) -> tuple[int, object]:
        req = urllib.request.Request(url)
        if auth is not None:
            token = base64.b64encode(f"{auth[0]}:{auth[1]}".encode()).decode()
            req.add_header("Authorization", f"Basic {token}")
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                body = resp.read()
                status = int(resp.status)
        except urllib.error.HTTPError as e:
            return e.code, None
        try:
            return status, json.loads(body)
        except ValueError:
            return status, None


def preflight(http: Http, keysets: list[Keys], log: Callable[[str], None]) -> bool:
    bases = list(dict.fromkeys(k.base_url.rstrip("/") for k in keysets))
    for base in bases:
        status = http.get(f"{base}/api/public/health")
        if status != 200:
            log(f"stop: {base}/api/public/health answered {status}")
            return False
    for k in keysets:
        status = http.get(f"{k.base_url.rstrip('/')}/api/public/projects", (k.public_key, k.secret_key))
        if status != 200:
            why = "stopping at the first 401, 403 or 429" if status in STOP_STATUSES else "stopping"
            log(f"stop: {k.base_url} rejected key {k.public_key} with {status}; {why}")
            return False
    return True


# ----- Count check (outcome.complete-30-days) -----

def _iso(t: datetime) -> str:
    return t.strftime("%Y-%m-%dT%H:%M:%S.000Z")


def metrics_url(s: Session, keys: Keys, now: datetime) -> str:
    """Root observations (one per turn) of one session, from the v2 metrics API.

    v4 serves /api/public/traces and /api/public/sessions only in its legacy
    write modes; the default events_only mode answers them 404.
    """
    start = datetime.strptime(s.first_ts[:19], STORE_TS).replace(tzinfo=timezone.utc) - timedelta(days=1)
    query = {
        "view": "observations",
        "metrics": [{"measure": "count", "aggregation": "count"}],
        "filters": [
            {"column": "sessionId", "operator": "=", "value": s.session_id, "type": "string"},
            {"column": "isRootObservation", "operator": "=", "value": True, "type": "boolean"},
        ],
        "fromTimestamp": _iso(start),
        "toTimestamp": _iso(now + timedelta(days=1)),
    }
    q = urllib.parse.quote(json.dumps(query, separators=(",", ":")))
    return f"{keys.base_url.rstrip('/')}/api/public/v2/metrics?query={q}"


def _trace_count(body: object) -> Optional[int]:
    if not isinstance(body, dict) or not isinstance(body.get("data"), list):
        return None
    data = body["data"]
    if not data:
        return 0
    value = data[0].get("count_count") if isinstance(data[0], dict) else None
    try:
        return int(str(value))
    except ValueError:
        return None


def restored_path(s: Session, home: str) -> str:
    return os.path.join(home, RESTORE_DIR, os.path.relpath(s.transcript, home))


def replay_path(s: Session, home: str) -> Optional[str]:
    """The transcript on disk, else its copy from the Session store, else None."""
    for path in (s.transcript, restored_path(s, home)):
        if os.path.isfile(path):
            return path
    return None


class HomelabRestorer:
    """`homelab claude-sessions restore` of one session, unpacked as its owner under root."""

    def restore(self, user: str, session_id: str, root: str) -> bool:
        tar = subprocess.Popen([HOMELAB, "claude-sessions", "restore", "--user", user, "--session", session_id,
                                "--tar", "-"], stdout=subprocess.PIPE)
        unpack = subprocess.run(["runuser", "-u", user, "--", "sh", "-c",
                                 'mkdir -p -m 700 "$1" && tar -x --skip-old-files -C "$1"', "sh", root],
                                stdin=tar.stdout, check=False)
        assert tar.stdout is not None
        tar.stdout.close()
        return tar.wait() == 0 and unpack.returncode == 0


def claude_state_key(s: Session) -> str:
    """The key of this session in ~/.claude/state/langfuse_state.json (plugin get_session_state_key)."""
    return hashlib.sha256(f"{s.session_id}::{s.transcript}".encode()).hexdigest()


def check(http: Http, jobs: list[Session], settings: dict[str, UserSettings],
          log: Callable[[str], None]) -> Optional[int]:
    """Number of sessions missing from the viewer, or None when Langfuse refused a request."""
    now = datetime.now(timezone.utc)
    missing = short = short_turns = 0
    for s in jobs:
        keys = settings[s.os_user].keys(s.tool)
        if keys is None:  # jobs hold configured sessions only
            continue
        label = f"{s.os_user} {s.tool} {s.session_id}"
        status, body = http.get_json(metrics_url(s, keys, now), (keys.public_key, keys.secret_key))
        n = _trace_count(body) if status == 200 else None
        if n is None:
            why = "stopping at the first 401, 403 or 429" if status in STOP_STATUSES else "stopping"
            log(f"stop: count check for {label} answered {status}; {why}")
            return None
        if n >= s.turns:
            continue
        hint = f"; plugin state key {claude_state_key(s)}" if s.tool == CLAUDE else ""
        if n == 0:
            missing += 1
            log(f"{label}: missing from the viewer (store {s.turns} turns){hint}")
        else:
            short += 1
            short_turns += s.turns - n
            log(f"{label}: short by {s.turns - n} (viewer {n}, store {s.turns}){hint}")
    log(f"check: {len(jobs)} sessions, {missing} missing, {short} short by {short_turns} turns in total; "
        "store turns are an upper bound, and ingestion lags, so run --check again before acting")
    return missing


# ----- Driver -----

def main(args: list[str], deps: Deps) -> int:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--days", type=int, default=30, help="activity window in days (default 30)")
    p.add_argument("--user", action="append", help="only this OS user; repeatable")
    p.add_argument("--dry-run", action="store_true", help="list and count, send nothing")
    p.add_argument("--check", action="store_true",
                   help="replay nothing; compare each session's traces in the viewer with the store")
    opts = p.parse_args(args)
    if opts.days <= 0:
        p.error("--days must be positive")

    def log(msg: str) -> None:
        print(msg, file=deps.out, flush=True)

    users = set(opts.user) if opts.user else None
    sessions = list_sessions(deps.sql, opts.days, users, deps.home_of, log)

    settings: dict[str, UserSettings] = {}
    for u in sorted({s.os_user for s in sessions}):
        settings[u] = load_settings(deps.home_of(u))
    jobs: list[Session] = []
    unconfigured: dict[tuple[str, str], int] = {}
    for s in sessions:
        if settings[s.os_user].keys(s.tool) is None:
            unconfigured[(s.os_user, s.tool)] = unconfigured.get((s.os_user, s.tool), 0) + 1
            continue
        jobs.append(s)
    for (u, tool), n in sorted(unconfigured.items()):
        log(f"skip {u}: no Langfuse settings for {tool} ({n} sessions)")

    keysets = list(dict.fromkeys(k for s in jobs if (k := settings[s.os_user].keys(s.tool)) is not None))
    n_claude = sum(1 for s in jobs if s.tool == CLAUDE)
    verb = "check" if opts.check else "replay"
    log(f"{len(jobs)} sessions to {verb} from the last {opts.days} days: "
        f"{n_claude} Claude Code, {len(jobs) - n_claude} Codex; "
        f"users {', '.join(sorted({s.os_user for s in jobs})) or 'none'}")
    if not jobs:
        return 0
    bases = len({k.base_url.rstrip('/') for k in keysets})
    log(f"preflight: {bases} health and {len(keysets)} authenticated requests; "
        f"then {len(jobs)} count requests")
    if opts.dry_run:
        return 0
    if not preflight(deps.http, keysets, log):
        return 1
    if opts.check:
        for i, s in enumerate(jobs):
            path = replay_path(s, deps.home_of(s.os_user))
            if path is not None:
                jobs[i] = dataclasses.replace(s, transcript=path)
        absent = check(deps.http, jobs, settings, log)
        return 1 if absent is None else (4 if absent else 0)

    missing = failed = 0
    for i, s in enumerate(jobs, 1):
        label = f"[{i}/{len(jobs)}] {s.os_user} {s.tool} {s.session_id}"
        home = deps.home_of(s.os_user)
        path = replay_path(s, home)
        if path is None and deps.restorer.restore(s.os_user, s.session_id, os.path.join(home, RESTORE_DIR)):
            path = replay_path(s, home)
            if path is not None:
                log(f"{label}: transcript deleted from disk; restored from the session store to {path}")
        if path is None:
            missing += 1
            log(f"{label}: skip, transcript missing on disk and in the session store: {s.transcript}")
            continue
        s = jobs[i - 1] = dataclasses.replace(s, transcript=path)
        argv, stdin, env = replay_command(s, settings[s.os_user])
        code = deps.runner.run(argv, stdin, env)
        if code != 0:
            failed += 1
            log(f"{label}: replay exited {code}")
        else:
            log(f"{label}: handed to plugin")
    log(f"done: {len(jobs) - missing - failed} handed to the plugins, "
        f"{missing} transcripts missing, {failed} failed")
    absent = check(deps.http, jobs, settings, log)
    if absent is None:
        return 1
    return 3 if failed else (4 if absent else 0)


def _home_of(user: str) -> str:
    return pwd.getpwnam(user).pw_dir


if __name__ == "__main__":
    if os.geteuid() != 0:
        sys.exit("run as root: the backfill reads each user's settings and replays as that user")
    sys.exit(main(sys.argv[1:], Deps(sql=HomelabSql(), http=UrllibHttp(), runner=SystemdRunner(),
                                     home_of=_home_of, out=sys.stdout, restorer=HomelabRestorer())))
