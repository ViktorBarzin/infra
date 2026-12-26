"""The Sofia router resilience drill: `scripts/sofia-flint/resilience-drill.sh`.

The drill breaks the home router on purpose, so what must never regress is
that it puts things back: the drill's own revert, the per-case timer when the
drill dies, the refusal to start on an unhealthy router or beside another
drill, and the window around CI's hourly provision run.

The tests run the real script under dash with stand-ins for GL's kmwan
helpers, iptables, ip, uci, ubus, dig, conntrack and start-stop-daemon. A
file holds kmwan's view of the lines; another holds the iptables rules.
"""

from __future__ import annotations

import os
import shutil
import signal
import stat
import subprocess
import time
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent / "resilience-drill.sh"
DASH = shutil.which("dash")

pytestmark = pytest.mark.skipif(DASH is None, reason="needs dash")


class Router:
    def __init__(self, tmp: Path) -> None:
        assert DASH is not None
        self.tmp = tmp
        self.log = tmp / "calls"
        self.log.touch()
        self.rules = tmp / "rules"
        self.rules.touch()
        self.kmwan = tmp / "kmwan"
        self.kmwan.write_text("secondwan:online\nwan:online\n")
        self.d = tmp / "drill"
        self.lock = tmp / "drill.lock"
        self.provlock = tmp / "provision.lock"
        lib = tmp / "kmwan.sh"
        lib.write_text(
            f'force_dead() {{ echo "force_dead $1" >>"{self.log}"; sed -i "s/^$1:.*/$1:offline/" "{self.kmwan}"; }}\n'
            f'restore_detect() {{ echo "restore_detect $1" >>"{self.log}"; sed -i "s/^$1:.*/$1:online/" "{self.kmwan}"; }}\n'
        )
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        stubs = {
            # Rules are lines "<chain> <spec>"; enough of iptables for the drill.
            "iptables": f"""R="{self.rules}"
[ "$1" = -w ] && shift 2
[ "$1" = -t ] && exit 0
op=$1 chain=$2; shift 2; spec="$*"
case "$op" in
-N) grep -qx "chain $chain" "$R" && exit 1; echo "chain $chain" >>"$R" ;;
-X) grep -qx "chain $chain" "$R" || exit 1; sed -i "/^chain $chain\\$/d" "$R" ;;
-F) grep -qx "chain $chain" "$R" || exit 1; sed -i "/^$chain -/d" "$R" ;;
-A) echo "$chain $spec" >>"$R" ;;
-I) shift; echo "$chain $*" >>"$R" ;;
-C) grep -qx "$chain $spec" "$R" ;;
-D) n=$(grep -nx "$chain $spec" "$R" | head -n 1 | cut -d: -f1); [ -n "$n" ] || exit 1; sed -i "${{n}}d" "$R" ;;
-S) grep "^$chain -" "$R" ;;
esac
""",
            "iptables-save": f'cat "{self.rules}"\n',
            "ip": f'grep -q "^wan:online" "{self.kmwan}" && echo "default via 176.12.16.1 dev eth2 metric 10" || echo "default via 172.31.255.6 dev eth1.40 metric 15"\n',
            "uci": "echo 1\n",
            "ubus": 'echo "ubus $*" >>"$CALLS"\n',
            "jsonfilter": "cat >/dev/null; echo true\n",
            "dig": "echo 127.0.0.1\n",
            "logger": "exit 0\n",
            "conntrack": 'echo "conntrack $*" >>"$CALLS"\n',
            "reboot": 'echo reboot >>"$CALLS"\n',
            # -p FILE ... -- ARGS: run ARGS under dash in the background.
            "start-stop-daemon": f"""while [ "$1" != -- ]; do [ "$1" = -p ] && pf=$2; shift; done; shift
"{DASH}" "$@" </dev/null >/dev/null 2>&1 &
echo $! >"$pf"
""",
        }
        for name, body in stubs.items():
            path = bin_dir / name
            path.write_text("#!" + str(DASH) + "\n" + body)
            path.chmod(path.stat().st_mode | stat.S_IXUSR)
        self.env = {
            "PATH": f"{bin_dir}:/usr/bin:/bin",
            "CALLS": str(self.log),
            "DRILL_DIR": str(self.d),
            "DRILL_LOCK": str(self.lock),
            "PROVLOCK": str(self.provlock),
            "AGH_MARK": str(tmp / "agh-failover"),
            "KMWAN": str(self.kmwan),
            "KMWAN_LIB": str(lib),
            # No quiet window, short cases.
            "QUIET_FROM": "99999",
            "QUIET_TO": "99999",
            "BASELINE": "0",
            "SETTLE": "0",
            "RECOVER_WAIT": "4",
            "A1_SECS": "3",
            "HL_SECS": "4",
            "GRACE": "1",
            "QUIET": "1",
        }

    def run(self, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [str(DASH), str(SCRIPT), *args],
            env={**self.env, **(env or {})},
            capture_output=True,
            text=True,
            timeout=60,
        )

    def drill_log(self) -> str:
        p = self.d / "drill.log"
        return p.read_text() if p.exists() else ""

    def wait_for(self, text: str, secs: float = 30) -> None:
        end = time.time() + secs
        while time.time() < end:
            if text in self.drill_log():
                return
            time.sleep(0.2)
        raise AssertionError(f"{text!r} never logged:\n{self.drill_log()}")


