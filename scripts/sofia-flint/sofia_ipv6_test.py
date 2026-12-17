"""The Sofia Flint's IPv6 keeper: `scripts/sofia-flint/sofia-ipv6.sh`.

GL firmware flushes IPv6 addresses and routes whenever its scripts write
disable_ipv6. `sofia-ipv6 check` finds what is missing and puts the tunnel,
the link address and the routes back, and leaves a healthy router alone.

These tests run the real script under dash with a stand-in `ip` that answers
from files describing the router's state and records every other call, so
nothing touches the network. Not under busybox sh: it runs its own `ip` applet
before any `ip` on PATH. The script keeps to POSIX sh, which both shells run.
"""

from __future__ import annotations

import shutil
import stat
import subprocess
from dataclasses import dataclass
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent / "sofia-ipv6.sh"
BUSYBOX = shutil.which("busybox")
DASH = shutil.which("dash")

HEALTHY = {
    "wan": "5: eth2    inet 176.12.22.76/20 brd 176.12.31.255 scope global eth2\n",
    "tunnel": "he6: ipv6/ip remote 216.66.86.122 local 176.12.22.76 ttl 255 6rd-prefix 2002::/16\n",
    "link": "38: he6@NONE: <POINTOPOINT,NOARP,UP,LOWER_UP> mtu 1480 qdisc noqueue state UNKNOWN\n",
    "he6addr": "    inet6 2001:470:6e:43d::2/64 scope global \n    inet6 fe80::b00c:164c/64 scope link \n",
    "lanaddr": "    inet6 2001:470:5a7f:1::1/128 scope global nodad \n    inet6 fe80::2aee:52ff:fe56:8344/64 scope link \n",
    "default": "default via 2001:470:6e:43d::1 dev he6 metric 1024 pref medium\n",
    "r48": "2001:470:5a7f::/48 via fe80::be24:11ff:fed7:3fba dev br-lan metric 1024 pref medium\n",
    "r64": "2001:470:6f:43d::/64 via fe80::be24:11ff:fed7:3fba dev br-lan metric 1024 pref medium\n",
}

# `ip ARGS` -> the state file that answers it. Any other call is a change.
QUERIES = {
    "-4 -o addr show dev eth2": "wan",
    "tunnel show he6": "tunnel",
    "link show he6": "link",
    "-6 addr show dev he6": "he6addr",
    "-6 addr show dev br-lan": "lanaddr",
    "-6 route show default": "default",
    "-6 route show 2001:470:5a7f::/48": "r48",
    "-6 route show 2001:470:6f:43d::/64": "r64",
}


