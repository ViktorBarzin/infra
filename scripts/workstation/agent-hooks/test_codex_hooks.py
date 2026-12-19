#!/usr/bin/env python3
"""Codex runs scan-guard, rm-guard, fixer-suggest and auto-learn as native hooks
(plan P7, docs/plans/2026-12-19-agent-setup-simplify.md).

Each test takes a command from rendered/codex-hooks.json, the file the
playbook installs as /etc/codex/hooks.json, points its script paths at this
directory, and runs it under bash with a payload from codex-fixtures/, the way
Codex would. The rendered commands start with `exec 2>/dev/null`, so a hook
that blocks in Codex must say so on stdout: a PreToolUse guard prints
permissionDecision "deny" JSON and exits 0.

auto-learn on Codex (decision D7): the prompt is saved at UserPromptSubmit in a
per-session state file and judged at Stop with last_assistant_message. The
rollout transcript is never read: its format is not a stable interface, and it
starts with AGENTS.md as a user item.

Run: python3 -m pytest -q scripts/workstation/agent-hooks/test_codex_hooks.py
"""
import json
import os
import pathlib
import stat
import subprocess
import sys
import time
import types

import pytest

HERE = pathlib.Path(__file__).resolve().parent
LIBEXEC = "/usr/local/libexec/agent-hooks/"
FIXTURES = HERE / "codex-fixtures"
RENDERED = json.loads((HERE / "rendered" / "codex-hooks.json").read_text())["hooks"]
SHAPE_4 = "sudo bash -c 'g(){ rm -f \"$1\"; }; g x'"

FAKE_PI = r"""#!/usr/bin/env python3
import json, os, sys
stdin = sys.stdin.read()
with open(os.environ["FAKE_LOG"], "a") as fh:
    fh.write(json.dumps({"tool": "pi", "stdin": stdin}) + "\n")
sys.stdout.write('{"events": []}')
"""
FAKE_HOMELAB = r"""#!/usr/bin/env python3
import json, os, sys
with open(os.environ["FAKE_LOG"], "a") as fh:
    fh.write(json.dumps({"tool": "homelab", "argv": sys.argv[1:]}) + "\n")
print(json.dumps({"memories": []}))
"""


def fixture(name, **changes):
    payload = json.loads((FIXTURES / f"{name}.json").read_text())
    payload.update(changes)
    return payload


def rendered(event, script, matcher=None):
    """The one rendered Codex hook entry for script on event."""
    found = [(g, h) for g in RENDERED.get(event, []) for h in g["hooks"]
             if LIBEXEC + script in h["command"]]
    assert len(found) == 1, f"{script} on {event}: {len(found)} entries"
    group, entry = found[0]
    assert group.get("matcher") == matcher
    return entry


@pytest.fixture()
def box(tmp_path):
    bindir = tmp_path / "bin"
    bindir.mkdir()
    for name, body in (("pi", FAKE_PI), ("homelab", FAKE_HOMELAB)):
        (bindir / name).write_text(body)
        (bindir / name).chmod(0o755)
    home = tmp_path / "home"
    home.mkdir()
    env = {"PATH": f"{bindir}:/usr/bin:/bin", "HOME": str(home), "MEMORY_API_KEY": "k",
           "XDG_CACHE_HOME": str(tmp_path / "cache"), "TMPDIR": str(tmp_path),
           "FAKE_LOG": str(tmp_path / "log.jsonl")}
    return types.SimpleNamespace(tmp=tmp_path, env=env, log=tmp_path / "log.jsonl",
                                 state=tmp_path / "cache" / "agent-hooks" / "auto-learn")


def wait_detached(marker, timeout=30):
    """Wait until no process whose environment holds marker runs: auto-learn
    judges and stores in a detached worker."""
    needle, deadline = marker.encode(), time.monotonic() + timeout
    while True:
        alive = False
        for pid in filter(str.isdigit, os.listdir("/proc")):
            try:
                with open(f"/proc/{pid}/environ", "rb") as fh:
                    alive = alive or needle in fh.read().split(b"\0")
            except OSError:
                continue
        if not alive:
            return
        assert time.monotonic() < deadline, "the detached auto-learn worker did not finish"
        time.sleep(0.05)


