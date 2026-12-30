"""Checks for claude_hook_runner.py (specs/006-session-viewer: viewer.call-input-delta,
store.shared-server, sources.devvm-claude, sources.agents).

    python3 -m pytest -q scripts/session-viewer/test_claude_hook_runner.py

The plugin here is a fake with the same names as the pinned plugin's
hooks/langfuse_hook.py; nothing talks to Langfuse.
"""
import hashlib
import json
import os
import subprocess
import sys
import textwrap

RUNNER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "claude_hook_runner.py")

FAKE_PLUGIN = textwrap.dedent('''
    import json, sys
    SEEN = []

    def build_session_history(path, task_ids=None):
        return ["whole", "conversation"]

    def emit_turn_observations(langfuse, span, turn, history_prefix=None):
        SEEN.append(history_prefix)

    def main():
        history = build_session_history("t.jsonl")
        emit_turn_observations(None, None, "main turn", history_prefix=history)
        emit_turn_observations(None, None, "subagent turn", history_prefix=["sub", "history"])
        payload = json.load(sys.stdin)
        print(json.dumps({"history": history, "seen": SEEN, "payload": payload}))
        return 0

    if __name__ == "__main__":
        sys.exit(main())
''')


def run(tmp_path, plugin_source=FAKE_PLUGIN, stdin='{"session_id": "s1", "transcript_path": "s1.jsonl"}'):
    plugin = tmp_path / "langfuse_hook.py"
    plugin.write_text(plugin_source)
    return subprocess.run([sys.executable, "-I", RUNNER, str(plugin)], input=stdin,
                          capture_output=True, text=True, check=False,
                          env={**os.environ, "HOME": str(tmp_path)})


def test_viewer_call_input_delta_no_generation_carries_earlier_history(tmp_path):
    p = run(tmp_path)
    assert p.returncode == 0, p.stderr
    out = json.loads(p.stdout)
    # The whole-transcript read is skipped, and neither the main turn nor a
    # subagent turn gets a history prefix: each generation input is its delta.
    assert out["history"] is None
    assert out["seen"] == [None, None]
    # The hook payload still reaches the plugin on stdin.
    assert out["payload"] == {"session_id": "s1", "transcript_path": "s1.jsonl"}


def test_viewer_call_input_delta_a_plugin_without_the_override_points_sends_nothing(tmp_path):
    # A plugin bump that renames either function must not fall back to full
    # history: the runner exits before the plugin's main runs.
    changed = FAKE_PLUGIN.replace("def emit_turn_observations(langfuse, span, turn, history_prefix=None)",
                                  "def emit_turn_observations(langfuse, span, turn, prefix=None)")
    p = run(tmp_path, changed)
    assert p.returncode == 3
    assert p.stdout == ""
    assert "emit_turn_observations" in p.stderr

    missing = FAKE_PLUGIN.replace("def build_session_history", "def build_history")
    p = run(tmp_path, missing)
    assert p.returncode == 3
    assert p.stdout == ""


# The pinned plugin's state handling, cut down: the state dir comes from
# CC_LANGFUSE_STATE_DIR at import; main() loads langfuse_state.json there,
# prints what it found and saves it back.
STATE_PLUGIN = textwrap.dedent('''
    import json, os, sys
    from pathlib import Path
    STATE_DIR = Path(os.environ.get("CC_LANGFUSE_STATE_DIR") or Path.home() / ".claude" / "state")
    STATE_FILE = STATE_DIR / "langfuse_state.json"
    LOG_FILE = STATE_DIR / "langfuse_hook.log"

    def build_session_history(path, task_ids=None):
        return None

    def emit_turn_observations(langfuse, span, turn, history_prefix=None):
        pass

    def main():
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        state = json.loads(STATE_FILE.read_text()) if STATE_FILE.exists() else {}
        print(json.dumps({"state_dir": str(STATE_DIR), "log": str(LOG_FILE), "state": state}))
        state["saved"] = {"offset": 1}
        STATE_FILE.write_text(json.dumps(state))
        return 0
''')


