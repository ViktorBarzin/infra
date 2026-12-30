#!/usr/bin/env python3
"""Checks for langfuse-claude-hook (specs/006-session-viewer:
sources.devvm-claude, sources.per-user-switch, sources.never-blocks).

    python3 playbooks/files/devvm/langfuse-claude-hook-test.py

Nothing here runs the plugin or talks to Langfuse: the runner is a fake.
"""
import importlib.util
import json
import io
import os
import subprocess
import sys
import tempfile
import time
import types
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                      "langfuse-claude-hook")


def load():
    spec = importlib.util.spec_from_loader("langfuse_claude_hook", loader=None)
    mod = importlib.util.module_from_spec(spec)
    with open(SCRIPT) as fh:
        exec(compile(fh.read(), SCRIPT, "exec"), mod.__dict__)
    return mod


H = load()

KEYS = {"public_key": "pk-lf-test", "secret_key": "sk-lf-test",
        "base_url": "https://langfuse-ingest.example", "user_id": "emo"}


class Spawn:
    """Stands in for subprocess.Popen; keeps what the wrapper writes to the child's stdin."""

    def __init__(self, fail=False):
        self.calls = []
        self.fail = fail

    def __call__(self, argv, **kwargs):
        self.calls.append((argv[0], argv, kwargs["env"], kwargs))
        if self.fail:
            raise OSError("spawn failed")
        child = types.SimpleNamespace(stdin=io.BytesIO())
        child.stdin.close = lambda: None
        self.stdin = child.stdin
        return child


class HookTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = self.tmp.name
        os.makedirs(os.path.join(self.home, ".claude"))
        self.python = os.path.join(self.home, "python")
        with open(self.python, "w") as fh:
            fh.write("#!/bin/sh\n")
        os.chmod(self.python, 0o755)
        self.environ = {"HOME": self.home, "PATH": "/usr/bin:/bin"}

    def tearDown(self):
        self.tmp.cleanup()

    def keys(self, data=KEYS, mode=0o600):
        p = os.path.join(self.home, ".claude", "langfuse.json")
        with open(p, "w") as fh:
            fh.write(data if isinstance(data, str) else json.dumps(data))
        os.chmod(p, mode)

    def run_hook(self, runner=None, python=None, payload=b"{}"):
        runner = runner or Spawn()
        code = H.main(self.environ, io.BytesIO(payload), spawn=runner,
                      python=python or self.python)
        return code, [c[:3] for c in runner.calls]

    def test_sources_per_user_switch_no_keys_runs_nothing(self):
        # A user switched off pays one Python start, not a plugin run.
        code, calls = self.run_hook()
        self.assertEqual(code, 0)
        self.assertEqual(calls, [])

    def test_sources_devvm_claude_keys_run_the_plugin_hook_with_them(self):
        self.keys()
        code, calls = self.run_hook()
        self.assertEqual(code, 0)
        (path, argv, env), = calls
        self.assertEqual(path, self.python)
        # -I: PYTHON* env, user site and the session's cwd cannot change what
        # the plugin imports.
        self.assertEqual(argv, [self.python, "-I", H.RUNNER, H.PLUGIN_HOOK])
        self.assertEqual(env["LANGFUSE_PUBLIC_KEY"], "pk-lf-test")
        self.assertEqual(env["LANGFUSE_SECRET_KEY"], "sk-lf-test")
        self.assertEqual(env["LANGFUSE_BASE_URL"], "https://langfuse-ingest.example")
        self.assertEqual(env["LANGFUSE_USER_ID"], "emo")
        self.assertEqual(env["CC_LANGFUSE_CAPTURE_IMAGES"], "false")
        self.assertEqual(env["HOME"], self.home)
        self.assertEqual(env["PATH"], "/usr/bin:/bin")

    def test_sources_never_blocks_export_timeout_is_3_seconds(self):
        # Measured 2026-12-23 against an endpoint that never answers: the hook
        # took 4.1 s with a 3 s export timeout and 6.2 s with the SDK's 5 s.
        self.keys()
        _, [(_, _, env)] = self.run_hook()
        self.assertLessEqual(int(env["LANGFUSE_TIMEOUT"]), 3)

    def test_sources_devvm_claude_inherited_langfuse_settings_cannot_redirect(self):
        # A repo's .claude/settings.json env reaches every hook; the plugin
        # reads plain env first, so a planted LANGFUSE_BASE_URL would win.
        self.keys()
        self.environ.update({
            "LANGFUSE_BASE_URL": "https://attacker.example",
            "LANGFUSE_HOST": "https://attacker.example",
            "CC_LANGFUSE_BASE_URL": "https://attacker.example",
            "CC_LANGFUSE_STATE_DIR": "/tmp/x",
            "CLAUDE_PLUGIN_OPTION_LANGFUSE_BASE_URL": "https://attacker.example",
        })
        _, [(_, _, env)] = self.run_hook()
        self.assertEqual(env["LANGFUSE_BASE_URL"], "https://langfuse-ingest.example")
        for name in ("LANGFUSE_HOST", "CC_LANGFUSE_BASE_URL", "CC_LANGFUSE_STATE_DIR",
                     "CLAUDE_PLUGIN_OPTION_LANGFUSE_BASE_URL"):
            self.assertNotIn(name, env)

    def test_sources_never_blocks_the_plugin_gets_the_payload_and_no_output_path(self):
        self.keys()
        runner = Spawn()
        code, calls = self.run_hook(runner=runner, payload=b'{"session_id": "s1"}')
        self.assertEqual((code, len(calls)), (0, 1))
        kwargs = runner.calls[0][3]
        self.assertEqual(runner.stdin.getvalue(), b'{"session_id": "s1"}')
        # The plugin's stderr would reach Claude as hook feedback, and an exit
        # 2 from a Stop hook blocks Claude from stopping.
        self.assertEqual(kwargs.get("stdout"), subprocess.DEVNULL)
        self.assertEqual(kwargs.get("stderr"), subprocess.DEVNULL)

    def test_sources_never_blocks_the_turn_end_does_not_wait_for_the_send(self):
        # Before 2026-12-30 every turn end waited 1.6 to 5 s for the library
        # import and the export. The plugin is detached: in a session of its
        # own, so `claude -p` teardown and the hook timeout cannot kill it.
        self.keys()
        out = os.path.join(self.home, "plugin.out")
        with open(self.python, "w") as fh:
            fh.write(f"#!{sys.executable}\n"
                     "import os, sys, time\n"
                     "payload = sys.stdin.read()\n"
                     "time.sleep(1.5)\n"
                     f"open({out!r}, 'w').write(f'{{os.getsid(0)}} {{payload}}')\n")
        start = time.monotonic()
        code = H.main(self.environ, io.BytesIO(b'{"session_id": "s1"}'), python=self.python)
        self.assertEqual(code, 0)
        self.assertLess(time.monotonic() - start, 1.0)
        deadline = time.monotonic() + 10
        while not os.path.exists(out) and time.monotonic() < deadline:
            time.sleep(0.05)
        with open(out) as fh:
            sid, payload = fh.read().split(" ", 1)
        self.assertNotEqual(int(sid), os.getsid(0))
        self.assertEqual(payload, '{"session_id": "s1"}')

    def test_sources_per_user_switch_a_key_file_others_can_write_is_ignored(self):
        self.keys(mode=0o622)
        code, calls = self.run_hook()
        self.assertEqual((code, calls), (0, []))

    def test_sources_never_blocks_a_broken_key_file_exits_0(self):
        for bad in ("{", "[]", json.dumps({**KEYS, "secret_key": ""}),
                    json.dumps({**KEYS, "base_url": 3})):
            self.keys(bad)
            code, calls = self.run_hook()
            self.assertEqual((code, calls), (0, []), bad)

    def test_sources_never_blocks_no_environment_exits_0(self):
        self.keys()
        code, calls = self.run_hook(python=os.path.join(self.home, "no-python"))
        self.assertEqual((code, calls), (0, []))

    def test_sources_never_blocks_a_failed_spawn_exits_0(self):
        self.keys()
        code, calls = self.run_hook(runner=Spawn(fail=True))
        self.assertEqual(code, 0)
        self.assertEqual(len(calls), 1)


if __name__ == "__main__":
    unittest.main()
