"""`resilience-drill-ctl.sh run-all`: the router reboots only after a clean run.

run-all runs unattended on the break-glass VM and goes on to reboot the
router once the main drill is over. What must never regress is the gate:
the reboot goes ahead only when this run's own drill log ends with
`finished rc=0`. A refused start leaves the previous run's log on the router,
which may well end with `finished rc=0`.

A stand-in `ssh` plays the router: it answers the ctl script's commands from
a drill log the test writes, and records every command.
"""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

CTL = Path(__file__).resolve().parent / "resilience-drill-ctl.sh"

SSH_STUB = r"""#!/bin/bash
while [ "${1#-}" != "$1" ]; do shift 2; done
shift  # the host
cmd="$*"
echo "$cmd" >>"$T/calls"
case "$cmd" in
*"cat > /tmp/sofia-drill.sh.new"*) cat >/dev/null ;;
*"start --dry-run"*) echo "health now: ok"; exit "$(cat "$T/precheck_rc")" ;;
*"start --case router-reboot"*) echo reboot >"$T/rebooted"; echo started ;;
*"sofia-drill.sh start"*)
	[ -e "$T/start_fails" ] && { echo "refused: drill 1 is running" >&2; exit 1; }
	cp "$T/new.log" "$T/router.log"; echo started ;;
*"grep -E ' - (finished"*) grep -E ' - (finished|abort|deadman) ' "$T/router.log" | tail -n 1 ;;
*"[ -d /tmp/sofia-drill.lock ]"*) exit 1 ;;
*"cat /tmp/sofia-drill/drill.log"*) cat "$T/router.log" ;;
*"router-reboot apply"*) echo "$(date +%s) x router-reboot apply" ;;
true)
	# Down once after the reboot, then back.
	if [ -e "$T/rebooted" ] && [ ! -e "$T/was_down" ]; then touch "$T/was_down"; exit 255; fi ;;
*) echo ok ;;
esac
"""


def run_all(
    tmp: Path, previous_log: str, new_log: str, precheck_rc: int = 0, start_fails: bool = False
) -> tuple[int, str, str]:
    bin_dir = tmp / "bin"
    bin_dir.mkdir()
    ssh = bin_dir / "ssh"
    ssh.write_text(SSH_STUB)
    ssh.chmod(0o755)
    (tmp / "calls").touch()
    (tmp / "router.log").write_text(previous_log)
    (tmp / "new.log").write_text(new_log)
    (tmp / "precheck_rc").write_text(str(precheck_rc))
    if start_fails:
        (tmp / "start_fails").touch()
    env = {
        **os.environ,
        "PATH": f"{bin_dir}:{os.environ['PATH']}",
        "T": str(tmp),
        "DRILL_HOST": "breakglass",
        "STATE": str(tmp / "state"),
        "BG_DIR": str(tmp / "bg"),
        "PROBE_SECS": "2",
        "POLL": "0",
        "PROBE_LEAD": "0",
        "BOOT_SETTLE": "0",
        "BOOT_RETRY": "0",
        "REBOOT_WAIT": "20",
    }
    p = subprocess.run(
        ["bash", str(CTL), "run-all", "--with-reboot"], env=env, capture_output=True, text=True, timeout=120
    )
    runs = (tmp / "state" / "runs.log").read_text()
    return p.returncode, (tmp / "calls").read_text(), runs


CLEAN = "1 t - start cases=a1-cut\n2 t a1-cut apply\n3 t a1-cut verify result=ok secs=1\n4 t - finished rc=0\n"
FAILED = "1 t - start cases=a1-cut\n2 t a1-cut apply\n3 t a1-cut verify result=fail\n4 t - finished rc=1\n"


def test_clean_run_goes_on_to_reboot(tmp_path: Path) -> None:
    rc, calls, runs = run_all(tmp_path, previous_log="", new_log=CLEAN, precheck_rc=0)
    assert "start --case router-reboot --with-reboot" in calls
    assert (tmp_path / "rebooted").exists()
    assert " reboot=" in runs and " reboot=skipped" not in runs


def test_failed_revert_stops_before_reboot(tmp_path: Path) -> None:
    rc, calls, runs = run_all(tmp_path, previous_log="", new_log=FAILED, precheck_rc=0)
    assert rc == 1
    assert "router-reboot" not in calls
    assert "rc=1" in runs and "reboot=skipped" in runs


def test_refused_precheck_starts_nothing(tmp_path: Path) -> None:
    rc, calls, runs = run_all(tmp_path, previous_log=CLEAN, new_log=CLEAN, precheck_rc=1)
    assert rc == 1
    assert "router-reboot" not in calls
    assert "refused-before-start" in runs


def test_refused_start_does_not_trust_the_previous_log(tmp_path: Path) -> None:
    # The precheck passed, then another drill took the router's lock.
    rc, calls, runs = run_all(tmp_path, previous_log=CLEAN, new_log=CLEAN, start_fails=True)
    assert rc == 1
    assert "router-reboot" not in calls
    assert "reboot=skipped" in runs
