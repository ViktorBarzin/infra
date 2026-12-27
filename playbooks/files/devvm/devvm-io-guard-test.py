#!/usr/bin/env python3
"""Checks for devvm-io-guard's decisions, against a fake /proc and cgroup tree.

Run it by hand, from anywhere, with no dependencies:

    python3 playbooks/files/devvm/devvm-io-guard-test.py

The guard throttles every user and kills processes owned by other users, so
three things are pinned down here: which processes it is willing to kill, which
one it picks, and when it moves between watching, clamping and killing. Nothing
here touches the real disk, the real cgroups or a real process.

The argv shapes are the ones measured on the devvm on 2026-10-11. An agent's
grep, find and rg in the Bash tool are shell-snapshot functions that run the
claude binary with argv0 set to ugrep, bfs or rg, and the built-in Grep tool
does the same with ugrep. Real grep shows up behind xargs, which does not see
shell functions.
"""
import importlib.util
import json
import os
import shutil
import signal
import sys
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                      "devvm-io-guard")

BASH_SCOPE = ("/user.slice/user-1000.slice/user@1000.service/app.slice/"
              "run-u5001.scope")
PANE_SCOPE = ("/user.slice/user-1000.slice/user@1000.service/app.slice/"
              "tmux-spawn-abc.scope")
EMO_SCOPE = ("/user.slice/user-1002.slice/user@1002.service/app.slice/"
             "run-u77.scope")
SYSTEM = "/system.slice/docker.service"
# T3 runs every agent, and every command an agent runs, flat in one system
# unit per user. The cgroup path keeps systemd's escape for the dash literally.
T3_UNIT = "/system.slice/system-t3\\x2dserve.slice/t3-serve@wizard.service"
T3_EMO = "/system.slice/system-t3\\x2dserve.slice/t3-serve@emo.service"
# The T3 user service (2026-12-27): upstream's t3code.service in the user's
# own systemd, inside their login slice.
T3_USER = "/user.slice/user-1000.slice/user@1000.service/app.slice/t3code.service"
CLAUDE = "/home/wizard/.local/share/claude/versions/2.3.1"
MB = 1024 * 1024


def load():
    spec = importlib.util.spec_from_loader("devvm_io_guard", loader=None)
    mod = importlib.util.module_from_spec(spec)
    with open(SCRIPT) as fh:
        exec(compile(fh.read(), SCRIPT, "exec"), mod.__dict__)
    return mod


G = load()


