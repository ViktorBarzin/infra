#!/usr/bin/env python3
"""Tests for first-party-deploy.sh, the Woodpecker step that rolls a
first-party app onto a freshly built image (.woodpecker/first-party-deploy.yml).

Run: python3 scripts/first_party_deploy_test.py

A fake kubectl on PATH records every call, so the tests check exactly which
`set image` and `rollout status` commands the script would run. The script is
copied next to a stub maintenance-gate.py that logs its arguments and exits
with FAKE_GATE_RC (default 0), so the tests check how the script asks the gate
(spec 005 gate.window-wide).
"""
import os
import shutil
import stat
import subprocess
import tempfile
import unittest

_HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(_HERE, "first-party-deploy.sh")
G = "ghcr.io/viktorbarzin"
DIGEST = "sha256:" + "a" * 64


STUB_GATE = '#!/bin/sh\nprintf "%s\\n" "$*" >> "$GATE_LOG"\nexit "${FAKE_GATE_RC:-0}"\n'


def _executable(path, text):
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC)


def _lines(path):
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return f.read().splitlines()


def run_with_gate(env_vars, gate=True):
    """Run a copy of the script; return (rc, kubectl calls, output, gate calls)."""
    with tempfile.TemporaryDirectory() as d:
        log = os.path.join(d, "calls")
        gate_log = os.path.join(d, "gate_calls")
        _executable(os.path.join(d, "kubectl"), '#!/bin/sh\nprintf "%s\\n" "$*" >> "$KUBECTL_LOG"\n')
        script = os.path.join(d, "first-party-deploy.sh")
        shutil.copy(SCRIPT, script)
        if gate:
            _executable(os.path.join(d, "maintenance-gate.py"), STUB_GATE)
        env = {"PATH": d + ":/usr/bin:/bin", "KUBECTL_LOG": log, "GATE_LOG": gate_log}
        env.update(env_vars)
        p = subprocess.run(["sh", script], env=env, capture_output=True, text=True)
        return p.returncode, _lines(log), p.stdout + p.stderr, _lines(gate_log)


def run(env_vars):
    rc, calls, out, _ = run_with_gate(env_vars)
    return rc, calls, out


class SingleContainerApps(unittest.TestCase):
    CASES = {
        "excalidraw": ("excalidraw", "excalidraw", "excalidraw", "excalidraw-library"),
        "interview-prep-app": ("interview-prep-app", "interview-prep-app", "interview-prep-app", "interview-prep-app"),
        "k8s-portal": ("k8s-portal", "k8s-portal", "portal", "k8s-portal"),
        "learning": ("learning", "learning", "learning", "learning"),
        "pages-publish": ("pages-publish", "pages-publish", "pages-publish", "pages-publish"),
    }

    def test_each_app_sets_its_own_image_then_waits(self):
        for app, (ns, deploy, container, image) in self.CASES.items():
            with self.subTest(app=app):
                rc, calls, out = run({"APP": app, "IMAGE_TAG": "abc123"})
                self.assertEqual(rc, 0, out)
                self.assertEqual(calls, [
                    f"-n {ns} set image deployment/{deploy} {container}={G}/{image}:abc123",
                    f"-n {ns} rollout status deployment/{deploy} --timeout=300s",
                ])


class MultiContainerApps(unittest.TestCase):
    def test_trading_bot_moves_both_deployments_together(self):
        rc, calls, out = run({"APP": "trading-bot", "IMAGE_TAG": "0.1.109"})
        self.assertEqual(rc, 0, out)
        svc = f"{G}/trading-bot-service:0.1.109"
        workers = " ".join(f"{c}={svc}" for c in (
            "signal-generator", "learning-engine", "market-data",
            "meet-kevin-watcher", "kevin-signal-bridge", "trade-executor"))
        self.assertEqual(calls, [
            f"-n trading-bot set image deployment/trading-bot-frontend "
            f"dashboard={G}/trading-bot-dashboard:0.1.109 api-gateway={svc}",
            f"-n trading-bot set image deployment/trading-bot-workers {workers}",
            "-n trading-bot rollout status deployment/trading-bot-frontend --timeout=300s",
            "-n trading-bot rollout status deployment/trading-bot-workers --timeout=300s",
        ])


