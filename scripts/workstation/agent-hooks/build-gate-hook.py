#!/usr/bin/env python3
"""PreToolUse(Bash) hook: queue a heavy build or test in the background when
the devvm build gate is full.

On 2026-12-27 about 10 agents ran builds and tests at once and stalled the
devvm's disk for everyone. The build gate (scripts/build-gate,
specs/010-build-gate) now holds heavy agent commands in the kernel until one
of 3 slots frees. A held foreground Bash call would sit until Claude's tool
timeout (2 minutes by default) killed it, and the agent would retry and lose
its place. So before a Bash call runs, this hook asks the gate's daemon
`would-wait <command>`:

  no   (light, or a slot this user may take is free)  the call runs unchanged.
  yes  the call runs in the background with a 2-hour timeout, and the agent
       is told it is queued, who holds the slots, and to wait for it before
       ending its turn; inside T3 Code, to hold the turn with
       t3_background_wait.

The daemon owns classification, so this hook has none of its own. It holds
nothing: the kernel hold is the enforcement, this is advice. A missing
socket, no answer within 200 ms, or any error means exit 0 with no output,
and the call runs as if the hook were not there.
"""
import json
import os
import socket
import sys
import time

SOCKET = "/run/build-gate/sock"
BUDGET_S = 0.2
BACKGROUND_TIMEOUT_MS = 2 * 60 * 60 * 1000

NOTE = ("build-gate: no build slot you may use is free, so this command was moved to the "
        "background with a 2-hour timeout. It is queued and starts when a slot frees. Gate: {notice}. "
        "Wait for it to finish before you end your turn; you are told when it exits.")
T3_NOTE = (" In T3 Code, hold the turn with t3_background_wait "
           "{{\"taskIds\": [\"<this command's background task id>\"]}}.")


def ask(command, path, budget=BUDGET_S):
    """Send `would-wait <command>` and return the reply line, or None."""
    deadline = time.monotonic() + budget
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(budget)
        s.connect(path)
        s.sendall(b"would-wait " + command.encode())
        s.shutdown(socket.SHUT_WR)
        reply = b""
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                return None
            s.settimeout(left)
            chunk = s.recv(4096)
            if not chunk:
                break
            reply += chunk
    return reply.decode(errors="replace").strip()


def decide(payload, path=None, env=None):
    """The hook's JSON output for payload, or None to change nothing."""
    path = path or SOCKET
    env = os.environ if env is None else env
    if not isinstance(payload, dict) or payload.get("tool_name") != "Bash":
        return None
    tool_input = payload.get("tool_input")
    if not isinstance(tool_input, dict) or tool_input.get("run_in_background"):
        return None
    command = tool_input.get("command")
    if not isinstance(command, str) or not command.strip():
        return None
    try:
        reply = ask(command, path)
    except OSError:
        return None
    if not reply or not reply.startswith("yes"):
        return None
    notice = reply[3:].strip().removeprefix("build-gate:").strip().rstrip(".")
    note = NOTE.format(notice=notice)
    if env.get("T3CODE_THREAD_ID"):
        note += T3_NOTE.format()
    updated = dict(tool_input)
    updated["run_in_background"] = True
    updated["timeout"] = BACKGROUND_TIMEOUT_MS
    return {"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "updatedInput": updated,
        "additionalContext": note,
    }}


def main():
    try:
        out = decide(json.load(sys.stdin))
    except Exception:
        sys.exit(0)                        # a hook bug must never block real work
    if out:
        print(json.dumps(out))
    sys.exit(0)


if __name__ == "__main__":
    main()
