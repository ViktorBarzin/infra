#!/usr/bin/env python3
"""Tests for idle-container-reaper, which stops a container that has been idle
for 12 hours in a row.

Run by hand, with no dependencies and no Docker daemon:

    python3 playbooks/files/devvm/idle-container-reaper-test.py

A fake docker lists containers and records every call. A fake cgroup tree
gives each container's CPU use, a fake /proc its TCP table, and the state
directory is seeded with what an earlier run would have written.
"""
import json
import os
import subprocess
import sys
import tempfile
import time

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "idle-container-reaper")

FAKE_DOCKER = """#!/bin/sh
echo "$*" >> "$FAKE_LOG"
case "$1" in
  ps) cut -f1 "$FAKE_INSPECT" ;;
  inspect) cat "$FAKE_INSPECT" ;;
esac
"""

TCP_HEADER = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"
LISTEN = "   0: 00000000:1538 00000000:0000 0A 00000000:00000000 00:00000000 00000000   999        0 1 1 0 100 0 0 10 0\n"
ESTABLISHED = "   1: 0100007F:1538 0100007F:D2F0 01 00000000:00000000 00:00000000 00000000   999        0 2 1 0 20 4 30 10 -1\n"

HOUR = 3600
SEC = 1000000  # usage_usec per second


def iso(t):
    return time.strftime("%Y-%m-%dT%H:%M:%S.123456789Z", time.gmtime(t))


class Box:
    def __init__(self):
        self.dir = tempfile.mkdtemp()
        self.cg = os.path.join(self.dir, "cgroup")
        self.proc = os.path.join(self.dir, "proc")
        self.state = os.path.join(self.dir, "state")
        self.log = os.path.join(self.dir, "log")
        self.inspect = os.path.join(self.dir, "inspect")
        self.docker = os.path.join(self.dir, "docker")
        os.makedirs(self.state)
        with open(self.docker, "w") as f:
            f.write(FAKE_DOCKER)
        os.chmod(self.docker, 0o755)
        open(self.inspect, "w").close()
        self.pid = 1000

    def container(self, cid, name, age_h=48, usage_s=100, keep="", conn=False):
        """A running container; returns its StartedAt."""
        self.pid += 1
        started = iso(time.time() - age_h * HOUR)
        with open(self.inspect, "a") as f:
            f.write("%s\t/%s\timg:%s\t%d\t%s\t%s\n" % (cid, name, name, self.pid, started, keep))
        scope = os.path.join(self.cg, "docker.slice", "docker-%s.scope" % cid)
        os.makedirs(scope)
        with open(os.path.join(scope, "cpu.stat"), "w") as f:
            f.write("usage_usec %d\nuser_usec 1\nsystem_usec 1\n" % (usage_s * SEC))
        net = os.path.join(self.proc, str(self.pid), "net")
        os.makedirs(net)
        with open(os.path.join(net, "tcp"), "w") as f:
            f.write(TCP_HEADER + LISTEN)
        with open(os.path.join(net, "tcp6"), "w") as f:
            f.write(TCP_HEADER + (ESTABLISHED if conn else ""))
        return started

    def seen(self, cid, started, usage_s, idle_hours, ago_s=HOUR):
        """State as the run ago_s seconds earlier left it."""
        with open(os.path.join(self.state, cid), "w") as f:
            json.dump({"started": started, "usage_usec": usage_s * SEC,
                       "sampled": time.time() - ago_s, "idle_hours": idle_hours}, f)

    def idle_hours(self, cid):
        try:
            with open(os.path.join(self.state, cid)) as f:
                return json.load(f)["idle_hours"]
        except FileNotFoundError:
            return None

    def reap(self):
        open(self.log, "w").close()
        env = dict(os.environ, IDLE_REAPER_DOCKER=self.docker, FAKE_LOG=self.log,
                   FAKE_INSPECT=self.inspect, IDLE_REAPER_CGROUP_ROOT=self.cg,
                   IDLE_REAPER_PROC_ROOT=self.proc, IDLE_REAPER_STATE_DIR=self.state)
        p = subprocess.run([sys.executable, SCRIPT], env=env, capture_output=True, text=True)
        assert p.returncode == 0, p.stdout + p.stderr
        self.out = p.stdout
        return [l for l in open(self.log).read().splitlines() if l.startswith("stop")]


failed = 0


def check(name, got, want):
    global failed
    if got == want:
        print("  ok   " + name)
    else:
        failed += 1
        print("  FAIL %s\n     got %r, want %r" % (name, got, want))


box = Box()
s = box.container("aaa", "pg-busy", usage_s=100, conn=True)
box.seen("aaa", s, usage_s=100, idle_hours=11)
check("an established connection makes it active: kept", box.reap(), [])
check("  and its idle count starts again", box.idle_hours("aaa"), 0)

box = Box()
s = box.container("bbb", "builder", usage_s=160)
box.seen("bbb", s, usage_s=100, idle_hours=11)
check("60 s of CPU in the hour makes it active: kept", box.reap(), [])
check("  and its idle count starts again", box.idle_hours("bbb"), 0)

box = Box()
s = box.container("ccc", "pg-idle", usage_s=120)
box.seen("ccc", s, usage_s=100, idle_hours=10)
check("idle for 11 hours (20 s CPU, no connection): kept", box.reap(), [])
check("  with 11 idle hours counted", box.idle_hours("ccc"), 11)

box = Box()
s = box.container("ddd", "pg-idle", usage_s=120)
box.seen("ddd", s, usage_s=100, idle_hours=11)
check("idle for 12 hours: stopped", box.reap(), ["stop ddd"])
check("  and the log names it, its image and the hours",
      "pg-idle (img:pg-idle): idle for 12 h" in box.out, True)

box = Box()
s = box.container("eee", "precious", keep="true")
box.seen("eee", s, usage_s=100, idle_hours=11)
check("label devvm.keep=true: kept", box.reap(), [])

box = Box()
s = box.container("fff", "fresh", age_h=2)
box.seen("fff", s, usage_s=100, idle_hours=11)
check("started 2 hours ago: kept", box.reap(), [])

box = Box()
box.seen("ggg", iso(time.time() - 48 * HOUR), usage_s=100, idle_hours=5)
box.reap()
check("state of a container that is gone: forgotten", box.idle_hours("ggg"), None)

box = Box()
box.container("hhh", "new-to-us")
check("first sighting: nothing stopped", box.reap(), [])
check("  and a first sample is kept", box.idle_hours("hhh"), 0)

box = Box()
s = box.container("iii", "pg-idle", usage_s=100)
box.seen("iii", s, usage_s=100, idle_hours=11, ago_s=600)
check("a run 10 minutes after the last does not count an hour", box.reap(), [])
check("  and leaves the count alone", box.idle_hours("iii"), 11)

box = Box()
s = box.container("jjj", "restarted", usage_s=100)
box.seen("jjj", iso(time.time() - 72 * HOUR), usage_s=100, idle_hours=11)
check("a container restarted since the last run starts counting again", box.reap(), [])
check("  from zero", box.idle_hours("jjj"), 0)

print("\n%s" % ("all passed" if not failed else "%d failed" % failed))
sys.exit(1 if failed else 0)
