"""The Sofia Flint's route repair: `scripts/sofia-flint/sofia-routes.sh`.

The static routes live in uci and are edited in LuCI. When a route's options
change, netifd adds the new route before it deletes the old one; the kernel
refuses the add as a duplicate, and the delete then removes the route
(2026-12-15: 10/8 was gone for a minute). The repair puts back every enabled
uci route that the kernel lacks, with its source address.

The tests run the real script under dash with stand-ins for `uci`, `ip` and
`ipcalc.sh`; `ip route replace` calls are recorded.
"""

from __future__ import annotations

import shutil
import stat
import subprocess
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent / "sofia-routes.sh"
DASH = shutil.which("dash")

UCI = """network.lan=interface
network.lan.ipaddr='192.168.1.1'
network.sofia_rt_cluster=route
network.sofia_rt_cluster.interface='sofia_transit'
network.sofia_rt_cluster.target='10.0.0.0'
network.sofia_rt_cluster.netmask='255.0.0.0'
network.sofia_rt_cluster.gateway='172.31.255.2'
network.sofia_rt_cluster.source='192.168.1.1'
network.sofia_rt_london=route
network.sofia_rt_london.interface='sofia_transit'
network.sofia_rt_london.target='192.168.8.0'
network.sofia_rt_london.netmask='255.255.255.0'
network.sofia_rt_london.gateway='172.31.255.2'
network.sofia_rt_london.source='192.168.1.1'
network.cfg0a1b2c=route
network.cfg0a1b2c.interface='lan'
network.cfg0a1b2c.target='10.77.1.0/24'
network.cfg0a1b2c.gateway='192.168.1.10'
network.sofia_rt_off=route
network.sofia_rt_off.target='192.168.99.0'
network.sofia_rt_off.netmask='255.255.255.0'
network.sofia_rt_off.gateway='172.31.255.2'
network.sofia_rt_off.disabled='1'
"""

# The kernel has the London route only.
KERNEL = "192.168.8.0/24 via 172.31.255.2 dev br-lan proto static src 192.168.1.1\n"

STUBS = {
    "uci": """while [ "${1#-}" != "$1" ]; do shift; done
case "$1" in
show) grep "^$2\\\\." "$STATE/uci" ;;
get) sed -n "s/^$2='\\\\(.*\\\\)'$/\\\\1/p" "$STATE/uci" ;;
esac
""",
    "ip": """case "$*" in
"route show "*) grep "^$3 " "$STATE/kernel" || true ;;
"route replace "*) echo "ip $*" >>"$LOG" ;;
esac
""",
    "logger": "exit 0\n",
    "ipcalc.sh": """case "$2" in
255.0.0.0) echo PREFIX=8 ;; 255.255.255.0) echo PREFIX=24 ;; esac
""",
}


def run(tmp_path: Path) -> list[str]:
    assert DASH is not None
    bin_dir, state = tmp_path / "bin", tmp_path / "state"
    bin_dir.mkdir()
    state.mkdir()
    for name, body in STUBS.items():
        path = bin_dir / name
        path.write_text("#!" + str(DASH) + "\n" + body)
        path.chmod(path.stat().st_mode | stat.S_IXUSR)
    (state / "uci").write_text(UCI)
    (state / "kernel").write_text(KERNEL)
    log = tmp_path / "log"
    log.touch()
    env = {"PATH": f"{bin_dir}:/usr/bin:/bin", "LOG": str(log), "STATE": str(state)}
    subprocess.run([DASH, str(SCRIPT)], env=env, check=True, capture_output=True, text=True, timeout=20)
    return log.read_text().splitlines()


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_missing_route_is_put_back_with_its_source(tmp_path: Path) -> None:
    assert "ip route replace 10.0.0.0/8 via 172.31.255.2 proto static src 192.168.1.1" in run(tmp_path)


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_route_in_the_kernel_is_left_alone(tmp_path: Path) -> None:
    assert not [c for c in run(tmp_path) if " 192.168.8.0/24 " in c]


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_route_added_in_luci_with_a_prefix_and_no_source(tmp_path: Path) -> None:
    assert "ip route replace 10.77.1.0/24 via 192.168.1.10 proto static" in run(tmp_path)


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_disabled_route_is_not_put_back(tmp_path: Path) -> None:
    assert not [c for c in run(tmp_path) if "192.168.99.0" in c]
