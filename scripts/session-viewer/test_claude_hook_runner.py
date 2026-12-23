"""Checks for claude_hook_runner.py (specs/006-session-viewer: viewer.call-input-delta,
store.shared-server, sources.devvm-claude, sources.agents).

    python3 -m pytest -q scripts/session-viewer/test_claude_hook_runner.py

The plugin here is a fake with the same names as the pinned plugin's
hooks/langfuse_hook.py; nothing talks to Langfuse.
"""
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


def run(tmp_path, plugin_source=FAKE_PLUGIN, stdin='{"session_id": "s1"}'):
    plugin = tmp_path / "langfuse_hook.py"
    plugin.write_text(plugin_source)
    return subprocess.run([sys.executable, "-I", RUNNER, str(plugin)], input=stdin,
                          capture_output=True, text=True, check=False)


def test_viewer_call_input_delta_no_generation_carries_earlier_history(tmp_path):
    p = run(tmp_path)
    assert p.returncode == 0, p.stderr
    out = json.loads(p.stdout)
    # The whole-transcript read is skipped, and neither the main turn nor a
    # subagent turn gets a history prefix: each generation input is its delta.
    assert out["history"] is None
    assert out["seen"] == [None, None]
    # The hook payload still reaches the plugin on stdin.
    assert out["payload"] == {"session_id": "s1"}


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