class Box:
    """A fake /proc and /sys/fs/cgroup, plus a record of what the guard did."""

    def __init__(self):
        self.root = tempfile.mkdtemp(prefix="io-guard-test-")
        self.proc = os.path.join(self.root, "proc")
        self.cg = os.path.join(self.root, "cg")
        self.state = os.path.join(self.root, "run")
        os.makedirs(os.path.join(self.proc, "pressure"))
        os.makedirs(os.path.join(self.cg, "user.slice"))
        self.signals = []
        self.fairshare_runs = 0
        self.lines = []
        self.pressure(0.0, 0.0)
        # Reads per second the whole devvm disk completes; run_until writes
        # /proc/diskstats from it. Above the guard's OWN_RIOPS by default, so
        # the devvm itself is the reader unless a test says otherwise.
        self.disk_rate = 300
        # Bytes per second the whole devvm disk reads; the session stop
        # compares one T3 thread's reads with this.
        self.disk_bytes_rate = 0
        # Milliseconds each read takes on the devvm disk. 30 ms is a congested
        # host disk, so a clamp holds unless a test says the disk is fast.
        self.disk_await_ms = 30
        self.disk_read_ms = 0.0        # cumulative, grows like the kernel's
        self.disk_t = 0
        self.units_started = []
        self.scope_rates = {}
        self.disk(0)

    def close(self):
        shutil.rmtree(self.root, ignore_errors=True)

    def pressure(self, avg10, avg60):
        """Fractions, as the guard thinks of them; the file holds percent."""
        with open(os.path.join(self.proc, "pressure", "io"), "w") as fh:
            fh.write("some avg10=%.2f avg60=%.2f avg300=0.00 total=1\n"
                     % (avg10 * 100, avg60 * 100))
            fh.write("full avg10=%.2f avg60=%.2f avg300=0.00 total=1\n"
                     % (avg10 * 100, avg60 * 100))

    def disk(self, t):
        self.disk_read_ms += self.disk_rate * max(t - self.disk_t, 0) * self.disk_await_ms
        self.disk_t = t
        with open(os.path.join(self.proc, "diskstats"), "w") as fh:
            fh.write("   8       0 sda 9 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n")
            fh.write(" 252       0 dm-0 %d 0 %d %d 0 0 0 0 0 0 0 0 0 0 0 0 0\n"
                     % (int(self.disk_rate * t), int(self.disk_bytes_rate * t / 512),
                        int(self.disk_read_ms)))
        for cgroup, rate in self.scope_rates.items():
            self.scope_rios(cgroup, int(rate * t))

    def scope_rios(self, cgroup, rios):
        d = os.path.join(self.cg, cgroup.lstrip("/"))
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "io.stat"), "w") as fh:
            fh.write("252:0 rbytes=%d wbytes=0 rios=%d wios=0 dbytes=0 "
                     "dios=0\n" % (rios * 4096, rios))

    def slice(self, uid, rios=0):
        d = os.path.join(self.cg, "user.slice", "user-%d.slice" % uid)
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "io.stat"), "w") as fh:
            fh.write("7:7 rbytes=1 wbytes=0 rios=9 wios=0 dbytes=0 dios=0\n")
            fh.write("252:0 rbytes=%d wbytes=0 rios=%d wios=0 dbytes=0 "
                     "dios=0\n" % (rios * 4096, rios))
        iomax = os.path.join(d, "io.max")
        if not os.path.exists(iomax):
            open(iomax, "w").close()

    def io_max(self, uid):
        with open(os.path.join(self.cg, "user.slice", "user-%d.slice" % uid,
                               "io.max")) as fh:
            return fh.read().strip()

    def t3(self, cgroup, rios=0):
        """A user's T3 unit, with its read count on the root disk."""
        self.scope_rios(cgroup, rios)
        iomax = os.path.join(self.cg, cgroup.lstrip("/"), "io.max")
        if not os.path.exists(iomax):
            open(iomax, "w").close()

    def t3_split(self, cgroup):
        """A delegated T3 unit: systemd starts the server in <unit>/server
        (DelegateSubgroup=server); agents belong in <unit>/agents."""
        unit = os.path.join(self.cg, cgroup.lstrip("/"))
        for sub in ("server", "agents"):
            os.makedirs(os.path.join(unit, sub), exist_ok=True)
            open(os.path.join(unit, sub, "cgroup.procs"), "a").close()
            open(os.path.join(unit, sub, "io.max"), "a").close()
        open(os.path.join(unit, "cgroup.subtree_control"), "a").close()

    def procs_in(self, cgroup):
        with open(os.path.join(self.cg, cgroup.lstrip("/"), "cgroup.procs")) as fh:
            return {int(x) for x in fh.read().split()}

    def t3_io_max(self, cgroup):
        with open(os.path.join(self.cg, cgroup.lstrip("/"), "io.max")) as fh:
            return fh.read().strip()

    def proc_add(self, pid, argv, cgroup, ppid=1, start=1000,
                 read_bytes=0, blkio_ticks=0, stderr=None, environ=None):
        d = os.path.join(self.proc, str(pid))
        os.makedirs(os.path.join(d, "fd"), exist_ok=True)
        with open(os.path.join(d, "environ"), "wb") as fh:
            fh.write(b"".join(("%s=%s\0" % kv).encode()
                              for kv in (environ or {}).items()))
        with open(os.path.join(d, "cmdline"), "wb") as fh:
            fh.write(b"\0".join(a.encode() for a in argv) + b"\0")
        with open(os.path.join(d, "cgroup"), "w") as fh:
            fh.write("0::%s\n" % cgroup)
        if stderr:
            os.symlink(stderr, os.path.join(d, "fd", "2"))
        scope = os.path.join(self.cg, cgroup.lstrip("/"))
        os.makedirs(scope, exist_ok=True)
        with open(os.path.join(scope, "cgroup.procs"), "a") as fh:
            fh.write("%d\n" % pid)
        self.proc_io(pid, read_bytes, blkio_ticks, ppid=ppid, start=start)

    def proc_io(self, pid, read_bytes, blkio_ticks, ppid=None, start=None):
        d = os.path.join(self.proc, str(pid))
        if ppid is None or start is None:
            with open(os.path.join(d, "stat")) as fh:
                old = G.parse_stat(fh.read())
            ppid = old["ppid"] if ppid is None else ppid
            start = old["starttime"] if start is None else start
        # Field 3 onwards; field N sits at index N-3.
        rest = ["0"] * 50
        rest[0] = "S"
        rest[1] = str(ppid)          # field 4
        rest[19] = str(start)        # field 22
        rest[39] = str(blkio_ticks)  # field 42
        with open(os.path.join(d, "stat"), "w") as fh:
            fh.write("%d (2.3.1 x) %s\n" % (pid, " ".join(rest)))
        with open(os.path.join(d, "io"), "w") as fh:
            fh.write("rchar: %d\nwchar: 0\nsyscr: 1\nsyscw: 0\n"
                     "read_bytes: %d\nwrite_bytes: 0\n"
                     "cancelled_write_bytes: 0\n" % (read_bytes, read_bytes))

    def proc_del(self, pid):
        shutil.rmtree(os.path.join(self.proc, str(pid)), ignore_errors=True)

    def guard(self, **overrides):
        env = {
            "DEVVM_IO_GUARD_DRY_RUN": "0",
            "DEVVM_IO_GUARD_DEVNUM": "252:0",
            "DEVVM_IO_GUARD_PROC_ROOT": self.proc,
            "DEVVM_IO_GUARD_CGROUP_ROOT": self.cg,
            "DEVVM_IO_GUARD_STATE_DIR": self.state,
            "DEVVM_IO_GUARD_TEXTFILE_DIR": "",
        }
        env.update({"DEVVM_IO_GUARD_" + k: str(v)
                    for k, v in overrides.items()})
        cfg = G.Config(env)

        def kill(pid, sig):
            self.signals.append((pid, sig))

        def fairshare():
            self.fairshare_runs += 1

        return G.Guard(cfg, kill=kill, run_fairshare=fairshare,
                       log=self.lines.append, uid_name=lambda u: "u%d" % u,
                       start_unit=self.units_started.append)

    def session_result(self, user, result):
        """What devvm-session-stop@<user> writes when it has stopped a thread."""
        d = os.path.join(self.root, "results", "devvm-session-stop-" + user)
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "result.json"), "w") as fh:
            json.dump(result, fh)

    def logged(self, word):
        return [line for line in self.lines if ("action=%s " % word) in line]


