"""Run the Langfuse Claude Code plugin's hook with no conversation history.

    python3 -I claude_hook_runner.py <plugin>/hooks/langfuse_hook.py < payload

specs/006-session-viewer, store.shared-server. The plugin (pinned at v1.2.2)
puts the whole conversation so far into the input of every LLM call it
records, so a session's size grows with the square of its length: about
1.3 TiB for the devvm's last 30 days against 1.8 GiB of transcripts, on the
server the Session store shares. It has no setting to bound that (the Codex
plugin has max_history_chars). Its own code keeps the delta form, where each
call shows only what is new since the previous step, when no history prefix is
given; this runner loads the plugin as a module and gives it none, for main
turns and subagent turns alike, then runs its main(). The plugin's files are
not changed.

If a plugin bump renames either override point, the runner exits 3 before the
plugin runs: sending nothing is better than full history.

Each session keeps its own plugin state. The plugin rewrites its whole state
file at every firing; with all of a user's sessions in one file that was a
35 MB write per agent turn on the devvm's shared disk
(docs/research/2026-12-27-devvm-disk/writes.md, 5.4). The runner points the
plugin's own setting CC_LANGFUSE_STATE_DIR at ~/.claude/state/langfuse/<session
id>/ and keeps the log at ~/.claude/state/langfuse_hook.log. A session's first
firing copies its entry from the shared ~/.claude/state/langfuse_state.json,
which nothing writes since 2026-12-28, so the plugin carries on where it
stopped instead of sending the session again. That file's keys are listed once
in langfuse_state.json.keys, so a new session does not read 35 MB to learn it
is new. The plugin forgets a session 30 days after its last update, so a shared
file older than that seeds nothing and can be deleted; devvm-cleanup removes
session folders untouched for 30 days.

Firings of one session run one at a time. The devvm wrapper detaches the
plugin, so a Stop and the SessionEnd right after it now overlap. The plugin's
own session lock gives up after 2 s and skips the firing, which loses a
SessionEnd's flush of the session's last turns. The runner holds
~/.claude/state/langfuse/<session id>/firing.lock from before the plugin's
main() until it returns, waiting up to LOCK_WAIT_S. Each firing reads the
transcript from the offset the previous one saved, so the order they run in
does not matter. The library import happens before the wait.

Run by the devvm hook wrapper (playbooks/files/devvm/langfuse-claude-hook),
the backfill (backfill.py, through the wrapper's argv) and the in-cluster
agents' managed hook (stacks/claude-agent-service/langfuse.tf).
Tests: test_claude_hook_runner.py.
"""
import contextlib
import fcntl
import functools
import hashlib
import importlib.util
import inspect
import io
import json
import os
import pathlib
import re
import sys
import time

# The plugin's default state folder, which held every session before.
STATE_ROOT = os.path.join("~", ".claude", "state")
STATE_FILE = "langfuse_state.json"
# The plugin drops a session's entry 30 days after its last update.
RETENTION_S = 30 * 86400
# Claude Code session ids are UUIDs; anything else must not become a path.
SESSION_ID = re.compile(r"[0-9A-Za-z][0-9A-Za-z_-]{0,127}")
# A firing holds the lock for the plugin's run: the transcript read, the emit
# and the flush the plugin caps at 5 s. Past this wait the firing sends
# nothing; the session's next firing sends what it would have.
LOCK_WAIT_S = 60
LOCK_FILE = "firing.lock"


