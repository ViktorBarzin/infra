#!/usr/bin/env python3
"""The rendered hook commands answer exactly as the Python scripts alone do.

Each Bash hook in hooks.json asks `homelab hook <name>` first and runs its
Python script only when that does not answer (cli/hook.go). This test runs
the rendered Claude commands, with the paths pointed at this checkout and a
homelab built from cli/, next to the plain scripts, and requires the same
exit code, stdout and stderr for every case: commands each guard blocks,
written the ways agents write them, commands it allows, malformed input, a
huge command, and a homelab that is missing or too old to know `hook`.

The Go side's own tests are in cli/hook_test.go. Set HOMELAB_HOOK_BIN to a
built homelab to skip the build. Run:
python3 -m pytest -q scripts/workstation/agent-hooks/test_hook_fast_path.py
"""
import concurrent.futures
import json
import os
import shutil
import subprocess
import tempfile

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
CLI = os.path.join(HERE, "..", "..", "..", "cli")
LIBEXEC = "/usr/local/libexec/agent-hooks"
SCRIPTS = {"scan-guard": "scan-guard.py", "etcd-exec-guard": "etcd-exec-guard.py",
           "rm-guard": "rm-guard.py", "sleep-guard": "sleep-guard.py",
           "fixer-suggest": "fixer-suggest.py"}
# build-gate asks the live daemon, so cli/hook_test.go compares it with the
# script against a fake one instead.


@pytest.fixture(scope="module")
def homelab():
    if os.environ.get("HOMELAB_HOOK_BIN"):
        return os.environ["HOMELAB_HOOK_BIN"]
    if not shutil.which("go"):
        pytest.skip("go is not installed")
    out = os.path.join(tempfile.mkdtemp(), "homelab")
    subprocess.run(["go", "build", "-o", out, "."], cwd=CLI, check=True)
    return out


@pytest.fixture(scope="module")
def work():
    d = tempfile.mkdtemp()
    with open(os.path.join(d, "scan.sh"), "w") as f:
        f.write("du -sh /home/*\n")
    with open(os.path.join(d, "watch.sh"), "w") as f:
        f.write("kubectl exec etcd-0 -- etcdctl watch --prefix /\n")
    for name in ("scan.sh", "watch.sh"):
        os.chmod(os.path.join(d, name), 0o755)
    old = os.path.join(d, "old-homelab")   # a homelab from before `hook`
    with open(old, "w") as f:
        f.write("#!/bin/sh\ncat >/dev/null; echo 'run failed' >&2; exit 255\n")
    os.chmod(old, 0o755)
    yield d
    shutil.rmtree(d)


def rendered_commands():
    with open(os.path.join(HERE, "rendered", "claude-hooks.json")) as f:
        hooks = json.load(f)["hooks"]
    out = {}
    for groups in hooks.values():
        for g in groups:
            for h in g["hooks"]:
                for name in SCRIPTS:
                    if f"homelab hook {name} " in h["command"]:
                        out[name] = h["command"].replace(LIBEXEC, HERE)
    assert set(out) == set(SCRIPTS)
    assert "homelab hook build-gate " in json.dumps(hooks)
    return out


COMMANDS = [
    "git status", "cd /tmp && go test ./...", "grep -n foo hook.go | head",
    "rm -rf $X/", "r''m -rf $X/", "/bin/rm -r $Y/*", "for b in a c; do rm -rf $S/$b; done",
    "cd $S && rm -f out/*", "rm -f *", 'rm -rf "${X:?}"/',
    "kubectl exec $P -- sh -c 'cd /x' && echo ok", "bash -c 'f(){ rm -f \"$1\"; }; f x'",
    "sleep 100", "sl'ee'p 100", "sleep 30; sleep 31", "timeout 900 bash -c 'until false; do sleep 5; done'",
    "du -sh ~", "find / -name x", "grep -r x ~", "ls -R /", "rg foo /", "du -sh /usr /var /opt",
    "cat ~/.claude/projects/*/*.jsonl", "cd ~/.claude/projects && grep -l x */*.jsonl",
    "docker run -d postgres:16", "ssh nas.viktorbarzin.lan du -sh /volume1",
    "./scan.sh", "bash scan.sh", ". ./scan.sh", "2>/dev/null ./scan.sh", "cd /tmp; ./scan.sh",
    "kubectl exec etcd-0 -- etcdctl watch --prefix /", "./watch.sh", "cat <<'EOF' | sh\n./watch.sh\nEOF",
    "kubectl get secret x", "echo 'rm -rf / is bad'", "cat <<'EOF'\nrm -rf $X/\nEOF",
]


def payloads(work):
    for c in COMMANDS:
        for extra in ({}, {"agent_id": "a1"}):
            p = {"session_id": "fast-path-test", "hook_event_name": "PreToolUse", "tool_name": "Bash",
                 "tool_input": {"command": c}, "cwd": work, **extra}
            yield json.dumps(p)
    for out in ("Error from server (Forbidden): pods is forbidden", "ſudo: a password is required", "ok"):
        for c in ("kubectl get pods", "sudo ls", "ls"):
            yield json.dumps({"session_id": f"fast-{c}-{out}", "tool_name": "Bash", "tool_input": {"command": c},
                              "tool_response": {"stdout": out, "stderr": ""}})
    yield from ("", "x", "[]", "null", '{"tool_name": "Bash", "tool_input": "x"}',
                '{"tool_name": "Bash", "tool_input": {"command": 5}}',
                '{"tool_name": "Read", "tool_name": "Bash", "tool_input": {"command": "rm -rf $X/"}}',
                '{"tool_name": "Bash", "TOOL_NAME": "Read", "tool_input": {"command": "rm -rf $X/"}}',
                '{"tool_name": "Bash", "tool_input": {"command": "rm -rf $X\\ud800/"}}')
    for tail in ("rm -rf $X/", "true"):   # 180 KB, larger than any real command
        yield json.dumps({"tool_name": "Bash", "tool_input": {"command": "echo hi; " * 20000 + tail}})


def run(cmd, payload, env, cwd):
    with tempfile.TemporaryDirectory() as tmp:   # fixer-suggest counts reminders per session in TMPDIR
        r = subprocess.run(["sh", "-c", cmd], input=payload.encode(), capture_output=True,
                           env=dict(env, TMPDIR=tmp), cwd=cwd)
    return r.returncode, r.stdout, r.stderr


@pytest.mark.parametrize("harness", ["claude", "codex"])
def test_rendered_commands_answer_as_the_scripts_do(homelab, work, harness):
    env = dict(os.environ, AGENT_HOOKS_HARNESS=harness)
    env.pop("T3CODE_THREAD_ID", None)
    binaries = (homelab, os.path.join(work, "missing-homelab"), os.path.join(work, "old-homelab"))
    cases = list(payloads(work))

    def check(job):
        name, cmd, p = job
        want = run(f"python3 {os.path.join(HERE, SCRIPTS[name])}", p, env, work)
        for binary in binaries:
            got = run(cmd.replace("/usr/local/bin/homelab", binary), p, env, work)
            assert got == want, (name, binary, p[:200])

    jobs = [(name, cmd.replace("export AGENT_HOOKS_HARNESS=claude; ", ""), p)
            for name, cmd in rendered_commands().items() for p in cases]
    with concurrent.futures.ThreadPoolExecutor(8) as ex:
        list(ex.map(check, jobs))
