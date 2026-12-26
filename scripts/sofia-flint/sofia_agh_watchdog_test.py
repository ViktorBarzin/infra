"""The Sofia Flint's AdGuard Home watchdog: `scripts/sofia-flint/sofia-agh-watchdog.sh`.

AdGuard Home (AGH) answers the household behind GL's port 53 redirect. When it
stops answering, the watchdog turns it off through GL (so the redirect goes and
dnsmasq answers with public upstreams), and turns it on again once a copy
started by hand answers.

The tests run the real script's `step` under dash with stand-ins for `dig`,
`uci`, `ubus`, `logger` and the AdGuardHome binary. A file holds whether AGH
answers; another holds GL's uci state, which the `ubus` stand-in flips the way
GL's set_config does.
"""

from __future__ import annotations

import shutil
import stat
import subprocess
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent / "sofia-agh-watchdog.sh"
DASH = shutil.which("dash")


class Router:
    def __init__(self, tmp_path: Path) -> None:
        assert DASH is not None
        self.tmp = tmp_path
        self.log = tmp_path / "log"
        self.log.touch()
        self.answers = tmp_path / "answers"
        self.enabled = tmp_path / "enabled"
        self.mark = tmp_path / "failover"
        self.now = 1_000_000
        bin_dir = tmp_path / "bin"
        bin_dir.mkdir()
        stubs = {
            # AGH answers when the file says so.
            "dig": f'[ "$(cat "{self.answers}")" = yes ] && echo 127.0.0.1\nexit 0\n',
            "uci": f'cat "{self.enabled}"\n',
            # GL's set_config: params enabled true|false sets both options.
            "ubus": (
                'echo "ubus $*" >>"$LOG"\n'
                f'case "$*" in *\'"enabled":true\'*) echo 1 >"{self.enabled}" ;; *) echo 0 >"{self.enabled}" ;; esac\n'
            ),
            "logger": 'echo "logger $*" >>"$LOG"\n',
            "date": f'case "$1" in +%s) cat "{tmp_path}/now" ;; *) echo "2026-12-26 12:00:00 EET" ;; esac\n',
            "sleep": "exit 0\n",
            "agh": 'echo "agh started" >>"$LOG"\nexit 0\n',
        }
        for name, body in stubs.items():
            path = bin_dir / name
            path.write_text("#!" + str(DASH) + "\n" + body)
            path.chmod(path.stat().st_mode | stat.S_IXUSR)
        self.env = {
            "PATH": f"{bin_dir}:/usr/bin:/bin",
            "LOG": str(self.log),
            "STATE": str(tmp_path / "state"),
            "MARK": str(self.mark),
            "AGH": str(bin_dir / "agh"),
            "TRIAL_WAIT": "4",
        }
        self.set(answers=True, enabled=True)

    def set(self, *, answers: bool | None = None, enabled: bool | None = None) -> None:
        if answers is not None:
            self.answers.write_text("yes\n" if answers else "no\n")
        if enabled is not None:
            self.enabled.write_text("1\n" if enabled else "0\n")

    def step(self, seconds: int = 10) -> list[str]:
        self.now += seconds
        (self.tmp / "now").write_text(f"{self.now}\n")
        before = len(self.log.read_text().splitlines())
        subprocess.run([DASH, str(SCRIPT), "step"], env=self.env, check=True, capture_output=True, text=True, timeout=20)
        return self.log.read_text().splitlines()[before:]


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_three_misses_turn_agh_off(tmp_path: Path) -> None:
    r = Router(tmp_path)
    r.set(answers=False)
    assert r.step() == []
    assert r.step() == []
    calls = r.step()
    assert calls[0] == 'ubus call gl-session call {"module":"adguardhome","func":"set_config","params":{"enabled":false,"dns_enabled":false}}'
    assert calls[1].startswith("logger -t sofia-agh-watchdog failover: AdGuard Home missed 3 probes")
    assert r.mark.exists()


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_a_miss_between_answers_does_nothing(tmp_path: Path) -> None:
    r = Router(tmp_path)
    for answers in (False, False, True, False, False, True):
        r.set(answers=answers)
        assert r.step() == []
    assert not r.mark.exists()


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_agh_turned_off_by_hand_is_left_alone(tmp_path: Path) -> None:
    r = Router(tmp_path)
    r.set(answers=False, enabled=False)
    for _ in range(5):
        assert r.step() == []
    assert not r.mark.exists()


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_failback_once_a_trial_answers(tmp_path: Path) -> None:
    r = Router(tmp_path)
    r.set(answers=False)
    for _ in range(3):
        r.step()
    # No trial before RETRY seconds have passed.
    assert r.step() == []
    # A trial that gets no answer keeps AGH off.
    assert r.step(120) == ["agh started"]
    assert r.mark.exists()
    r.set(answers=True)
    calls = r.step(120)
    assert calls[0] == "agh started"
    assert calls[1] == 'ubus call gl-session call {"module":"adguardhome","func":"set_config","params":{"enabled":true,"dns_enabled":true}}'
    assert calls[2].startswith("logger -t sofia-agh-watchdog failback: AdGuard Home answers again")
    assert not r.mark.exists()
    assert r.step() == []


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_agh_turned_on_during_failover_is_watched_again(tmp_path: Path) -> None:
    r = Router(tmp_path)
    r.set(answers=False)
    for _ in range(3):
        r.step()
    r.set(answers=True, enabled=True)
    calls = r.step()
    assert calls == ["logger -t sofia-agh-watchdog failback: AdGuard Home was turned on outside the watchdog; watching it again"]
    assert not r.mark.exists()
