#!/usr/bin/env python3
"""Tests for devpg-reaper, which removes a devpg database once the agent
conversations that used it have ended.

Run by hand, with no dependencies and no Docker daemon:

    python3 playbooks/files/devvm/devpg-reaper-test.py

A fake docker lists containers and records every call. Fake cgroup and
/run/user trees stand in for the live ones. What matters is what the reaper
refuses to remove: a database with a live owner, one a person started from a
pane (no owners file), and one whose owners file names nothing usable.
"""
import os
import subprocess
import sys
import tempfile

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "devpg-reaper")
UID = os.getuid()
USER = subprocess.run(["id", "-un"], capture_output=True, text=True).stdout.strip()
CONV = "/user.slice/user-%d.slice/user@%d.service/app.slice" % (UID, UID)

FAKE_DOCKER = """#!/bin/sh
echo "$*" >> "$FAKE_LOG"
case "$1" in
  ps) cat "$FAKE_PS" ;;
esac
"""


class Box:
    def __init__(self):
        self.dir = tempfile.mkdtemp()
        self.cg = os.path.join(self.dir, "cgroup")
        self.run = os.path.join(self.dir, "run-user")
        self.log = os.path.join(self.dir, "log")
        self.ps = os.path.join(self.dir, "ps")
        self.docker = os.path.join(self.dir, "docker")
        with open(self.docker, "w") as f:
            f.write(FAKE_DOCKER)
        os.chmod(self.docker, 0o755)
        open(self.ps, "w").close()

    def container(self, name, owner=USER):
        with open(self.ps, "a") as f:
            f.write("%s\t%s\n" % (name, owner))

    def owners(self, name, *scopes):
        d = os.path.join(self.run, str(UID), "devpg")
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, name + ".owners"), "w") as f:
            f.write("".join(s + "\n" for s in scopes))

    def alive(self, scope):
        os.makedirs(self.cg + scope, exist_ok=True)

    def reap(self):
        open(self.log, "w").close()
        env = dict(os.environ, DEVPG_REAPER_DOCKER=self.docker, FAKE_LOG=self.log,
                   FAKE_PS=self.ps, DEVPG_REAPER_CGROUP_ROOT=self.cg,
                   DEVPG_REAPER_RUN_ROOT=self.run)
        p = subprocess.run([sys.executable, SCRIPT], env=env, capture_output=True, text=True)
        assert p.returncode == 0, p.stderr
        return [l for l in open(self.log).read().splitlines() if l.startswith("rm ")]


failed = 0


def check(name, got, want):
    global failed
    if got == want:
        print("  ok   " + name)
    else:
        failed += 1
        print("  FAIL %s\n     got %r, want %r" % (name, got, want))


a = CONV + "/claude-aaaa.scope"
b = CONV + "/pi-bbbb.scope"

box = Box()
box.container("devpg-%s-gone" % USER)
box.owners("devpg-%s-gone" % USER, a)
check("every owner ended: removed", box.reap(), ["rm -f -v devpg-%s-gone" % USER])

box = Box()
box.container("devpg-%s-live" % USER)
box.owners("devpg-%s-live" % USER, a, b)
box.alive(b)
check("one owner still running: kept", box.reap(), [])

box = Box()
box.container("devpg-%s-pane" % USER)
check("no owners file (started from a pane): kept", box.reap(), [])

box = Box()
box.container("devpg-%s-junk" % USER)
box.owners("devpg-%s-junk" % USER, "relative/path", "/x/../y", "")
check("owners file names nothing usable: kept", box.reap(), [])

box = Box()
box.container("devpg-%s-other" % USER, owner="no-such-user-xyz")
check("owner label is not an account: kept", box.reap(), [])

box = Box()
box.container("devpg-%s-a" % USER)
box.owners("devpg-%s-a" % USER, a)
box.container("devpg-%s-b" % USER)
box.owners("devpg-%s-b" % USER, b)
box.alive(b)
check("only the orphan of two is removed", box.reap(), ["rm -f -v devpg-%s-a" % USER])

print("\n%s" % ("all passed" if not failed else "%d failed" % failed))
sys.exit(1 if failed else 0)
