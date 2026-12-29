"""sleep-guard: refuse foreground waits over 60 s. Commands are real agent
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


def run(tool_input):
    payload = {"tool_name": "Bash", "tool_input": tool_input}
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