class Scanners(unittest.TestCase):
    def test_measured_agent_shapes_are_scanners(self):
        for argv in (["ugrep", "-G", "--hidden", "-r", "foo", "/home"],
                     ["bfs", "-S", "dfs", "/", "-name", "x"],
                     ["rg", "foo", "/"],
                     ["/usr/bin/grep", "-l", "foo", "a.jsonl"],
                     ["egrep", "x"], ["du", "-sh", "/home"],
                     ["find", "/", "-name", "x"], ["tree", "/"],
                     ["locate", "x"], ["ls", "-R", "/"], ["ls", "-laR", "/"],
                     ["ls", "--recursive", "/"]):
            self.assertTrue(G.is_scanner(argv), argv)

    def test_everything_else_is_left_to_the_throttle(self):
        for argv in ([CLAUDE, "--session-id", "x"],
                     ["/home/wizard/.local/bin/claude"],
                     ["npm", "ci"], ["node", "vitest"], ["python3", "x.py"],
                     ["git", "grep", "foo"], ["ls", "-la", "/"],
                     ["ls", "-r"], ["tmux"], ["sshd: wizard"], ["xargs", "grep"],
                     ["docker", "buildx", "build", "."], []):
            self.assertFalse(G.is_scanner(argv), argv)

    def test_only_user_slice_processes_are_eligible(self):
        self.assertTrue(G.eligible(["ugrep", "x"], BASH_SCOPE))
        self.assertTrue(G.eligible(["ugrep", "x"], PANE_SCOPE))
        self.assertFalse(G.eligible(["ugrep", "x"], SYSTEM))
        self.assertFalse(G.eligible(["ugrep", "x"],
                                    "/system.slice/user.slice-lookalike"))

    def test_an_agent_scan_under_t3_is_eligible(self):
        self.assertTrue(G.eligible(["ugrep", "-r", "x", "/home"], T3_UNIT))
        self.assertTrue(G.eligible(["bfs", "/"], T3_EMO))
        self.assertFalse(G.eligible([CLAUDE], T3_UNIT))
        self.assertFalse(G.eligible(
            ["ugrep", "x"], "/system.slice/system-t3\\x2dserve.slice"))

    def test_psi_is_read_as_a_fraction(self):
        text = ("some avg10=30.60 avg60=13.97 avg300=17.36 total=3\n"
                "full avg10=27.62 avg60=12.72 avg300=16.19 total=2\n")
        self.assertEqual(G.parse_psi(text), (0.2762, 0.1272))