def run(box, entry, payload, argv0=()):
    """Run a rendered hook command as Codex does; argv0 puts a fake codex
    process, with those arguments, between the test and the hook."""
    cmd = entry["command"].replace(LIBEXEC, str(HERE) + "/")
    argv = [*argv0, "bash", "-c", cmd] if argv0 else ["bash", "-c", cmd]
    r = subprocess.run(argv, input=json.dumps(payload), capture_output=True,
                       text=True, timeout=60, env=box.env)
    assert r.returncode == 0, (r.returncode, r.stdout, r.stderr)
    wait_detached(f"FAKE_LOG={box.log}")
    return r.stdout.strip()


def calls(box):
    if not box.log.exists():
        return []
    return [json.loads(line) for line in box.log.read_text().splitlines()]


def denied(out):
    body = json.loads(out)["hookSpecificOutput"]
    assert body["hookEventName"] == "PreToolUse"
    assert body["permissionDecision"] == "deny"
    return body["permissionDecisionReason"]


# ------------------------------------------------------------- the rendered set

def test_codex_runs_the_four_hooks_once_each():
    rendered("PreToolUse", "scan-guard.py", "Bash")
    rendered("PreToolUse", "rm-guard.py", "Bash")
    rendered("PostToolUse", "fixer-suggest.py", "Bash")
    rendered("Stop", "auto-learn.py")
    prompt = rendered("UserPromptSubmit", "auto-learn.py")
    assert "async" not in prompt                  # saved before the turn runs
    assert prompt["timeout"] <= 10


# ------------------------------------------------------------- PreToolUse guards

def test_scan_guard_denies_a_projects_scan(box):
    out = run(box, rendered("PreToolUse", "scan-guard.py", "Bash"),
              fixture("PreToolUse-Bash", tool_input={"command": "du -sh ~"}))
    assert "BLOCKED by scan-guard" in denied(out)


def test_rm_guard_denies_an_empty_variable_rm(box):
    out = run(box, rendered("PreToolUse", "rm-guard.py", "Bash"),
              fixture("PreToolUse-Bash", tool_input={"command": "rm -rf $UNSET_PROBE/zz-agent-proof"}))
    reason = denied(out)
    assert "BLOCKED by rm-guard" in reason and "${UNSET_PROBE:?}" in reason
    assert "Claude" not in reason


def test_rm_guard_lets_a_claude_only_shape_run(box):
    out = run(box, rendered("PreToolUse", "rm-guard.py", "Bash"),
              fixture("PreToolUse-Bash", tool_input={"command": SHAPE_4}))
    assert out == ""


def test_guards_let_an_ordinary_command_run(box):
    for script in ("scan-guard.py", "rm-guard.py"):
        assert run(box, rendered("PreToolUse", script, "Bash"), fixture("PreToolUse-Bash")) == ""


# ------------------------------------------------------------- PostToolUse

def test_fixer_suggest_adds_context_after_a_denial(box):
    out = run(box, rendered("PostToolUse", "fixer-suggest.py", "Bash"),
              fixture("PostToolUse-Bash", tool_input={"command": "kubectl get secret -n immich"},
                      tool_response="Error from server (Forbidden): secrets is forbidden"))
    body = json.loads(out)["hookSpecificOutput"]
    assert body["hookEventName"] == "PostToolUse" and "file-issue" in body["additionalContext"]


def test_fixer_suggest_is_quiet_on_ordinary_output(box):
    assert run(box, rendered("PostToolUse", "fixer-suggest.py", "Bash"),
               fixture("PostToolUse-Bash")) == ""


# ------------------------------------------------------------- auto-learn

PROMPT = "No, always run the Codex budget check before starting any Codex agent here."


def save(box, **changes):
    return run(box, rendered("UserPromptSubmit", "auto-learn.py"),
               fixture("UserPromptSubmit", **{"prompt": PROMPT, **changes}))