class MaintenanceGate(unittest.TestCase):
    """The script asks scripts/maintenance-gate.py before any kubectl call."""

    def test_refused_while_window_open(self):
        """gate.window-wide (US4 scenario 3): a gate refusal stops every app before kubectl."""
        for app in ("learning", "k8s-portal", "trading-bot"):
            with self.subTest(app=app):
                rc, calls, out, gate = run_with_gate({"APP": app, "IMAGE_TAG": "abc", "FAKE_GATE_RC": "3"})
                self.assertNotEqual(rc, 0, out)
                self.assertEqual(calls, [], "kubectl must not run while the gate refuses")
                self.assertEqual(len(gate), 1)
                self.assertIn("refused by the maintenance gate", out)

    def test_gate_gets_every_target_once(self):
        """gate.window-wide: one gate call names each <ns>/<deploy> the trigger would roll."""
        rc, calls, out, gate = run_with_gate({"APP": "trading-bot", "IMAGE_TAG": "0.1.109"})
        self.assertEqual(rc, 0, out)
        self.assertEqual(gate, ["deploy trading-bot/trading-bot-frontend trading-bot/trading-bot-workers"])
        self.assertEqual(len(calls), 4)

    def test_single_target(self):
        """gate.window-wide: a one-Deployment app asks for its one target."""
        rc, _, out, gate = run_with_gate({"APP": "k8s-portal", "IMAGE_TAG": "abc"})
        self.assertEqual(rc, 0, out)
        self.assertEqual(gate, ["deploy k8s-portal/k8s-portal"])

    def test_bad_input_never_reaches_the_gate(self):
        """gate.window-wide: input is validated before the gate makes any outside call."""
        for env in ({"APP": "keel", "IMAGE_TAG": "abc"}, {"APP": "learning", "IMAGE_TAG": "$(id)"}):
            with self.subTest(env=env):
                rc, calls, out, gate = run_with_gate(env)
                self.assertNotEqual(rc, 0, out)
                self.assertEqual(calls, [])
                self.assertEqual(gate, [])

    def test_missing_gate_refuses(self):
        """gate.window-wide: without the gate the deploy cannot tell a window is open, so it refuses."""
        rc, calls, out, _ = run_with_gate({"APP": "learning", "IMAGE_TAG": "abc"}, gate=False)
        self.assertNotEqual(rc, 0, out)
        self.assertEqual(calls, [])
        self.assertIn("refused by the maintenance gate", out)


class Refusals(unittest.TestCase):
    def assertRefused(self, env):
        rc, calls, out = run(env)
        self.assertNotEqual(rc, 0, out)
        self.assertEqual(calls, [], "kubectl must not run on a refused trigger")

    def test_unknown_app(self):
        self.assertRefused({"APP": "keel", "IMAGE_TAG": "abc"})

    def test_missing_app(self):
        self.assertRefused({"IMAGE_TAG": "abc"})

    def test_missing_tag(self):
        self.assertRefused({"APP": "learning"})

    def test_bad_tags(self):
        for tag in ["a b", "x;rm -rf /", "../evil", "-flag", "t" * 129, "a@b", "$(id)"]:
            with self.subTest(tag=tag):
                self.assertRefused({"APP": "learning", "IMAGE_TAG": tag})

    def test_bad_digest(self):
        for digest in ["sha256:short", "md5:" + "a" * 64, DIGEST + ";id"]:
            with self.subTest(digest=digest):
                self.assertRefused({"APP": "learning", "IMAGE_TAG": "v1", "IMAGE_DIGEST": digest})

    def test_accepts_semver_and_full_sha_tags(self):
        for tag in ["v0.1.2", "0.1.109", "4f3bd20f79015b7daa6dbc9230b1512110167990", "latest"]:
            with self.subTest(tag=tag):
                rc, calls, out = run({"APP": "learning", "IMAGE_TAG": tag})
                self.assertEqual(rc, 0, out)


if __name__ == "__main__":
    unittest.main()