def plugin_key(session_id, transcript):
    """The plugin's get_session_state_key."""
    return hashlib.sha256(f"{session_id}::{transcript}".encode()).hexdigest()


def hook(tmp_path, session_id, transcript):
    payload = {"session_id": session_id, "transcript_path": str(transcript)}
    p = run(tmp_path, STATE_PLUGIN, json.dumps(payload))
    assert p.returncode == 0, p.stderr
    return json.loads(p.stdout)


def shared_state(tmp_path, entries):
    root = tmp_path / ".claude" / "state"
    root.mkdir(parents=True)
    transcript = tmp_path / "s1.jsonl"
    transcript.write_text("")
    shared = root / "langfuse_state.json"
    state = {plugin_key(sid, transcript): entry for sid, entry in entries.items()}
    shared.write_text(json.dumps(state, indent=2, sort_keys=True))
    return root, shared, transcript


def test_each_session_keeps_its_own_state_file_seeded_from_the_shared_one(tmp_path):
    # The plugin rewrites its whole state file at every firing; with every
    # session in one shared file that was 35 MB per agent turn.
    mine = {"offset": 1234, "turn_count": 3, "updated": "2026-12-27T10:00:00+00:00"}
    other = {"offset": 99, "turn_count": 1, "updated": "2026-12-27T11:00:00+00:00"}
    root, shared, transcript = shared_state(tmp_path, {"s1": mine, "s2": other})
    before = shared.read_bytes()

    out = hook(tmp_path, "s1", transcript)
    assert out["state_dir"] == str(root / "langfuse" / "s1")
    # Only this session's entry, so the plugin carries on from its old offset
    # rather than sending the session again from the start.
    assert out["state"] == {plugin_key("s1", transcript): mine}
    # One log per user, as before.
    assert out["log"] == str(root / "langfuse_hook.log")

    # Only the first firing seeds: later ones keep what the plugin saved.
    assert "saved" in hook(tmp_path, "s1", transcript)["state"]
    # A session the shared file never saw starts empty.
    assert hook(tmp_path, "s3", transcript)["state"] == {}
    assert shared.read_bytes() == before


def test_a_shared_file_past_the_plugins_30_day_retention_seeds_nothing(tmp_path):
    root, shared, transcript = shared_state(tmp_path, {"s1": {"offset": 1}})
    old = shared.stat().st_mtime - 31 * 86400
    os.utime(shared, (old, old))
    assert hook(tmp_path, "s1", transcript)["state"] == {}


# A plugin whose main() takes a while and records when it ran.
SLOW_PLUGIN = textwrap.dedent('''
    import os, time
    def build_session_history(path, task_ids=None):
        return None

    def emit_turn_observations(langfuse, span, turn, history_prefix=None):
        pass

    def main():
        with open(os.environ["RUNS_LOG"], "a") as fh:
            fh.write("start\\n"); fh.flush()
            time.sleep(1.0)
            fh.write("end\\n")
        return 0
''')


def test_firings_of_one_session_run_one_at_a_time(tmp_path):
    # The devvm wrapper detaches the plugin, so a Stop and the SessionEnd right
    # after it overlap. The plugin's own lock skips a firing after 2 s, which
    # drops the SessionEnd's flush; the runner makes the second firing wait.
    plugin = tmp_path / "langfuse_hook.py"
    plugin.write_text(SLOW_PLUGIN)
    log = tmp_path / "runs.log"
    payload = json.dumps({"session_id": "s1", "transcript_path": str(tmp_path / "s1.jsonl")})
    env = {**os.environ, "HOME": str(tmp_path), "RUNS_LOG": str(log)}
    procs = [subprocess.Popen([sys.executable, "-I", RUNNER, str(plugin)], stdin=subprocess.PIPE,
                              text=True, env=env) for _ in range(2)]
    for p in procs:
        p.stdin.write(payload)
        p.stdin.close()
    assert [p.wait(timeout=30) for p in procs] == [0, 0]
    assert log.read_text().split() == ["start", "end", "start", "end"]