def stop(box, argv0=(), **changes):
    transcript = box.tmp / "rollout.jsonl"
    transcript.write_text(json.dumps({"type": "message", "role": "user",
                                      "content": "ROLLOUT-ONLY TEXT"}) + "\n")
    return run(box, rendered("Stop", "auto-learn.py"),
               fixture("Stop", transcript_path=str(transcript),
                       last_assistant_message="Understood, I will check the budget first.",
                       **changes), argv0=argv0)


# A stand-in for the native codex binary: it runs the hook command given after
# its own arguments, as Codex runs a hook.
FAKE_CODEX = r"""#!/usr/bin/env python3
import subprocess, sys
i = sys.argv.index("bash")
sys.exit(subprocess.run(sys.argv[i:]).returncode)
"""


def fake_codex(box, *args):
    path = box.tmp / "codex"
    path.write_text(FAKE_CODEX)
    path.chmod(0o755)
    return (str(path), *args)


def test_a_codex_exec_run_is_not_judged(box):
    """codex exec runs a script's or an agent's brief, not a person's words."""
    codex_exec = fake_codex(box, "exec", "--json", "review this diff")
    run(box, rendered("UserPromptSubmit", "auto-learn.py"),
        fixture("UserPromptSubmit", prompt=PROMPT), argv0=codex_exec)
    assert not box.state.exists() or list(box.state.glob("*.codex-prompt")) == []
    stop(box, argv0=codex_exec)
    assert calls(box) == []


def test_an_interactive_codex_run_is_judged(box):
    save(box)
    stop(box, argv0=fake_codex(box, "--model", "gpt-5.5", "fix the exec flag"))
    assert len([c for c in calls(box) if c["tool"] == "pi"]) == 1


def test_codex_auto_learn_stop_is_sync_with_a_short_timeout():
    """codex exec kills an async hook when it exits (review of 2026-12-19)."""
    entry = rendered("Stop", "auto-learn.py")
    assert "async" not in entry and entry["timeout"] <= 10


def test_the_prompt_is_saved_privately_and_nothing_is_printed(box):
    assert save(box) == ""                      # stdout here becomes model context
    [path] = list(box.state.glob("*.codex-prompt"))
    assert stat.S_IMODE(path.stat().st_mode) == 0o600
    assert PROMPT in path.read_text()
    assert calls(box) == []                      # no judge at UserPromptSubmit


def test_stop_judges_the_saved_prompt_with_the_last_reply(box):
    save(box)
    assert stop(box) == ""
    [judge] = [c for c in calls(box) if c["tool"] == "pi"]
    assert PROMPT in judge["stdin"]
    assert "Understood, I will check the budget first." in judge["stdin"]
    assert "ROLLOUT-ONLY TEXT" not in judge["stdin"]  # the rollout is never read
    assert list(box.state.glob("*.codex-prompt")) == []  # the prompt is not kept


def test_stop_without_a_saved_prompt_judges_nothing(box):
    stop(box)
    assert calls(box) == []


def test_a_prompt_from_another_turn_is_not_judged(box):
    save(box, turn_id="turn-earlier")
    stop(box, turn_id="turn-later")
    assert calls(box) == []
    assert list(box.state.glob("*.codex-prompt")) == []


def test_a_t3_relayed_prompt_is_not_saved(box):
    save(box, prompt="[T3 Code: the agent in T3 thread x sent this message] do the thing")
    assert list(box.state.glob("*.codex-prompt")) == []


def test_a_keyless_user_saves_nothing(box):
    del box.env["MEMORY_API_KEY"]
    save(box)
    assert not box.state.exists() or list(box.state.glob("*.codex-prompt")) == []


def test_an_unsafe_session_id_saves_nothing(box):
    save(box, session_id="../../etc/x")
    assert not box.state.exists() or list(box.state.iterdir()) == []


if __name__ == "__main__":
    sys.exit(pytest.main(["-q", __file__]))
