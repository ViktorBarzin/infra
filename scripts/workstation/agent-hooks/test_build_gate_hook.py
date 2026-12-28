"""build-gate-hook: move a heavy Claude Bash call to the background when the
build gate says it would wait (specs/010-build-gate, claude.*). The daemon is
faked by a Unix socket server that answers the way contracts/protocol.md says.
"""
import importlib.util
import json
import os
import pathlib
import socket
import subprocess
import sys
import tempfile
import threading
import time

import pytest

HERE = pathlib.Path(__file__).parent
SCRIPT = HERE / "build-gate-hook.py"
spec = importlib.util.spec_from_file_location("build_gate_hook", SCRIPT)
hook = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hook)

NOTICE = 'build-gate: waiting, 3 of 3 build slots in use. Holders: alice "go test ./..." (2m0s)'


class FakeGate:
    """A daemon stand-in: records each request, replies with `reply` after
    `delay` seconds, or closes without a reply when reply is None."""

    def __init__(self, reply, delay=0.0):
        self.dir = tempfile.mkdtemp(prefix="bgh-")
        self.path = os.path.join(self.dir, "sock")
        self.reply, self.delay, self.requests = reply, delay, []
        self.srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.srv.bind(self.path)
        self.srv.listen(4)
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            try:
                conn, _ = self.srv.accept()
            except OSError:
                return
            with conn:
                data = b""
                while chunk := conn.recv(4096):
                    data += chunk
                self.requests.append(data.decode())
                time.sleep(self.delay)
                if self.reply is not None:
                    try:
                        conn.sendall(self.reply.encode() + b"\n")
                    except OSError:
                        pass

    def close(self):
        self.srv.close()


@pytest.fixture
def gate(request):
    made = []

    def make(reply, delay=0.0):
        g = FakeGate(reply, delay)
        made.append(g)
        return g

    yield make
    for g in made:
        g.close()


def payload(command, **extra):
    return {"tool_name": "Bash", "hook_event_name": "PreToolUse",
            "tool_input": {"command": command, "description": "run tests", **extra}}


# claude.background-when-full: a yes moves the call to the background with a
# 2-hour timeout, keeps the rest of the input, and tells the agent it is queued.
def test_yes_moves_to_background(gate):
    g = gate("yes " + NOTICE)
    out = hook.decide(payload("cd web && npm ci"), path=g.path, env={})
    hso = out["hookSpecificOutput"]
    assert hso["hookEventName"] == "PreToolUse"
    assert hso["updatedInput"] == {"command": "cd web && npm ci", "description": "run tests",
                                   "run_in_background": True, "timeout": 7200000}
    assert "permissionDecision" not in hso  # the normal permission flow stays
    note = hso["additionalContext"]
    assert "queued" in note and "background" in note
    assert 'Gate: waiting, 3 of 3 build slots in use. Holders: alice "go test ./..."' in note
    assert note.count("build-gate:") == 1
    assert "t3_background_wait" not in note
    assert g.requests == ["would-wait cd web && npm ci"]


# claude.t3-wait-note: inside T3 Code the note names t3_background_wait.
def test_t3_note(gate):
    g = gate("yes " + NOTICE)
    out = hook.decide(payload("npm test"), path=g.path, env={"T3CODE_THREAD_ID": "thread-1"})
    assert "t3_background_wait" in out["hookSpecificOutput"]["additionalContext"]


# claude.foreground-when-free: a no leaves the call unchanged.
def test_no_runs_unchanged(gate):
    g = gate("no")
    assert hook.decide(payload("go test ./..."), path=g.path, env={}) is None


# A multi-line command reaches the daemon whole; the client ends the request
# by closing its write side (protocol framing).
def test_multiline_command_sent_whole(gate):
    g = gate("no")
    cmd = "cd web\nnpm ci\ngit commit -F - <<'EOF'\nmsg\nEOF"
    hook.decide(payload(cmd), path=g.path, env={})
    assert g.requests == ["would-wait " + cmd]


# safety.fail-open: a missing socket, a daemon that does not answer within
# 200 ms, a closed connection or an unknown reply change nothing.
@pytest.mark.parametrize("reply,delay", [(None, 0.0), ("yes " + NOTICE, 0.5), ("error unknown request", 0.0), ("", 0.0)])
def test_daemon_trouble_changes_nothing(gate, reply, delay):
    g = gate(reply, delay)
    start = time.monotonic()
    assert hook.decide(payload("npm ci"), path=g.path, env={}) is None
    assert time.monotonic() - start < 0.45


def test_missing_socket_changes_nothing():
    assert hook.decide(payload("npm ci"), path="/nonexistent/build-gate/sock", env={}) is None


# A call already in the background is left alone; so is any other tool.
def test_background_and_other_tools_untouched(gate):
    g = gate("yes " + NOTICE)
    assert hook.decide(payload("npm ci", run_in_background=True), path=g.path, env={}) is None
    assert hook.decide({"tool_name": "Read", "tool_input": {"file_path": "x"}}, path=g.path, env={}) is None
    assert hook.decide(payload(""), path=g.path, env={}) is None
    assert g.requests == []


# main(): JSON on stdout for a yes, nothing for a no, exit 0 either way.
def test_main_prints_json_on_yes(gate, monkeypatch, capsys):
    g = gate("yes " + NOTICE)
    monkeypatch.setattr(hook, "SOCKET", g.path)
    monkeypatch.setattr(sys, "stdin", __import__("io").StringIO(json.dumps(payload("npm test"))))
    with pytest.raises(SystemExit) as e:
        hook.main()
    assert e.value.code == 0
    out = json.loads(capsys.readouterr().out)
    assert out["hookSpecificOutput"]["updatedInput"]["run_in_background"] is True


# The hook exits 0 with no output on any error: bad input here, run as
# Claude runs it.
@pytest.mark.parametrize("stdin", ["not json", "", "[]", json.dumps({"tool_name": "Bash", "tool_input": None})])
def test_bad_input_exits_zero_silently(stdin):
    r = subprocess.run([sys.executable, str(SCRIPT)], input=stdin, capture_output=True, text=True, timeout=10)
    assert r.returncode == 0 and r.stdout == "" and r.stderr == ""