class Stages(unittest.TestCase):
    """Watch, clamp, kill, release, against a fake clock."""

    def setUp(self):
        self.box = Box()
        self.box.slice(1000, rios=0)
        self.box.slice(1002, rios=0)
        self.out = os.path.join(self.box.root, "task.output")
        open(self.out, "w").close()

    def tearDown(self):
        self.box.close()

    def run_until(self, guard, start, end, every=2, before=None):
        t = start
        while t <= end:
            if before:
                before(t)
            self.box.disk(t)
            guard.step(t)
            t += every
        return t

    def grow(self, pid, rate_bytes, rate_ticks):
        """A process that keeps reading: counters climb with the clock."""
        def before(t):
            self.box.proc_io(pid, int(rate_bytes * t), int(rate_ticks * t))
        return before

    def test_brief_pressure_does_nothing(self):
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        self.run_until(g, 0, 18)
        self.assertFalse(g.clamped)
        self.assertEqual(self.box.io_max(1000), "")

    def test_pressure_for_twenty_seconds_clamps_reading_slices(self):
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        rios = {"n": 0}

        def before(t):
            rios["n"] += 50
            self.box.slice(1000, rios=rios["n"])
            self.box.slice(1002, rios=rios["n"])
        self.run_until(g, 0, 20, before=before)
        self.assertTrue(g.clamped)
        # Two slices read in the window, so 100 total is 50 each.
        self.assertEqual(self.box.io_max(1000), "252:0 riops=50")
        self.assertEqual(self.box.io_max(1002), "252:0 riops=50")
        with open(os.path.join(self.box.state, "clamp")) as fh:
            self.assertEqual(fh.read().strip(), "50")
        self.assertEqual(len(self.box.logged("clamp")), 1)

    def test_a_lone_reader_gets_the_whole_clamp(self):
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        rios = {"n": 0}

        def before(t):
            rios["n"] += 50
            self.box.slice(1000, rios=rios["n"])
        self.run_until(g, 0, 20, before=before)
        self.assertEqual(self.box.io_max(1000), "252:0 riops=100")

    def test_the_ceiling_only_tightens_while_clamped(self):
        # Live on 2026-10-12 the reader count flipped between 1 and 2 every
        # few seconds, and the ceiling flipped 50 <-> 100 with it. Hold the
        # tightest value until release instead.
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        rios = {"a": 0, "b": 0}

        def both(t):
            rios["a"] += 50
            rios["b"] += 50
            self.box.slice(1000, rios=rios["a"])
            self.box.slice(1002, rios=rios["b"])

        def one(t):
            rios["a"] += 50
            self.box.slice(1000, rios=rios["a"])
        t = self.run_until(g, 0, 20, before=both)
        self.assertEqual(self.box.io_max(1000), "252:0 riops=50")
        t = self.run_until(g, t, t + 30, before=one)
        self.assertEqual(g.reading_slices(), ["user-1000.slice"])
        self.assertEqual(self.box.io_max(1000), "252:0 riops=50")
        self.assertEqual(self.box.logged("clamp-adjust"), [])
        # A third reader still tightens it.
        self.box.slice(1003, rios=0)
        rios["c"] = 0

        def three(t):
            both(t)
            rios["c"] += 50
            self.box.slice(1003, rios=rios["c"])
        self.run_until(g, t, t + 12, before=three)
        self.assertEqual(self.box.io_max(1003), "252:0 riops=33")
        self.assertEqual(len(self.box.logged("clamp-adjust")), 1)

    def test_t3_agents_are_clamped_with_their_users_slice(self):
        # 2026-12-11: T3 agents made 57% of the devvm's reads over 7 days and
        # login slices 12%, yet the guard clamped only the login slices
        # ("readers=-") and the agents kept the disk saturated.
        self.box.t3(T3_UNIT)
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        rios = {"n": 0}

        def before(t):
            rios["n"] += 50
            self.box.t3(T3_UNIT, rios=rios["n"])
        self.run_until(g, 0, 20, before=before)
        self.assertTrue(g.clamped)
        # The T3 unit is the only reader, so it gets the whole clamp; the idle
        # login slices are held to it too, as a lone reader's always were.
        self.assertEqual(self.box.t3_io_max(T3_UNIT), "252:0 riops=100")
        self.assertEqual(self.box.io_max(1000), "252:0 riops=100")
        self.assertIn("readers=t3:wizard", self.box.logged("clamp")[0])

    def test_the_clamp_is_split_over_every_reading_cgroup(self):
        # A user reading from a terminal and from T3 at once takes two shares,
        # so the devvm as a whole stays under CLAMP_RIOPS.
        self.box.t3(T3_UNIT)
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        rios = {"n": 0}

        def before(t):
            rios["n"] += 50
            self.box.t3(T3_UNIT, rios=rios["n"])
            self.box.slice(1000, rios=rios["n"])
            self.box.slice(1002, rios=rios["n"])
        self.run_until(g, 0, 20, before=before)
        self.assertEqual(self.box.t3_io_max(T3_UNIT), "252:0 riops=33")
        self.assertEqual(self.box.io_max(1000), "252:0 riops=33")
        self.assertEqual(self.box.io_max(1002), "252:0 riops=33")

    # 2026-12-16: the T3 server shared one io.max with every agent it ran, so
    # agent builds starved the server's own database and git reads and the T3
    # UI stalled ("thread list" failed after 10 s). A delegated unit keeps
    # the server in <unit>/server, uncapped, and the agents in <unit>/agents.
    def test_a_split_t3_unit_is_clamped_on_its_agents_only(self):
        self.box.t3(T3_UNIT)
        self.box.t3_split(T3_UNIT)
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        rios = {"n": 0}

        def before(t):
            rios["n"] += 50
            self.box.t3(T3_UNIT, rios=rios["n"])
        self.run_until(g, 0, 20, before=before)
        self.assertTrue(g.clamped)
        self.assertEqual(self.box.t3_io_max(T3_UNIT + "/agents"), "252:0 riops=100")
        self.assertEqual(self.box.t3_io_max(T3_UNIT + "/server"), "")
        self.assertEqual(self.box.t3_io_max(T3_UNIT), "")

    def test_agents_are_moved_out_of_the_server_group(self):
        self.box.t3(T3_UNIT)
        self.box.t3_split(T3_UNIT)
        server = T3_UNIT + "/server"
        agent = {"T3CODE_THREAD_ID": "thread-a", "HOME": "/home/wizard"}
        self.box.proc_add(500, ["t3", "serve"], server)
        self.box.proc_add(501, ["claude", "--output-format", "stream-json"],
                          server, ppid=500, environ=agent)
        # Playwright starts Chrome with its own environment, so the marker
        # is gone; its ancestry still says it is agent work.
        self.box.proc_add(502, ["chrome-headless-shell"], server, ppid=501)
        # The server's own git calls for checkpoints stay with the server.
        self.box.proc_add(503, ["git", "status"], server, ppid=500)
        g = self.box.guard()
        self.run_until(g, 0, 2)
        self.assertEqual(self.box.procs_in(T3_UNIT + "/agents"), {501, 502})
        with open(os.path.join(self.box.cg, T3_UNIT.lstrip("/"),
                               "cgroup.subtree_control")) as fh:
            self.assertIn("+io", fh.read())

    def test_agents_of_the_t3_user_service_are_split_too(self):
        self.box.t3(T3_USER)
        self.box.t3_split(T3_USER)
        server = T3_USER + "/server"
        self.box.proc_add(600, ["t3", "serve"], server)
        self.box.proc_add(601, ["claude"], server, ppid=600,
                          environ={"T3CODE_THREAD_ID": "thread-b"})
        g = self.box.guard()
        self.run_until(g, 0, 2)
        self.assertEqual(self.box.procs_in(T3_USER + "/agents"), {601})

    def test_the_t3_user_service_belongs_to_its_user(self):
        self.assertEqual(G.t3_owner(T3_USER + "/agents", lambda uid: "wizard"), "wizard")
        self.assertEqual(G.t3_owner(T3_UNIT, lambda uid: "x"), "wizard")
        self.assertIsNone(G.t3_owner("/user.slice/user-1000.slice/session-3.scope",
                                     lambda uid: "wizard"))

    def test_an_unsplit_t3_unit_is_left_alone(self):
        self.box.t3(T3_UNIT)
        self.box.proc_add(501, ["claude"], T3_UNIT,
                          environ={"T3CODE_THREAD_ID": "thread-a"})
        g = self.box.guard()
        self.run_until(g, 0, 4)
        self.assertFalse(os.path.exists(
            os.path.join(self.box.cg, T3_UNIT.lstrip("/"), "agents")))

    def test_an_agent_scan_under_t3_is_killed_alone(self):
        # The T3 unit also holds the T3 server and every agent, so only the
        # scanner goes, never the unit.
        self.box.t3(T3_UNIT)
        self.box.proc_add(1100, ["/usr/bin/t3", "serve"], T3_UNIT, start=5)
        self.box.proc_add(1101, [CLAUDE], T3_UNIT, ppid=1100, start=6)
        self.box.proc_add(1102, ["ugrep", "-r", "x", "/home"], T3_UNIT,
                          ppid=1101, start=7)
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        self.run_until(g, 0, 50, before=self.grow(1102, 4 * MB, 50))
        self.assertEqual(self.box.signals, [(1102, signal.SIGTERM)])
        self.assertIn("user=t3:wizard", self.box.logged("kill")[0])
        g.step(52)
        kill_file = os.path.join(self.box.cg, T3_UNIT.lstrip("/"),
                                 "cgroup.kill")
        self.assertFalse(os.path.exists(kill_file))

    def test_release_lifts_the_t3_clamp_through_fairshare(self):
        self.box.t3(T3_UNIT)
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        rios = {"n": 0}

        def before(t):
            rios["n"] += 50
            self.box.t3(T3_UNIT, rios=rios["n"])
        self.run_until(g, 0, 20, before=before)
        self.assertTrue(g.clamped)
        self.box.pressure(0.0, 0.0)
        self.run_until(g, 22, 90)
        self.assertFalse(g.clamped)
        self.assertEqual(self.box.fairshare_runs, 1)

    def test_scanner_is_killed_after_the_clamp_fails_to_help(self):
        self.box.proc_add(400, ["zsh", "-c", "source snap; grep -r x ~"],
                          BASH_SCOPE, ppid=1, start=10, stderr=self.out)
        self.box.proc_add(401, ["ugrep", "-r", "x", "/home"], BASH_SCOPE,
                          ppid=400, start=11, stderr="/dev/null")
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        # 20 s to clamp, then 30 s clamped before a kill is allowed.
        self.run_until(g, 0, 48, before=self.grow(401, 4 * MB, 50))
        self.assertEqual(self.box.signals, [])
        self.run_until(g, 50, 50, before=self.grow(401, 4 * MB, 50))
        # The scope holds nothing but the shell and the scanner, so the whole
        # command goes, which is what stops an xargs batch from carrying on.
        self.assertEqual(sorted(self.box.signals),
                         [(400, signal.SIGTERM), (401, signal.SIGTERM)])
        self.assertEqual(len(self.box.logged("kill")), 1)
        # The message lands where Claude reads the command's output: the
        # scope's shell, because the scanner's own stderr went to /dev/null.
        with open(self.out) as fh:
            note = fh.read()
        self.assertIn("devvm-io-guard", note)
        self.assertIn("homelab claude-sessions sql", note)
        # Two seconds later anything left in the scope is SIGKILLed.
        g.step(52)
        kill_file = os.path.join(self.box.cg, BASH_SCOPE.lstrip("/"),
                                 "cgroup.kill")
        with open(kill_file) as fh:
            self.assertEqual(fh.read().strip(), "1")

    def test_kill_needs_pressure_still_high(self):
        self.box.proc_add(401, ["ugrep", "x"], PANE_SCOPE, start=11)
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        self.run_until(g, 0, 40, before=self.grow(401, 4 * MB, 50))
        self.assertTrue(g.clamped)
        self.box.pressure(0.3, 0.5)   # the clamp worked
        self.run_until(g, 42, 70, before=self.grow(401, 4 * MB, 50))
        self.assertEqual(self.box.signals, [])

    def test_builds_are_throttled_never_killed(self):
        self.box.proc_add(500, ["npm", "ci"], BASH_SCOPE, start=10)
        self.box.proc_add(501, ["python3", "loop.py"], PANE_SCOPE, start=10)
        self.box.proc_add(502, ["git", "status"], PANE_SCOPE, start=10)
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)

        def before(t):
            for pid in (500, 501, 502):
                self.box.proc_io(pid, 50 * MB * t, 100 * t)
        self.run_until(g, 0, 120, before=before)
        self.assertTrue(g.clamped)
        self.assertEqual(self.box.signals, [])
        self.assertEqual(self.box.logged("kill"), [])
        # It says why it did nothing, for the calibration read on 2026-10-14.
        self.assertTrue(self.box.logged("no-victim"))

    def test_picks_the_heaviest_scanner_and_waits_out_the_cooldown(self):
        self.box.proc_add(601, ["ugrep", "small"], PANE_SCOPE, start=11)
        self.box.proc_add(602, ["bfs", "-S", "dfs", "/"], EMO_SCOPE, start=11)
        # 2026-10-11: du read 7 MB in 6,100 disk reads over 38 s.
        self.box.scope_rates[EMO_SCOPE] = 160
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)

        def before(t):
            self.box.proc_io(601, 1 * MB * t, 0)
            # du/find shape: few bytes, lots of waiting on the disk.
            self.box.proc_io(602, 10000 * t, 80 * t)
        self.run_until(g, 0, 50, before=before)
        self.assertEqual(self.box.signals, [(602, signal.SIGTERM)])
        # It stays alive in the fake /proc. The cooldown holds off the next
        # decision for 20 s; the stale victim is not killed twice.
        self.run_until(g, 52, 68, before=before)
        self.assertEqual([s for s in self.box.signals
                          if s[1] == signal.SIGTERM], [(602, signal.SIGTERM)])

    def test_a_du_that_waits_minutes_under_the_clamp_is_stopped(self):
        # 2026-12-26: a disk-sizing agent ran `sudo du -sxm <dir>` for each
        # child of every home from T3 for 1h45m. Each du read 0.0-0.4 MB per
        # 10 s and its cgroup could make at most 25-50 reads/s under the
        # clamp, so neither the bytes nor the 1,000-reads gate could pass,
        # and the guard logged no-victim with top_wait_s=8-9 for minutes.
        self.box.t3(T3_UNIT)
        self.box.proc_add(1100, ["/usr/bin/t3", "serve"], T3_UNIT, start=5)
        self.box.proc_add(1102, ["du", "-sxm", "/home/wizard/.local"],
                          T3_UNIT, ppid=1100, start=7)
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        # 0.04 MB/s and 0.9 s of every second blocked on IO.
        grow = self.grow(1102, 0.04 * MB, 90)
        self.run_until(g, 0, 130, before=grow)
        # Under two minutes of waiting it could still be a normal scan.
        self.assertEqual(self.box.signals, [])
        self.assertTrue(self.box.logged("no-victim"))
        # The next decision, 20 s on, finds 135 s of waiting.
        self.run_until(g, 132, 150, before=grow)
        self.assertEqual(self.box.signals, [(1102, signal.SIGTERM)])
        self.assertIn("total_wait_s=", self.box.logged("kill")[0])

    def test_host_load_without_devvm_reads_does_not_clamp(self):
        # 03:24-06:04 on 2026-10-12: pressure stayed high because other VMs
        # kept the host disk busy, while the devvm read 45-137 times a second.
        self.box.disk_rate = 80
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        rios = {"n": 0}

        def before(t):
            rios["n"] += 50
            self.box.slice(1000, rios=rios["n"])
        self.run_until(g, 0, 120, before=before)
        self.assertFalse(g.clamped)
        self.assertEqual(self.box.io_max(1000), "")
        # Said once per episode, so the log shows why nothing happened.
        self.assertEqual(len(self.box.logged("skip-clamp")), 1)
        # The devvm starts reading hard: now it clamps.
        self.box.disk_rate = 300
        self.run_until(g, 122, 150, before=before)
        self.assertTrue(g.clamped)

    def test_small_scanners_are_spared(self):
        # 04:23-04:31 on 2026-10-12: five repo greps killed after reading
        # 0.0-2.3 MB each, for waiting on a disk other VMs kept busy.
        self.box.proc_add(400, ["zsh", "-c", "grep -rn x ."], BASH_SCOPE,
                          start=10)
        self.box.proc_add(401, ["ugrep", "-rn", "structured_metadata", "."],
                          BASH_SCOPE, ppid=400, start=11)
        self.box.scope_rates[BASH_SCOPE] = 20
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        self.run_until(g, 0, 80, before=self.grow(401, 0.2 * MB, 80))
        self.assertTrue(g.clamped)
        self.assertEqual(self.box.signals, [])
        self.assertTrue(self.box.logged("no-victim"))

    def test_the_clamp_gives_up_after_five_minutes(self):
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        self.run_until(g, 0, 20)
        self.assertTrue(g.clamped)
        # The clamp holds the devvm down, but the host stays busy.
        self.box.disk_rate = 60
        self.run_until(g, 22, 318)
        self.assertTrue(g.clamped)
        self.run_until(g, 320, 322)
        self.assertFalse(g.clamped)
        self.assertEqual(len(self.box.logged("release")), 1)
        self.assertIn("reason=max", self.box.logged("release")[0])
        # The devvm is not the reader, so it stays released.
        self.run_until(g, 324, 420)
        self.assertFalse(g.clamped)
        self.assertEqual(len(self.box.logged("clamp")), 1)

    def test_after_five_minutes_a_busy_devvm_earns_the_clamp_again(self):
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        self.run_until(g, 0, 320)
        self.assertFalse(g.clamped)
        self.assertIn("reason=max", self.box.logged("release")[0])
        # Users get TRIGGER_SECS unclamped before it comes back.
        self.run_until(g, 322, 338)
        self.assertFalse(g.clamped)
        self.run_until(g, 340, 342)
        self.assertTrue(g.clamped)
        self.assertEqual(len(self.box.logged("clamp")), 2)

    def test_sigkill_skips_a_recycled_pid(self):
        self.box.proc_add(701, ["ugrep", "x"], PANE_SCOPE, start=11)
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        self.run_until(g, 0, 50, before=self.grow(701, 4 * MB, 50))
        self.assertEqual(self.box.signals, [(701, signal.SIGTERM)])
        # The scanner exits on SIGTERM and the pid is reused by something else.
        self.box.proc_del(701)
        self.box.proc_add(701, ["vim"], PANE_SCOPE, start=999)
        g.step(52)
        self.assertNotIn((701, signal.SIGKILL), self.box.signals)

    def test_a_pane_scope_is_never_killed_whole(self):
        self.box.proc_add(800, [CLAUDE], PANE_SCOPE, start=5)
        self.box.proc_add(801, ["ugrep", "x"], PANE_SCOPE, ppid=800, start=11)
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        self.run_until(g, 0, 52, before=self.grow(801, 4 * MB, 50))
        pids = {pid for pid, _ in self.box.signals}
        self.assertEqual(pids, {801})
        kill_file = os.path.join(self.box.cg, PANE_SCOPE.lstrip("/"),
                                 "cgroup.kill")
        self.assertFalse(os.path.exists(kill_file))

    def test_a_scanner_inside_a_build_takes_only_itself(self):
        self.box.proc_add(900, ["zsh", "-c", "make test"], BASH_SCOPE, start=5)
        self.box.proc_add(901, ["make", "test"], BASH_SCOPE, ppid=900, start=6)
        self.box.proc_add(902, ["grep", "-r", "x", "."], BASH_SCOPE,
                          ppid=901, start=7)
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        self.run_until(g, 0, 52, before=self.grow(902, 4 * MB, 50))
        self.assertEqual({pid for pid, _ in self.box.signals}, {902})

    def test_xargs_parent_goes_with_its_grep(self):
        self.box.proc_add(950, ["python3", "driver.py"], BASH_SCOPE, start=5)
        self.box.proc_add(951, ["xargs", "grep", "-l", "x"], BASH_SCOPE,
                          ppid=950, start=6)
        self.box.proc_add(952, ["grep", "-l", "x", "a", "b"], BASH_SCOPE,
                          ppid=951, start=7)
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        self.run_until(g, 0, 50, before=self.grow(952, 4 * MB, 50))
        self.assertEqual({pid for pid, _ in self.box.signals}, {951, 952})

    def test_release_after_a_quiet_minute(self):
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        rios = {"n": 0}

        def before(t):
            rios["n"] += 50
            self.box.slice(1000, rios=rios["n"])
        self.run_until(g, 0, 20, before=before)
        self.assertTrue(g.clamped)
        self.box.pressure(0.1, 0.3)    # avg60 still above the 0.2 release line
        self.run_until(g, 22, 120)
        self.assertTrue(g.clamped)
        self.box.pressure(0.05, 0.1)
        self.run_until(g, 122, 180)
        self.assertTrue(g.clamped)     # 58 s quiet
        g.step(182)
        self.assertFalse(g.clamped)
        self.assertFalse(os.path.exists(os.path.join(self.box.state, "clamp")))
        # Fairshare puts back whatever it wants, rather than the guard guessing.
        self.assertEqual(self.box.fairshare_runs, 1)
        self.assertEqual(len(self.box.logged("release")), 1)

    # 2026-12-16: the clamp's own waits kept PSI at 0.6-0.87 while the disk
    # answered in 9-10 ms, so every clamp ran its full five minutes and the
    # next burst set it again. Waits in blk-throttle are not in diskstats.
    def test_release_when_the_disk_answers_fast_though_pressure_stays_high(self):
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        self.run_until(g, 0, 20)
        self.assertTrue(g.clamped)
        self.box.disk_await_ms = 9
        self.run_until(g, 22, 78)
        self.assertTrue(g.clamped)     # under a minute of fast reads
        self.run_until(g, 80, 84)
        self.assertFalse(g.clamped)
        self.assertIn("reason=latency", self.box.logged("release")[0])
        self.assertIn("read_await_ms=9.0", self.box.logged("release")[0])
        self.assertEqual(self.box.fairshare_runs, 1)

    def test_a_slow_disk_keeps_the_clamp(self):
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        self.run_until(g, 0, 20)
        self.box.disk_await_ms = 25
        self.run_until(g, 22, 300)
        self.assertTrue(g.clamped)

    def test_too_few_reads_give_no_latency_verdict(self):
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        self.run_until(g, 0, 20)
        self.box.disk_rate = 0.5       # 30 reads a minute
        self.box.disk_await_ms = 5
        self.run_until(g, 22, 200)
        self.assertTrue(g.clamped)

    # 2026-12-16 14:57-15:14: every latency release was followed 20 s later
    # by a new clamp while reads still took 9-13 ms, so users spent 60 s of
    # every 80 at 33 reads/s with the disk 13% busy. A disk fast enough to
    # end a clamp is too fast to start one.
    def test_a_fast_disk_is_not_clamped_however_high_the_pressure(self):
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        self.box.disk_await_ms = 9
        self.run_until(g, 0, 120)
        self.assertFalse(g.clamped)
        self.assertEqual(self.box.io_max(1000), "")
        skips = self.box.logged("skip-clamp")
        self.assertEqual(len(skips), 1)
        self.assertIn("reason=fast", skips[0])
        self.assertIn("read_await_ms=9.0", skips[0])

    def test_after_a_latency_release_only_a_slow_disk_clamps_again(self):
        g = self.box.guard()
        self.box.pressure(0.9, 0.9)
        self.run_until(g, 0, 20)
        self.assertTrue(g.clamped)
        self.box.disk_await_ms = 9
        self.run_until(g, 22, 84)
        self.assertFalse(g.clamped)
        self.run_until(g, 86, 200)
        self.assertFalse(g.clamped)
        self.assertEqual(len(self.box.logged("clamp")), 1)
        self.box.disk_await_ms = 40
        self.run_until(g, 202, 240)
        self.assertTrue(g.clamped)
        self.assertEqual(len(self.box.logged("clamp")), 2)

    def test_dry_run_decides_everything_and_changes_nothing(self):
        self.box.proc_add(401, ["ugrep", "-r", "x", "/"], PANE_SCOPE,
                          start=11, stderr=self.out)
        g = self.box.guard(DRY_RUN=1)
        self.box.pressure(0.9, 0.9)
        rios = {"n": 0}

        def before(t):
            rios["n"] += 50
            self.box.slice(1000, rios=rios["n"])
            self.box.proc_io(401, 4 * MB * t, 50 * t)
        self.run_until(g, 0, 60, before=before)
        self.assertEqual(len(self.box.logged("would-clamp")), 1)
        self.assertEqual(len(self.box.logged("would-kill")), 1)
        self.assertEqual(self.box.signals, [])
        self.assertEqual(self.box.io_max(1000), "")
        self.assertFalse(os.path.exists(os.path.join(self.box.state, "clamp")))
        with open(self.out) as fh:
            self.assertEqual(fh.read(), "")
        self.box.pressure(0.0, 0.0)
        self.run_until(g, 62, 130)
        self.assertEqual(len(self.box.logged("would-release")), 1)
        self.assertEqual(self.box.fairshare_runs, 0)

    def test_a_stale_clamp_from_a_crash_is_cleared_at_start(self):
        os.makedirs(self.box.state)
        with open(os.path.join(self.box.state, "clamp"), "w") as fh:
            fh.write("50\n")
        self.box.guard()
        self.assertFalse(os.path.exists(os.path.join(self.box.state, "clamp")))
        self.assertEqual(self.box.fairshare_runs, 1)

    def test_a_broken_sweep_fails_open(self):
        g = self.box.guard()
        os.unlink(os.path.join(self.box.proc, "pressure", "io"))
        g.safe_step(0)   # logged, not raised
        self.assertTrue(self.box.logged("error"))
        self.assertFalse(g.clamped)


