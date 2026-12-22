"""The Sofia Flint's stall watchdog: `scripts/sofia-flint/sofia-stall-watchdog.sh`.

On 2026-12-22 a CPU of the Flint hung for 21 minutes in GL's closed kernel
module gl_sdk4_tertf. Every flow the router handled on that CPU died, about
30% of new connections from the house and the cluster. The kernel reported the
stall every 3 minutes until a reboot cleared it. The watchdog reboots the
router once two reports fall within its window, that is a stall of about 4
minutes or more, and never within MIN_UPTIME seconds of boot.

The tests run the real script under dash with stand-ins for `dmesg`,
`logread`, `logger`, `reboot` and `sleep`; their calls are recorded.
"""

from __future__ import annotations

import shutil
import stat
import subprocess
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent / "sofia-stall-watchdog.sh"
DASH = shutil.which("dash")


def stall(t: float) -> str:
    return f"[{t:.6f}] rcu: INFO: rcu_sched self-detected stall on CPU"


# The second and later reports of the 2026-12-22 stall, 180 s apart.
REPORTS = [stall(584182.022182), stall(584362.032869)]
WIFI = "[584300.000001] 7990@NOTICE.MLME,BN0,MacTableDeleteEntry() 1604: wcid 1 ====="
UP = 584400


def run(
    tmp_path: Path,
    dmesg: list[str],
    logread: list[str] | None = None,
    uptime: float = UP,
) -> list[str]:
    assert DASH is not None
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    log = tmp_path / "log"
    log.touch()
    (tmp_path / "dmesg").write_text("".join(f"{line}\n" for line in dmesg))
    # logread prints syslog lines: a date and facility before the kernel text.
    syslog = "".join(f"Tue Dec 22 11:01:38 2026 kern.err kernel: {line}\n" for line in logread or [])
    (tmp_path / "logread").write_text(syslog)
    stubs = {
        "dmesg": f'cat "{tmp_path}/dmesg"\n',
        # The script filters with -e; the stand-in returns every line.
        "logread": f'cat "{tmp_path}/logread"\n',
        "logger": 'echo "logger $*" >>"$LOG"\n',
        "reboot": 'echo "reboot $*" >>"$LOG"\n',
        "sleep": "exit 0\n",
    }
    for name, body in stubs.items():
        path = bin_dir / name
        path.write_text("#!" + str(DASH) + "\n" + body)
        path.chmod(path.stat().st_mode | stat.S_IXUSR)
    (tmp_path / "uptime").write_text(f"{uptime:.2f} 4581.25\n")
    sysrq = tmp_path / "sysrq"
    env = {
        "PATH": f"{bin_dir}:/usr/bin:/bin",
        "LOG": str(log),
        "UPTIME": str(tmp_path / "uptime"),
        "SYSRQ_ENABLE": str(sysrq / "enable"),
        "SYSRQ_TRIGGER": str(sysrq / "trigger"),
        "LOCK": str(tmp_path / "lock"),
    }
    sysrq.mkdir()
    subprocess.run([DASH, str(SCRIPT)], env=env, check=True, capture_output=True, text=True, timeout=20)
    calls = log.read_text().splitlines()
    if (sysrq / "trigger").exists():
        calls.append("sysrq " + (sysrq / "trigger").read_text().strip())
    return calls


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_stall_reported_twice_reboots(tmp_path: Path) -> None:
    calls = run(tmp_path, REPORTS + [WIFI])
    assert calls[0].startswith("logger -t sofia-stall-watchdog stall reboot: ")
    assert "reboot " in calls


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_reboot_that_hangs_falls_back_to_sysrq(tmp_path: Path) -> None:
    # The stand-in reboot returns, as if procd never got the router down.
    assert run(tmp_path, REPORTS)[-1] == "sysrq b"


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_single_report_waits(tmp_path: Path) -> None:
    assert run(tmp_path, REPORTS[1:]) == []


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_reports_from_an_ended_stall_are_ignored(tmp_path: Path) -> None:
    assert run(tmp_path, REPORTS, uptime=UP + 3600) == []


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_reports_only_in_logread_count(tmp_path: Path) -> None:
    # The Wi-Fi driver can push the reports out of the kernel ring buffer.
    assert "reboot " in run(tmp_path, [WIFI], logread=REPORTS)


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_report_in_both_logs_counts_once(tmp_path: Path) -> None:
    assert run(tmp_path, REPORTS[1:], logread=REPORTS[1:]) == []


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_no_reboot_soon_after_boot(tmp_path: Path) -> None:
    reports = [stall(100.5), stall(280.5)]
    calls = run(tmp_path, reports, uptime=300)
    assert calls == ["logger -t sofia-stall-watchdog stall reboot held back: 2 stall reports in 420s, but uptime 300s is under 600s"]


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_healthy_router_does_nothing(tmp_path: Path) -> None:
    assert run(tmp_path, [WIFI]) == []