@dataclass
class Router:
    state: Path
    log: Path
    env: dict[str, str]

    def set(self, key: str, text: str) -> None:
        (self.state / key).write_text(text)

    def calls(self, tool: str) -> list[str]:
        if not self.log.exists():
            return []
        prefix = tool + " "
        return [line[len(prefix):] for line in self.log.read_text().splitlines() if line.startswith(prefix)]

    def changes(self) -> list[str]:
        return [c for c in self.calls("ip") if c not in QUERIES]

    def run(self, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
        assert DASH is not None
        return subprocess.run(
            [DASH, str(SCRIPT), *args],
            env=self.env,
            capture_output=True,
            text=True,
            check=check,
            timeout=20,
        )


def _stub(bin_dir: Path, name: str, body: str) -> None:
    path = bin_dir / name
    path.write_text("#!" + str(BUSYBOX) + " sh\n" + body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


@pytest.fixture
def router(tmp_path: Path) -> Router:
    if BUSYBOX is None or DASH is None:
        pytest.skip("busybox and dash are needed")
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    state = tmp_path / "state"
    state.mkdir()
    log = tmp_path / "calls.log"
    for key, text in HEALTHY.items():
        (state / key).write_text(text)
    cases = "".join(f'"{args}") cat "{state}/{key}"; exit 0 ;;\n' for args, key in QUERIES.items())
    _stub(bin_dir, "ip", f'echo "ip $*" >> "{log}"\ncase "$*" in\n{cases}esac\n')
    for tool in ("logger", "sysctl", "modprobe", "opkg", "flock"):
        _stub(bin_dir, tool, f'echo "{tool} $*" >> "{log}"\n')
    for tool in ("awk", "grep", "cat", "sleep"):
        (bin_dir / tool).symlink_to(BUSYBOX)
    sit = tmp_path / "sit"
    sit.mkdir()
    env = {
        "PATH": str(bin_dir),
        "SOFIA_IPV6_LOCK": str(tmp_path / "lock"),
        "SOFIA_IPV6_SIT": str(sit),
    }
    return Router(state=state, log=log, env=env)


def test_a_healthy_router_is_left_alone(router: Router) -> None:
    router.run("check")
    assert router.changes() == []
    assert router.calls("logger") == []


def test_a_flushed_link_address_and_routes_come_back(router: Router) -> None:
    # What GL's sysctl restart leaves: link-local only, no routes via OPNsense.
    router.set("lanaddr", "    inet6 fe80::2aee:52ff:fe56:8344/64 scope link \n")
    router.set("r48", "")
    router.set("r64", "")
    router.run("check")
    assert router.calls("logger") == ["-t sofia-ipv6 repairing: link address"]
    changes = router.changes()
    assert "-6 addr replace 2001:470:5a7f:1::1/128 dev br-lan nodad" in changes
    assert "-6 route replace 2001:470:5a7f::/48 via fe80::be24:11ff:fed7:3fba dev br-lan" in changes
    assert "-6 route replace 2001:470:6f:43d::/64 via fe80::be24:11ff:fed7:3fba dev br-lan" in changes
    assert not any(c.startswith("tunnel") for c in changes), "a matching tunnel is kept"
    assert "-w net.ipv6.conf.br-lan.disable_ipv6=0" in [c.replace("-qw", "-w") for c in router.calls("sysctl")]


def test_a_tentative_link_address_counts_as_missing(router: Router) -> None:
    router.set("lanaddr", "    inet6 2001:470:5a7f:1::1/128 scope global tentative \n")
    router.run("check")
    assert router.calls("logger") == ["-t sofia-ipv6 repairing: link address"]


def test_the_old_link_64_becomes_a_128(router: Router) -> None:
    # Until 2026-12-17 the link address was a /64, and OPNsense advertised
    # that /64 to every household device. The /64 goes; the /128 replaces it.
    router.set("lanaddr", "    inet6 2001:470:5a7f:1::1/64 scope global nodad \n")
    router.run("check")
    assert router.calls("logger") == ["-t sofia-ipv6 repairing: link address"]
    changes = router.changes()
    assert changes.index("-6 addr del 2001:470:5a7f:1::1/64 dev br-lan") < changes.index(
        "-6 addr replace 2001:470:5a7f:1::1/128 dev br-lan nodad"
    )


def test_routes_via_the_old_global_next_hop_are_replaced(router: Router) -> None:
    router.set("r48", "2001:470:5a7f::/48 via 2001:470:5a7f:1::2 dev br-lan metric 1024 pref medium\n")
    router.run("check")
    assert router.calls("logger") == ["-t sofia-ipv6 repairing: route 2001:470:5a7f::/48"]
    assert "-6 route replace 2001:470:5a7f::/48 via fe80::be24:11ff:fed7:3fba dev br-lan" in router.changes()


def test_a_lost_default_route_comes_back(router: Router) -> None:
    router.set("default", "")
    router.run("check")
    assert router.calls("logger") == ["-t sofia-ipv6 repairing: default route"]
    assert "-6 route replace default via 2001:470:6e:43d::1 dev he6" in router.changes()


def test_a_new_wan_address_rebuilds_the_tunnel(router: Router) -> None:
    router.set("wan", "5: eth2    inet 176.12.30.9/20 brd 176.12.31.255 scope global eth2\n")
    router.run("check")
    assert router.calls("logger") == ["-t sofia-ipv6 repairing: tunnel"]
    changes = router.changes()
    assert changes.index("tunnel del he6") < changes.index(
        "tunnel add he6 mode sit remote 216.66.86.122 local 176.12.30.9 ttl 255"
    )


def test_no_wan_address_changes_nothing(router: Router) -> None:
    router.set("wan", "")
    router.set("default", "")
    router.run("check")
    assert router.changes() == []


def test_a_missing_sit_module_is_reinstalled(router: Router, tmp_path: Path) -> None:
    # After a GL firmware upgrade the module and its package are gone.
    router.env["SOFIA_IPV6_SIT"] = str(tmp_path / "no-sit")
    router.set("tunnel", "")
    assert router.run("check", check=False).returncode == 1
    assert "install kmod-sit 6in4" in router.calls("opkg")
    assert router.calls("logger")[-1] == "-t sofia-ipv6 kmod-sit install failed"
    assert router.changes() == [], "no tunnel without the module"