class SessionStop(unittest.TestCase):
    """Stage 3: stop the T3 thread that makes most of the devvm's reads.

    On 2026-12-12 the guard clamped 6 times and logged no-victim 82 times in a
    day: the disk stayed saturated and it had nothing it was allowed to stop,
    because builds and agents are never scanners. In a 20 s sample that
    afternoon one T3 session read 65.5 of the devvm's 116.6 MB.
    """

    def setUp(self):
        self.box = Box()
        self.box.slice(1000, rios=0)
        self.box.t3(T3_UNIT)
        self.box.disk_bytes_rate = 6 * MB
        self.box.proc_add(1100, ["/usr/bin/t3", "serve"], T3_UNIT, start=5)
        self.box.proc_add(1101, [CLAUDE, "--output-format", "stream-json"],
                          T3_UNIT, ppid=1100, start=6,
                          environ={"T3CODE_THREAD_ID": "thread-a", "T3_PORT": "3773"})
        self.box.proc_add(1102, ["node", "vite", "build"], T3_UNIT, ppid=1101,
                          start=7, environ={"T3CODE_THREAD_ID": "thread-a",
                                            "T3_PORT": "3773"})
        self.box.proc_add(1201, [CLAUDE, "--output-format", "stream-json"],
                          T3_UNIT, ppid=1100, start=8,
                          environ={"T3CODE_THREAD_ID": "thread-b", "T3_PORT": "3773"})
        self.rates = {1102: 4 * MB, 1201: MB // 2}

    def tearDown(self):
        self.box.close()

    def run_until(self, g, start, end):
        t = start
        while t <= end:
            for pid, rate in self.rates.items():
                self.box.proc_io(pid, int(rate * t), 0)
            self.box.disk(t)
            g.step(t)
            t += 2
        return t

    def guard(self, **overrides):
        opts = {"SESSION_RESULT_ROOT": os.path.join(self.box.root, "results")}
        opts.update(overrides)
        g = self.box.guard(**opts)
        self.box.pressure(0.9, 0.9)
        return g

    def request(self, user="wizard"):
        with open(os.path.join(self.box.state, "stop-%s.json" % user)) as fh:
            return json.load(fh)

    def test_the_thread_reading_most_of_the_disk_is_stopped(self):
        g = self.guard()
        self.run_until(g, 0, 140)
        self.assertEqual(self.box.units_started, ["devvm-session-stop@wizard.service"])
        req = self.request()
        self.assertEqual((req["thread_id"], req["port"]), ("thread-a", 3773))
        self.assertIn("disk", req["reason"])
        line = self.box.logged("stop-session-requested")[0]
        self.assertIn("thread=thread-a", line)
        self.assertIn("user=wizard", line)

    def test_the_result_is_logged_and_kept_for_the_alert(self):
        g = self.guard()
        self.run_until(g, 0, 140)
        self.box.session_result("wizard", {
            "id": self.request()["id"], "ok": True, "title": 'Build "tv" app',
            "link": "https://app.t3.codes/threads/env/thread-a"})
        g.step(142)
        line = self.box.logged("stop-session")[0]
        self.assertIn("link=https://app.t3.codes/threads/env/thread-a", line)
        self.assertEqual([(s.user, s.thread_id, s.title) for s in g.session_stops],
                         [("wizard", "thread-a", 'Build "tv" app')])
        text = g.metrics_text(142)
        self.assertIn('devvm_io_guard_session_stop{user="wizard",thread_id="thread-a",'
                      'title="Build \\"tv\\" app",'
                      'link="https://app.t3.codes/threads/env/thread-a"}', text)

    def test_a_stop_that_failed_is_logged(self):
        g = self.guard()
        self.run_until(g, 0, 140)
        self.box.session_result("wizard", {"id": self.request()["id"], "ok": False,
                                           "error": "thread.stop refused"})
        g.step(142)
        self.assertIn("thread.stop refused", self.box.logged("stop-session-failed")[0])
        self.assertEqual(g.session_stops, [])

    def test_a_stop_with_no_answer_times_out(self):
        g = self.guard()
        self.run_until(g, 0, 140)
        self.run_until(g, 142, 300)
        self.assertIn("err=timeout", self.box.logged("stop-session-failed")[0])

    def test_it_waits_for_a_minute_of_clamp(self):
        g = self.guard()
        self.run_until(g, 0, 70)    # clamped at 20, so 50 s of clamp
        self.assertEqual(self.box.units_started, [])

    def test_one_stop_per_cooldown(self):
        g = self.guard(SESSION_COOLDOWN=600)
        self.run_until(g, 0, 140)
        self.box.session_result("wizard", {"id": self.request()["id"], "ok": True,
                                           "title": "t", "link": "l"})
        self.run_until(g, 142, 290)
        self.assertEqual(len(self.box.units_started), 1)

    def test_no_thread_with_half_the_reads_stops_nothing(self):
        self.rates = {1102: 2 * MB, 1201: 2 * MB}
        g = self.guard()
        self.run_until(g, 0, 140)
        self.assertEqual(self.box.units_started, [])
        self.assertTrue(self.box.logged("no-session"))

    def test_a_small_reader_is_spared_even_alone(self):
        self.box.disk_bytes_rate = MB // 2
        self.rates = {1102: MB // 4}
        g = self.guard()
        self.run_until(g, 0, 140)
        self.assertEqual(self.box.units_started, [])

    def test_work_outside_t3_is_never_stopped(self):
        self.rates = {1301: 5 * MB}
        self.box.proc_add(1301, ["node", "build"], BASH_SCOPE, start=9,
                          environ={"T3CODE_THREAD_ID": "thread-x"})
        g = self.guard()
        self.run_until(g, 0, 140)
        self.assertEqual(self.box.units_started, [])

    def test_dry_run_decides_and_changes_nothing(self):
        g = self.guard(DRY_RUN=1)
        self.run_until(g, 0, 140)
        self.assertEqual(self.box.units_started, [])
        self.assertTrue(self.box.logged("would-stop-session"))
        self.assertFalse(os.path.exists(os.path.join(self.box.state, "stop-wizard.json")))

    def test_switched_off_it_does_nothing(self):
        g = self.guard(SESSION_STOP=0)
        self.run_until(g, 0, 140)
        self.assertEqual(self.box.units_started, [])
        self.assertFalse(self.box.logged("no-session"))


if __name__ == "__main__":
    unittest.main(verbosity=1)
