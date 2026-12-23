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

Run by the devvm hook wrapper (playbooks/files/devvm/langfuse-claude-hook),
the backfill (backfill.py, through the wrapper's argv) and the in-cluster
agents' managed hook (stacks/claude-agent-service/langfuse.tf).
Tests: test_claude_hook_runner.py.
"""
import functools
import importlib.util
import inspect
import sys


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


def main(argv):
    if len(argv) != 2:
        print("usage: claude_hook_runner.py <langfuse_hook.py>", file=sys.stderr)
        return 2
    mod = load(argv[1])
    missing = without_history(mod)
    if missing:
        print(f"claude_hook_runner: the plugin has no {missing}; sent nothing", file=sys.stderr)
        return 3
    return mod.main()


if __name__ == "__main__":
    sys.exit(main(sys.argv))
