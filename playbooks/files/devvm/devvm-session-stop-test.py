#!/usr/bin/env python3
"""Checks for devvm-session-stop, with a fake t3 CLI and a fake T3 websocket.

    python3 playbooks/files/devvm/devvm-session-stop-test.py

Nothing here talks to a real T3 server.
"""
import importlib.util
import json
import os
import shutil
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                      "devvm-session-stop")


def load():
    spec = importlib.util.spec_from_loader("devvm_session_stop", loader=None)
    mod = importlib.util.module_from_spec(spec)
    with open(SCRIPT) as fh:
        exec(compile(fh.read(), SCRIPT, "exec"), mod.__dict__)
    return mod


S = load()

REQUEST = {"id": "r1", "thread_id": "thread-a", "port": 3773,
           "reason": "devvm-io-guard: this thread read 300 MB"}


class FakeT3:
    def __init__(self):
        self.calls = []
        self.fail = set()

    def __call__(self, args):
        self.calls.append(args)
        if args[0] in self.fail:
            raise S.StopError("t3 %s failed" % args[0])
        if args[:2] == ["thread", "show"]:
            return json.dumps({"thread": {"threadId": "thread-a", "title": "Build tv",
                                          "link": "https://app.t3.codes/threads/env/thread-a",
                                          "status": "running"}, "messages": []})
        if args[:3] == ["auth", "session", "issue"]:
            return json.dumps({"sessionId": "sess-1", "token": "secret-token"})
        return ""


class Stop(unittest.TestCase):
    def setUp(self):
        self.t3 = FakeT3()
        self.dispatched = []
        self.dispatch_error = None

    def dispatch(self, port, token, thread_id, reason):
        if self.dispatch_error:
            raise self.dispatch_error
        self.dispatched.append((port, token, thread_id, reason))

    def stop(self):
        return S.stop(REQUEST, t3=self.t3, dispatch=self.dispatch)

    def test_stops_the_thread_and_reports_its_title_and_link(self):
        result = self.stop()
        self.assertEqual(result, {"id": "r1", "ok": True, "title": "Build tv",
                                  "link": "https://app.t3.codes/threads/env/thread-a"})
        self.assertEqual(self.dispatched, [(3773, "secret-token", "thread-a",
                                            REQUEST["reason"])])

    def test_the_token_is_short_lived_scoped_and_revoked(self):
        self.stop()
        issue = next(c for c in self.t3.calls if c[:3] == ["auth", "session", "issue"])
        self.assertIn("--ttl", issue)
        self.assertEqual(issue[issue.index("--ttl") + 1], "2m")
        scopes = [issue[i + 1] for i, a in enumerate(issue) if a == "--scope"]
        self.assertEqual(scopes, ["orchestration:read", "orchestration:operate"])
        self.assertEqual(self.t3.calls[-1], ["auth", "session", "revoke", "sess-1"])

    def test_a_refused_stop_still_revokes_the_token(self):
        self.dispatch_error = S.StopError("thread.stop failed: not interruptible")
        with self.assertRaises(S.StopError):
            self.stop()
        self.assertEqual(self.t3.calls[-1], ["auth", "session", "revoke", "sess-1"])

    def test_the_token_never_reaches_the_result_or_the_error(self):
        self.dispatch_error = S.StopError("boom")
        out = S.run(REQUEST, t3=self.t3, dispatch=self.dispatch)
        self.assertEqual(out["ok"], False)
        self.assertNotIn("secret-token", json.dumps(out))


class Main(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="session-stop-test-")
        self.req = os.path.join(self.dir, "stop-wizard.json")
        with open(self.req, "w") as fh:
            json.dump(REQUEST, fh)

    def tearDown(self):
        shutil.rmtree(self.dir, ignore_errors=True)

    def test_writes_the_result_where_the_guard_reads_it(self):
        t3 = FakeT3()
        code = S.main([self.req], env={"RUNTIME_DIRECTORY": self.dir}, t3=t3,
                      dispatch=lambda *a: None)
        self.assertEqual(code, 0)
        with open(os.path.join(self.dir, "result.json")) as fh:
            self.assertEqual(json.load(fh)["ok"], True)

    def test_a_failure_is_written_too_and_exits_nonzero(self):
        t3 = FakeT3()
        t3.fail.add("thread")
        code = S.main([self.req], env={"RUNTIME_DIRECTORY": self.dir}, t3=t3,
                      dispatch=lambda *a: None)
        self.assertEqual(code, 1)
        with open(os.path.join(self.dir, "result.json")) as fh:
            out = json.load(fh)
        self.assertEqual((out["id"], out["ok"]), ("r1", False))
        self.assertIn("t3 thread failed", out["error"])


if __name__ == "__main__":
    unittest.main(verbosity=1)
