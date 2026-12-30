"""sleep-guard: refuse foreground waits over 60 s on a main thread and over
540 s in a subagent, and never refuse a Monitor call. Commands are real agent
commands from claude.blocks (30 days to 2026-12-27), paths shortened."""
import importlib.util
import json
import pathlib
import subprocess
import sys

import pytest

HERE = pathlib.Path(__file__).parent
SCRIPT = HERE / "sleep-guard.py"
spec = importlib.util.spec_from_file_location("sleep_guard", SCRIPT)
sg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sg)

BLOCK = [
    "while kubectl get pod x -o name; do sleep 30; done",
    "sleep 285; tail -40 /var/tmp/claude-1000/p/s/tasks/b1.output",
    "end=$((SECONDS+570)); while [ $SECONDS -lt $end ]; do sleep 30; done; date -u",
    "L=/tmp/land.log; timeout 580 bash -c \"until grep -q '^EXIT' $L; do sleep 15; done\"; tail -8 $L",
    "until curl -sf http://localhost:3000/health; do sleep 2; done",
    "for i in $(seq 1 25); do grep -q '^exit' /tmp/e2e.log && break; sleep 10; done; tail -30 /tmp/e2e.log",
    "for i in {1..40}; do kubectl get pods; sleep 5; done",
    "sleep 1m 30s && gh run list",
    "x=$(sleep 120; echo done)",
    "if true; then sleep 90; fi",
    "for f in *.log; do sleep 1; done",
    "sleep infinity",
]

ALLOW = [
    "sleep 60; cat /var/tmp/claude-1000/p/s/tasks/b1.output",
    "sleep 5 && curl -s localhost:8080",
    "timeout 60 bash -c 'until ss -ltn | grep -q :5432; do sleep 1; done'",
    "for i in $(seq 1 6); do curl -sf x && break; sleep 10; done",
    "for i in a b c; do sleep 20; done",
    "(sleep 300; kill $PID) &",
    "kubectl wait --for=condition=ready pod/x --timeout=600s",
    "grep -rn 'sleep 600' scripts",
    "git commit -F - <<'EOF'\nwhile true; do sleep 999; done\nEOF",
    "while read -r l; do echo \"$l\"; done < file",
    "echo 'unbalanced",
    "sleep $DELAY",
    "echo a ) b; sleep 300",
    "} sleep 300",
]


@pytest.mark.parametrize("cmd", BLOCK)
def test_blocks(cmd):
    assert sg.check(cmd), cmd


@pytest.mark.parametrize("cmd", ALLOW)
def test_allows(cmd):
    assert sg.check(cmd) is None, cmd


def run(tool_input, **extra):
    payload = {"hook_event_name": "PreToolUse", "tool_name": "Bash",
               "tool_input": tool_input, **extra}
    return subprocess.run([sys.executable, str(SCRIPT)], input=json.dumps(payload),
                          capture_output=True, text=True, timeout=10)


def test_foreground_loop_is_refused_with_the_recipe():
    r = run({"command": "while ! test -f /tmp/x; do sleep 30; done"})
    assert r.returncode == 2
    assert "run_in_background" in r.stderr and '"taskIds"' in r.stderr


def test_the_same_loop_in_the_background_runs():
    r = run({"command": "while ! test -f /tmp/x; do sleep 30; done", "run_in_background": True})
    assert r.returncode == 0 and r.stderr == ""


def test_bad_input_never_blocks():
    r = subprocess.run([sys.executable, str(SCRIPT)], input="not json",
                       capture_output=True, text=True, timeout=10)
    assert r.returncode == 0


WAIT_300 = "timeout 300 bash -c 'until grep -q \"^EXIT=\" /tmp/b.log; do sleep 5; done'; tail -n 40 /tmp/b.log"
WAIT_590 = "timeout 590 bash -c 'until grep -q \"^EXIT=\" /tmp/b.log; do sleep 5; done'; tail -n 40 /tmp/b.log"
SUB = {"agent_id": "a7cb72e7ece11c6ce", "agent_type": "general-purpose"}