@pytest.fixture
def router(tmp_path: Path) -> Router:
    return Router(tmp_path)


@pytest.mark.parametrize(
    ("minute", "length", "wait"),
    [
        (10, 60, 0),  # :10-:11, clear
        (10, 180, 1020),  # :10-:13 touches :12, wait to :27
        (20, 60, 420),  # inside the window
        (30, 600, 0),  # :30-:40
        (50, 1800, 2220),  # :50-:20 next hour, wait to :27 next hour
    ],
)
def test_quiet_window_around_ci_provision(router: Router, minute: int, length: int, wait: int) -> None:
    t = 3600 * 500_000 + minute * 60
    out = router.run("quiet-wait", str(t), str(length), env={"QUIET_FROM": "720", "QUIET_TO": "1560"})
    assert out.stdout.strip() == str(wait)


def test_revert_and_verify_are_no_ops_on_a_healthy_router(router: Router) -> None:
    assert router.run("revert-all").returncode == 0
    assert router.log.read_text() == ""
    assert router.rules.read_text() == ""
    out = router.run("verify")
    assert out.stdout.strip() == "ok", out.stdout


def test_a1_cut_fails_over_reverts_and_verifies(router: Router) -> None:
    out = router.run("start", "--case", "a1-cut")
    assert out.returncode == 0, out.stderr
    router.wait_for(" - finished rc=0")
    calls = router.log.read_text()
    assert calls.index("force_dead wan") < calls.index("restore_detect wan")
    log = router.drill_log()
    assert "a1-cut failover secs=" in log
    assert "a1-cut recovered secs=" in log
    assert "a1-cut verify result=ok" in log
    assert router.kmwan.read_text() == "secondwan:online\nwan:online\n"
    assert not router.lock.exists()
    assert not router.provlock.exists()


def test_timer_reverts_homelab_rules_when_the_drill_dies(router: Router) -> None:
    assert router.run("start", "--case", "homelab-gone").returncode == 0
    router.wait_for("homelab-gone apply")
    assert "FORWARD -j sofia_drill_hl" in router.rules.read_text()
    os.kill(int((router.d / "run.pid").read_text()), signal.SIGKILL)
    router.wait_for("homelab-gone verify result=ok", secs=20)
    assert "homelab-gone timer-fired" in router.drill_log()
    assert router.rules.read_text() == ""


def test_rules_come_back_after_a_firewall_reload(router: Router) -> None:
    assert router.run("start", "--case", "homelab-gone").returncode == 0
    router.wait_for("homelab-gone apply")
    time.sleep(0.5)
    router.rules.write_text("")  # what fw3 reload does to rules it does not own
    router.wait_for("homelab-gone reasserted")
    router.wait_for(" - finished rc=0")
    assert router.rules.read_text() == ""


def test_refuses_beside_a_running_drill(router: Router) -> None:
    sleeper = subprocess.Popen(["sleep", "30"])
    try:
        router.lock.mkdir()
        (router.lock / "pid").write_text(str(sleeper.pid))
        out = router.run("start", "--dry-run")
        assert out.returncode != 0
        assert "refused" in out.stderr
    finally:
        sleeper.kill()


def test_refuses_when_a1_is_already_down(router: Router) -> None:
    router.kmwan.write_text("secondwan:online\nwan:offline\n")
    out = router.run("start", "--case", "a1-cut")
    assert out.returncode != 0
    assert "kmwan-wan-not-online" in out.stderr
    assert "force_dead" not in router.log.read_text()


def test_dry_run_changes_nothing(router: Router) -> None:
    out = router.run("start", "--dry-run")
    assert out.returncode == 0, out.stderr
    assert "force_dead" in out.stdout and "restore_detect" in out.stdout
    calls = router.log.read_text()
    for change in ("force_dead", "restore_detect", "set_config", "conntrack", "reboot"):
        assert change not in calls
    assert router.rules.read_text() == ""
    assert not router.lock.exists()
