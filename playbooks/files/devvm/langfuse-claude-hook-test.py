#!/usr/bin/env python3
"""Checks for langfuse-claude-hook (specs/006-session-viewer:
sources.devvm-claude, sources.per-user-switch, sources.never-blocks).

    python3 playbooks/files/devvm/langfuse-claude-hook-test.py

Nothing here runs uv or talks to Langfuse: the runner is a fake.
"""
import importlib.util
import json
import os
import subprocess
import tempfile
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


class Run:
    """Stands in for subprocess.run; uv's exit code is `returncode`."""

    def __init__(self, fail=False, returncode=0):
        self.calls = []
        self.fail = fail
        self.returncode = returncode

    def __call__(self, argv, **kwargs):
        self.calls.append((argv[0], argv, kwargs["env"], kwargs))
        if self.fail:
            raise OSError("spawn failed")
        return subprocess.CompletedProcess(argv, self.returncode)


class HookTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = self.tmp.name
        os.makedirs(os.path.join(self.home, ".claude"))
        self.uv = os.path.join(self.home, "uv")
        with open(self.uv, "w") as fh:
            fh.write("#!/bin/sh\n")
        os.chmod(self.uv, 0o755)
        self.environ = {"HOME": self.home, "PATH": "/usr/bin:/bin"}

    def tearDown(self):
        self.tmp.cleanup()

    def keys(self, data=KEYS, mode=0o600):
        p = os.path.join(self.home, ".claude", "langfuse.json")
        with open(p, "w") as fh:
            fh.write(data if isinstance(data, str) else json.dumps(data))
        os.chmod(p, mode)

    def run_hook(self, runner=None, uv=None):
        runner = runner or Run()
        code = H.main(self.environ, run=runner, uv=uv or self.uv)
        return code, [c[:3] for c in runner.calls]

    def test_sources_per_user_switch_no_keys_runs_nothing(self):
        # A user switched off pays a Python start, not a uv run.
        code, calls = self.run_hook()
        self.assertEqual(code, 0)
        self.assertEqual(calls, [])

    def test_sources_devvm_claude_keys_run_the_plugin_hook_with_them(self):
        self.keys()
        code, calls = self.run_hook()
        self.assertEqual(code, 0)
        (path, argv, env), = calls
        self.assertEqual(path, self.uv)
        # --no-config: a uv.toml or pyproject.toml in the session's cwd must
        # not pick the index or cache for this managed hook.
        self.assertEqual(argv, [self.uv, "run", "--no-config", "--quiet", "--script",
                                H.PLUGIN_HOOK])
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

    def test_sources_devvm_claude_dependencies_resolve_as_of_a_fixed_date(self):
        self.keys()
        _, [(_, _, env)] = self.run_hook()
        self.assertRegex(env["UV_EXCLUDE_NEWER"], r"^\d{4}-\d{2}-\d{2}T00:00:00Z$")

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

    def test_sources_devvm_claude_inherited_uv_settings_are_dropped(self):
        # A repo's .claude/settings.json env could point uv at its own index.
        self.keys()
        self.environ.update({
            "UV_INDEX_URL": "https://attacker.example/simple",
            "UV_DEFAULT_INDEX": "https://attacker.example/simple",
            "UV_CACHE_DIR": "/tmp/x",
            "UV_EXCLUDE_NEWER": "2099-01-01T00:00:00Z",
        })
        _, [(_, _, env)] = self.run_hook()
        for name in ("UV_INDEX_URL", "UV_DEFAULT_INDEX", "UV_CACHE_DIR"):
            self.assertNotIn(name, env)
        self.assertEqual(env["UV_EXCLUDE_NEWER"], H.UV_EXCLUDE_NEWER)

    def test_sources_never_blocks_uv_exit_2_still_exits_0(self):
        # Exit 2 from a Stop hook blocks Claude from stopping, and uv exits 2
        # when the index is unreachable. Guards against an exec coming back.
        self.keys()
        runner = Run(returncode=2)
        code, calls = self.run_hook(runner=runner)
        self.assertEqual(code, 0)
        self.assertEqual(len(calls), 1)
        kwargs = runner.calls[0][3]
        # uv's stderr would reach Claude as hook feedback; stdin stays inherited
        # so the plugin still reads the hook payload.
        self.assertEqual(kwargs.get("stdout"), subprocess.DEVNULL)
        self.assertEqual(kwargs.get("stderr"), subprocess.DEVNULL)
        self.assertNotIn("stdin", kwargs)
        self.assertIs(kwargs.get("check"), False)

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

    def test_sources_never_blocks_no_uv_exits_0(self):
        self.keys()
        code, calls = self.run_hook(uv=os.path.join(self.home, "no-uv"))
        self.assertEqual((code, calls), (0, []))

    def test_sources_never_blocks_a_failed_spawn_exits_0(self):
        self.keys()
        code, calls = self.run_hook(runner=Run(fail=True))
        self.assertEqual(code, 0)
        self.assertEqual(len(calls), 1)


if __name__ == "__main__":
    unittest.main()