def load(path):
    spec = importlib.util.spec_from_file_location("langfuse_hook", path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def without_history(mod):
    """Patch mod in place; return the name of a missing override point, or None."""
    emit = getattr(mod, "emit_turn_observations", None)
    if not callable(emit) or "history_prefix" not in inspect.signature(emit).parameters:
        return "emit_turn_observations(history_prefix=...)"
    if not callable(getattr(mod, "build_session_history", None)):
        return "build_session_history"
    if not callable(getattr(mod, "main", None)):
        return "main"

    @functools.wraps(emit)
    def emit_delta(*args, **kwargs):
        kwargs["history_prefix"] = None
        return emit(*args, **kwargs)

    mod.emit_turn_observations = emit_delta
    # Skips the plugin's read of the whole transcript at every hook firing.
    mod.build_session_history = lambda *args, **kwargs: None
    return None


def hook_session(payload):
    """(session id, plugin state key) of a hook payload, read as the plugin reads it, or None."""
    session = payload.get("session")
    transcript = payload.get("transcript")
    session_id = (payload.get("sessionId") or payload.get("session_id")
                  or (session.get("id") if isinstance(session, dict) else None))
    path = (payload.get("transcriptPath") or payload.get("transcript_path")
            or (transcript.get("path") if isinstance(transcript, dict) else None))
    if not isinstance(session_id, str) or not SESSION_ID.fullmatch(session_id) or not isinstance(path, str):
        return None
    resolved = os.path.realpath(os.path.expanduser(path))
    # The plugin's get_session_state_key.
    return session_id, hashlib.sha256(f"{session_id}::{resolved}".encode()).hexdigest()


def shared_keys(shared):
    """The session keys in the old shared state file, through its key index."""
    st = os.stat(shared)
    if time.time() - st.st_mtime > RETENTION_S:
        return set()
    index = shared + ".keys"
    stamp = str(st.st_mtime_ns)
    try:
        with open(index, encoding="utf-8") as fh:
            lines = fh.read().splitlines()
        if lines and lines[0] == stamp:
            return set(lines[1:])
    except FileNotFoundError:
        pass
    with open(shared, encoding="utf-8") as fh:
        keys = sorted(json.load(fh))
    tmp = f"{index}.{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write("\n".join([stamp, *keys]) + "\n")
    os.replace(tmp, index)
    return set(keys)


def shared_entry(shared, key):
    """This session's entry in the old shared state file, or None."""
    try:
        if key not in shared_keys(shared):
            return None
        with open(shared, encoding="utf-8") as fh:
            return json.load(fh).get(key)
    except (OSError, ValueError):
        # Missing or unreadable: the plugin read such a file as empty too.
        return None


def session_state_dir(root, session_id, key):
    """Make the session's state folder, seeded from the old shared file once."""
    state_dir = os.path.join(root, "langfuse", session_id)
    os.makedirs(state_dir, mode=0o700, exist_ok=True)
    target = os.path.join(state_dir, STATE_FILE)
    if os.path.exists(target):
        return state_dir
    entry = shared_entry(os.path.join(root, STATE_FILE), key)
    if entry is None:
        return state_dir
    # Linked into place, never renamed over: another firing of this session
    # may have seeded it and the plugin saved since; that file wins.
    tmp = f"{target}.{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump({key: entry}, fh)
    try:
        os.link(tmp, target)
    except FileExistsError:
        pass
    finally:
        os.unlink(tmp)
    return state_dir


@contextlib.contextmanager
def one_firing_at_a_time(state_dir, wait_s=LOCK_WAIT_S):
    """Hold the session's firing lock; yield False if it stayed taken for wait_s."""
    with open(os.path.join(state_dir, LOCK_FILE), "a") as fh:
        deadline = time.monotonic() + wait_s
        while True:
            try:
                fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
                held = True
                break
            except BlockingIOError:
                held = False
                if time.monotonic() > deadline:
                    break
                time.sleep(0.05)
        yield held


def main(argv):
    if len(argv) != 2:
        print("usage: claude_hook_runner.py <langfuse_hook.py>", file=sys.stderr)
        return 2
    raw = sys.stdin.read()
    try:
        payload = json.loads(raw)
    except ValueError:
        payload = None
    session = hook_session(payload) if isinstance(payload, dict) else None
    if session is None:
        # The plugin records nothing without a session id and a transcript.
        return 0
    root = os.path.expanduser(STATE_ROOT)
    state_dir = session_state_dir(root, *session)
    os.environ["CC_LANGFUSE_STATE_DIR"] = state_dir
    mod = load(argv[1])
    mod.LOG_FILE = pathlib.Path(root, "langfuse_hook.log")
    sys.stdin = io.StringIO(raw)
    missing = without_history(mod)
    if missing:
        print(f"claude_hook_runner: the plugin has no {missing}; sent nothing", file=sys.stderr)
        return 3
    with one_firing_at_a_time(state_dir) as held:
        if not held:
            print(f"claude_hook_runner: {LOCK_FILE} stayed taken for {LOCK_WAIT_S} s; sent nothing",
                  file=sys.stderr)
            return 0
        return mod.main()


if __name__ == "__main__":
    sys.exit(main(sys.argv))
