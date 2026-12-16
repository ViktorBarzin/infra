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


LOCKED = S.StopError("t3 auth session failed: SqlError: database is locked")


class FakeT3:
    def __init__(self):
        self.calls = []
        self.fail = set()
        self.locked = {}   # first argument -> how many calls fail as locked

    def __call__(self, args):
        self.calls.append(args)
        if self.locked.get(args[0], 0) > 0:
            self.locked[args[0]] -= 1
            raise S.StopError("t3 %s failed: SqlError: database is locked" % args[0])
        if args[0] in self.fail:
            raise S.StopError("t3 %s failed" % args[0])
        if args[:2] == ["thread", "show"]:
            return json.dumps({"thread": {"threadId": "thread-a", "title": "Build tv",
                                          "link": "https://app.t3.codes/threads/env/thread-a",
                                          "status": "running"}, "messages": []})
        if args[:3] == ["auth", "session", "issue"]:
            return json.dumps({"sessionId": "sess-1", "token": "secret-token"})
        return ""


class FakeClock:
    def __init__(self):
        self.now = 0.0
        self.slept = []

    def __call__(self):
        return self.now

    def sleep(self, secs):
        self.slept.append(secs)
        self.now += secs


class Stop(unittest.TestCase):
    def setUp(self):
        self.t3 = FakeT3()
        self.dispatched = []
        self.dispatch_error = None
        self.killed = []
        self.thread_pids = [4242, 4243]
        self.clock = FakeClock()

    def dispatch(self, port, token, thread_id, reason):
        if self.dispatch_error:
            raise self.dispatch_error
        self.dispatched.append((port, token, thread_id, reason))

    def kill(self, thread_id):
        self.killed.append(thread_id)
        return list(self.thread_pids)

    def stop(self):
        return S.stop(REQUEST, t3=self.t3, dispatch=self.dispatch, kill=self.kill,
                      clock=self.clock, sleep=self.clock.sleep)

    def test_stops_the_thread_and_reports_its_title_and_link(self):
        result = self.stop()
        self.assertEqual(result, {"id": "r1", "ok": True, "via": "t3", "title": "Build tv",
                                  "link": "https://app.t3.codes/threads/env/thread-a"})
        self.assertEqual(self.killed, [])

    # 2026-12-16: during a stall t3 serve held statev2.sqlite past the CLI's
    # fixed 5 s busy timeout, so `thread show` failed and the stop never ran.
    def test_a_locked_title_lookup_does_not_block_the_stop(self):
        self.t3.locked["thread"] = 1
        result = self.stop()
        self.assertEqual((result["ok"], result["via"], result["title"], result["link"]),
                         (True, "t3", "", ""))
        self.assertEqual(len(self.dispatched), 1)

    def test_a_locked_token_issue_is_retried(self):
        self.t3.locked["auth"] = 3
        result = self.stop()
        self.assertEqual((result["ok"], result["via"]), (True, "t3"))
        issues = [c for c in self.t3.calls if c[:3] == ["auth", "session", "issue"]]
        self.assertEqual(len(issues), 4)
        self.assertTrue(self.clock.slept)

    def test_token_retries_stop_at_the_deadline_and_end_the_processes(self):
        self.t3.locked["auth"] = 10**6
        result = self.stop()
        self.assertLessEqual(self.clock.now, S.ISSUE_DEADLINE + S.ISSUE_RETRY_SECS)
        self.assertEqual(result, {"id": "r1", "ok": True, "via": "signal",
                                  "pids": [4242, 4243], "title": "Build tv",
                                  "link": "https://app.t3.codes/threads/env/thread-a"})
        self.assertEqual(self.killed, ["thread-a"])
        self.assertEqual(self.dispatched, [])

    def test_a_refused_stop_ends_the_processes(self):
        self.dispatch_error = S.StopError("thread.stop did not go through: TimeoutError")
        result = self.stop()
        self.assertEqual((result["ok"], result["via"]), (True, "signal"))
        self.assertEqual(self.killed, ["thread-a"])

    def test_other_failures_are_not_retried(self):
        self.t3.fail.add("auth")
        self.stop()
        issues = [c for c in self.t3.calls if c[:3] == ["auth", "session", "issue"]]
        self.assertEqual(len(issues), 1)

    def test_no_process_to_end_is_a_failure(self):
        self.t3.fail.add("auth")
        self.thread_pids = []
        with self.assertRaises(S.StopError) as ctx:
            self.stop()
        self.assertIn("t3 auth failed", str(ctx.exception))
        self.assertIn("no process", str(ctx.exception))

    def test_the_polite_stop_sends_the_request(self):
        self.stop()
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
        self.stop()
        self.assertEqual(self.t3.calls[-1], ["auth", "session", "revoke", "sess-1"])

    def test_the_token_never_reaches_the_result_or_the_error(self):
        self.dispatch_error = S.StopError("boom")
        self.thread_pids = []
        out = S.run(REQUEST, t3=self.t3, dispatch=self.dispatch, kill=self.kill,
                    clock=self.clock, sleep=self.clock.sleep)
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
                      dispatch=lambda *a: None, kill=lambda thread_id: [])
        self.assertEqual(code, 0)
        with open(os.path.join(self.dir, "result.json")) as fh:
            self.assertEqual(json.load(fh)["ok"], True)

    def test_a_failure_is_written_too_and_exits_nonzero(self):
        t3 = FakeT3()
        t3.fail.add("auth")
        code = S.main([self.req], env={"RUNTIME_DIRECTORY": self.dir}, t3=t3,
                      dispatch=lambda *a: None, kill=lambda thread_id: [])
        self.assertEqual(code, 1)
        with open(os.path.join(self.dir, "result.json")) as fh:
            out = json.load(fh)
        self.assertEqual((out["id"], out["ok"]), ("r1", False))
        self.assertIn("t3 auth failed", out["error"])