def test_main_thread_keeps_the_60_s_limit():
    r = run({"command": "sleep 120; tail -5 /tmp/b.log"})
    assert r.returncode == 2


def test_subagent_waits_up_to_540_s_in_one_call():
    assert run({"command": WAIT_300}, **SUB).returncode == 0
    assert run({"command": "sleep 540; tail /tmp/b.log"}, **SUB).returncode == 0


def test_subagent_over_540_s_is_told_to_wait_in_one_call():
    for cmd in (WAIT_590, "until grep -q EXIT /tmp/b.log; do sleep 5; done"):
        r = run({"command": cmd}, **SUB)
        assert r.returncode == 2, cmd
        assert "ONE" in r.stderr and "timeout 540 bash -c" in r.stderr


def transcript(path, tool_use_id, name, tool_input):
    """One assistant line as Claude Code 2.1.358 writes it before PreToolUse."""
    path.parent.mkdir(parents=True, exist_ok=True)
    line = {"type": "assistant", "isSidechain": False, "message": {
        "role": "assistant", "type": "message", "content": [
            {"type": "tool_use", "id": tool_use_id, "name": name,
             "input": tool_input, "caller": {"type": "direct"}}]}}
    path.write_text(json.dumps({"type": "user", "message": {"content": "x"}}) + "\n"
                    + json.dumps(line) + "\n")


# Blocked on 2026-12-30 05:56 (toolu_01LJfQsc7JYVKhSTcbpqwwg4). Claude Code runs
# Bash-matched hooks for Monitor and reports it as tool_name "Bash" with only
# command and description (captured with a logging hook, Claude Code 2.1.358).
MONITOR_CMD = ("timeout 900 bash -c 'until [ $(grep -c rc= /var/tmp/claude-1000/p/s/tasks/"
               "bhvhfr72a.output) -ge 24 ]; do sleep 5; done'")


def test_monitor_is_never_blocked_on_a_main_thread(tmp_path):
    t = tmp_path / "s.jsonl"
    transcript(t, "toolu_01LJfQsc7JYVKhSTcbpqwwg4", "Monitor",
               {"command": MONITOR_CMD, "description": "Wait for all 24 plans"})
    r = run({"command": MONITOR_CMD, "description": "Wait for all 24 plans"},
            transcript_path=str(t), tool_use_id="toolu_01LJfQsc7JYVKhSTcbpqwwg4")
    assert r.returncode == 0 and r.stderr == ""


def test_monitor_is_never_blocked_in_a_subagent(tmp_path):
    t = tmp_path / "s.jsonl"
    t.write_text("")
    transcript(tmp_path / "s" / "subagents" / "agent-a7cb72e7ece11c6ce.jsonl",
               "toolu_01NVPQkrGLkMZs8vnUm5u8uB", "Monitor",
               {"command": "until false; do sleep 5; done", "description": "w"})
    r = run({"command": "until false; do sleep 5; done", "description": "w"},
            transcript_path=str(t), tool_use_id="toolu_01NVPQkrGLkMZs8vnUm5u8uB", **SUB)
    assert r.returncode == 0 and r.stderr == ""


def test_a_bash_call_with_a_transcript_is_still_checked(tmp_path):
    t = tmp_path / "s.jsonl"
    transcript(t, "toolu_x", "Bash", {"command": MONITOR_CMD})
    r = run({"command": MONITOR_CMD}, transcript_path=str(t), tool_use_id="toolu_x")
    assert r.returncode == 2


def test_monitor_tool_name_is_allowed():
    payload = {"tool_name": "Monitor", "tool_input": {"command": MONITOR_CMD, "timeout_ms": 60000}}
    r = subprocess.run([sys.executable, str(SCRIPT)], input=json.dumps(payload),
                       capture_output=True, text=True, timeout=10)
    assert r.returncode == 0
