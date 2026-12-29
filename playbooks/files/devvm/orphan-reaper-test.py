#!/usr/bin/env python3
"""Tests for orphan-reaper, which stops a leftover dev server in a deleted
checkout and an orphaned Terraform provider.

Run by hand, with no dependencies:

    python3 playbooks/files/devvm/orphan-reaper-test.py

Each case builds a fake /proc and hands the reaper a fake kill that records
signals. What matters most is what it leaves alone.
"""
import importlib.machinery
import importlib.util
import os
import signal
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
loader = importlib.machinery.SourceFileLoader("orphan_reaper", os.path.join(HERE, "orphan-reaper"))
spec = importlib.util.spec_from_loader("orphan_reaper", loader)
reaper = importlib.util.module_from_spec(spec)
loader.exec_module(reaper)

TCK = os.sysconf("SC_CLK_TCK")
UPTIME = 100000.0
UID = os.getuid()
TCP_HEADER = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"


def sock(state, inode):
    return ("   0: 00000000:0BB8 00000000:0000 %s 00000000:00000000 00:00000000 "
            "00000000  1000        0 %d 1 0 100 0 0 10 0\n" % (state, inode))


class Proc:
    def __init__(self):
        self.root = tempfile.mkdtemp()
        with open(os.path.join(self.root, "uptime"), "w") as f:
            f.write("%.2f 1.00\n" % UPTIME)
        self.signals = []
        self.ignores_term = set()

    def add(self, pid, argv, cwd, age_s=7200, ppid=4000, comm=None, listen=(), established=()):
        d = os.path.join(self.root, str(pid))
        os.makedirs(os.path.join(d, "fd"))
        os.makedirs(os.path.join(d, "net"))
        comm = comm or os.path.basename(argv[0])[:15]
        start = int((UPTIME - age_s) * TCK)
        with open(os.path.join(d, "stat"), "w") as f:
            f.write("%d (%s) S %d 1 1 0 -1 4194560 0 0 0 0 0 0 0 0 20 0 1 0 %d 1 1\n"
                    % (pid, comm, ppid, start))
        with open(os.path.join(d, "status"), "w") as f:
            f.write("Name:\t%s\nPPid:\t%d\nUid:\t%d\t%d\t%d\t%d\n" % (comm, ppid, UID, UID, UID, UID))
        with open(os.path.join(d, "cmdline"), "w") as f:
            f.write("\0".join(argv) + "\0")
        os.symlink(cwd, os.path.join(d, "cwd"))
        inodes = list(listen) + list(established)
        for i, inode in enumerate(inodes):
            os.symlink("socket:[%d]" % inode, os.path.join(d, "fd", str(10 + i)))
        os.symlink("/dev/null", os.path.join(d, "fd", "0"))
        with open(os.path.join(d, "net", "tcp"), "w") as f:
            f.write(TCP_HEADER + "".join(sock("0A", i) for i in listen)
                    + "".join(sock("01", i) for i in established))
        with open(os.path.join(d, "net", "tcp6"), "w") as f:
            f.write(TCP_HEADER)

    def kill(self, pid, sig):
        self.signals.append((pid, sig))
        if sig == signal.SIGKILL or pid not in self.ignores_term:
            import shutil
            shutil.rmtree(os.path.join(self.root, str(pid)))

    def reap(self, min_age=3600):
        self.signals = []
        lines = []
        reaper.run(self.root, min_age, kill=self.kill, sleep=lambda s: None, log=lines.append)
        self.log = "\n".join(lines)
        return self.signals


failed = 0


def check(name, got, want):
    global failed
    if got == want:
        print("  ok   " + name)
    else:
        failed += 1
        print("  FAIL %s\n     got %r, want %r" % (name, got, want))


TERM, KILL = signal.SIGTERM, signal.SIGKILL
GONE = "/home/wizard/code/wealth/.worktrees/shared-ui (deleted)"
BUN = ["bun", ".output/server/index.mjs"]
PROVIDER = ["/home/wizard/.terraform.d/plugins/terraform-provider-vault_v4.4.0_x5"]

p = Proc()
p.add(200, BUN, GONE, listen=[5001])
check("dev server listening in a deleted checkout: SIGTERM", p.reap(), [(200, TERM)])
check("  the log names user, pid, age, cwd and command",
      all(s in p.log for s in ("pid 200", "2.0 h", GONE, "bun .output/server/index.mjs")), True)

p = Proc()
p.add(201, BUN, GONE, listen=[5001])
p.ignores_term.add(201)
check("one that ignores SIGTERM gets SIGKILL", p.reap(), [(201, TERM), (201, KILL)])

p = Proc()
p.add(202, BUN, GONE, age_s=1800, listen=[5001])
check("started 30 minutes ago: kept", p.reap(), [])

p = Proc()
p.add(203, BUN, GONE, established=[5002])
check("deleted cwd but no listening socket: kept", p.reap(), [])

p = Proc()
p.add(204, BUN, "/tmp/build (deleted)", listen=[5001])
check("deleted cwd outside /home/*/code: kept", p.reap(), [])

p = Proc()
p.add(205, BUN, "/home/wizard/code/wealth", listen=[5001])
check("listener in a checkout that still exists: kept", p.reap(), [])

p = Proc()
p.add(206, BUN, "/home/wizard/code (deleted)", listen=[5001])
check("cwd was ~/code itself, not a checkout under it: kept", p.reap(), [])

p = Proc()
p.add(300, PROVIDER, "/home/wizard/code/infra/stacks/vault", ppid=1)
check("Terraform provider whose parent is pid 1: SIGTERM", p.reap(), [(300, TERM)])

p = Proc()
p.add(1500, ["/usr/lib/systemd/systemd", "--user"], "/", comm="systemd", ppid=1)
p.add(301, PROVIDER, "/home/wizard/code/infra/stacks/vault", ppid=1500)
check("Terraform provider whose parent is systemd --user: SIGTERM", p.reap(), [(301, TERM)])

p = Proc()
p.add(1600, ["tofu", "apply"], "/home/wizard/code/infra/stacks/vault", ppid=1)
p.add(302, PROVIDER, "/home/wizard/code/infra/stacks/vault", ppid=1600)
check("Terraform provider whose tofu still runs: kept, and tofu too", p.reap(), [])

p = Proc()
p.add(303, PROVIDER, "/home/wizard/code/infra/stacks/vault", ppid=1, age_s=600)
check("orphaned provider 10 minutes old: kept", p.reap(), [])

p = Proc()
p.add(1, ["/sbin/init"], "/", ppid=0, comm="systemd")
p.add(1700, ["/usr/lib/systemd/systemd", "--user"], "/", comm="systemd", ppid=1)
p.add(304, ["python3", "-m", "http.server"], "/home/wizard/code/x", ppid=1)
check("pid 1, the user manager and a plain orphan: kept", p.reap(), [])

print("\n%s" % ("all passed" if not failed else "%d failed" % failed))
sys.exit(1 if failed else 0)