class KillThread(unittest.TestCase):
    """kill_thread against a fake /proc: only the named thread's processes."""

    def setUp(self):
        self.proc = tempfile.mkdtemp(prefix="session-stop-proc-")
        self.signals = []
        self.alive = set()

    def tearDown(self):
        shutil.rmtree(self.proc, ignore_errors=True)

    def add(self, pid, env, readable=True):
        d = os.path.join(self.proc, str(pid))
        os.mkdir(d)
        path = os.path.join(d, "environ")
        with open(path, "w") as fh:
            fh.write("\0".join("%s=%s" % kv for kv in env.items()) + "\0")
        if not readable:
            os.chmod(path, 0)
        self.alive.add(pid)

    def signal(self, pid, sig):
        if pid not in self.alive:
            raise ProcessLookupError(pid)
        self.signals.append((pid, sig))
        if sig == 0:
            return
        if sig == S.signal.SIGTERM and pid != 12:   # 12 ignores SIGTERM
            self.alive.discard(pid)
        if sig == S.signal.SIGKILL:
            self.alive.discard(pid)

    def test_ends_only_the_threads_processes_and_kills_what_stays(self):
        self.add(11, {"T3CODE_THREAD_ID": "thread-a", "PATH": "/bin"})
        self.add(12, {"T3CODE_THREAD_ID": "thread-a"})
        self.add(13, {"T3CODE_THREAD_ID": "thread-ab"})
        self.add(14, {"PATH": "/bin"})
        self.add(15, {"T3CODE_THREAD_ID": "thread-a"}, readable=os.geteuid() == 0)
        os.mkdir(os.path.join(self.proc, "self"))
        clock = FakeClock()
        pids = S.kill_thread("thread-a", proc_root=self.proc, own_pid=99,
                             send=self.signal, clock=clock, sleep=clock.sleep)
        expected = [11, 12, 15] if os.geteuid() == 0 else [11, 12]
        self.assertEqual(pids, expected)
        self.assertIn((12, S.signal.SIGKILL), self.signals)
        self.assertNotIn((11, S.signal.SIGKILL), self.signals)
        self.assertFalse({13, 14} & {p for p, _ in self.signals})

    def test_never_signals_itself(self):
        self.add(99, {"T3CODE_THREAD_ID": "thread-a"})
        clock = FakeClock()
        pids = S.kill_thread("thread-a", proc_root=self.proc, own_pid=99,
                             send=self.signal, clock=clock, sleep=clock.sleep)
        self.assertEqual((pids, self.signals), ([], []))


if __name__ == "__main__":
    unittest.main(verbosity=1)
