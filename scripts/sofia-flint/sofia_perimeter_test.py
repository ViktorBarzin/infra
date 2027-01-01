"""The Sofia Flint's perimeter rules: `scripts/sofia-flint/sofia-perimeter.firewall`.

These tests cover the IPv4 hairpin of ADR-0049. fw3
reflects the port forwards for 192.168.1.0/24 only; the networks behind
OPNsense reach the public address un-NATed since the transit link, so the
script DNATs every forward for them as well and source-NATs the flow to
192.168.1.1. The forwards are GL's Port Forwarding page (/etc/config/port_forward)
and, until each moves there, the old script forwards firewall.sofia_pf_*.

They run the real script under dash with stand-ins for `iptables`,
`ip6tables`, `ipset`, `ip`, `uci` and `flock`. iptables calls are recorded;
nothing touches the network or the firewall.
"""

from __future__ import annotations

import shutil
import stat
import subprocess
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent / "sofia-perimeter.firewall"
DASH = shutil.which("dash")
WAN_IP = "176.12.22.76"
HAIRPIN_SRC = ["192.168.1.0/24", "10.0.0.0/8", "172.31.255.0/30", "192.168.0.0/24", "192.168.3.0/24",
               "192.168.8.0/24", "192.168.9.0/24", "192.168.10.0/24"]

UCI_FIREWALL = """firewall.sofia_pf_https_tcpudp_443=redirect
firewall.sofia_pf_https_tcpudp_443.proto='tcp udp'
firewall.sofia_pf_https_tcpudp_443.src_dport='443'
firewall.sofia_pf_https_tcpudp_443.dest_ip='172.31.255.2'
firewall.sofia_pf_https_tcpudp_443.dest_port='443'
firewall.sofia_pf_https_tcpudp_443.enabled='1'
firewall.sofia_pf_turn_relay_ports_udp_49152_49252=redirect
firewall.sofia_pf_turn_relay_ports_udp_49152_49252.proto='udp'
firewall.sofia_pf_turn_relay_ports_udp_49152_49252.src_dport='49152-49252'
firewall.sofia_pf_turn_relay_ports_udp_49152_49252.dest_ip='172.31.255.2'
firewall.sofia_pf_turn_relay_ports_udp_49152_49252.dest_port='49152-49252'
firewall.sofia_pf_turn_relay_ports_udp_49152_49252.enabled='1'
firewall.sofia_pf_old=redirect
firewall.sofia_pf_old.proto='tcp'
firewall.sofia_pf_old.src_dport='8006'
firewall.sofia_pf_old.dest_ip='192.168.1.127'
firewall.sofia_pf_old.dest_port='8006'
firewall.sofia_pf_old.enabled='0'
firewall.gl_ui_forward=redirect
firewall.gl_ui_forward.proto='tcp'
firewall.gl_ui_forward.src_dport='9999'
firewall.gl_ui_forward.dest_ip='192.168.1.50'
firewall.gl_ui_forward.dest_port='9999'
port_forward.cfg01=redirect
port_forward.cfg01.name='smtp'
port_forward.cfg01.proto='tcp'
port_forward.cfg01.src_dport='25'
port_forward.cfg01.dest_ip='172.31.255.2'
port_forward.cfg01.dest_port='25'
port_forward.cfg01.enabled='1'
port_forward.cfg02=redirect
port_forward.cfg02.name='off'
port_forward.cfg02.proto='tcp udp'
port_forward.cfg02.src_dport='70'
port_forward.cfg02.dest_ip='172.31.255.2'
port_forward.cfg02.dest_port='8388'
port_forward.cfg02.enabled='0'
"""

STUBS = {
    # -D fails, as for a rule that is not there, so hook()'s delete loop ends.
    "iptables": 'case " $* " in *" -D "*) exit 1 ;; esac; echo "iptables $*" >>"$LOG"\n',
    "ip6tables": 'case " $* " in *" -D "*) exit 1 ;; esac; echo "ip6tables $*" >>"$LOG"\n',
    "ipset": "exit 0\n",
    "flock": "exit 0\n",
    "ip": 'case "$*" in "-4 -o addr show dev eth2") cat "$STATE/wan" ;; esac\n',
    "uci": """while [ "$1" = -q ] || [ "$1" = -X ]; do shift; done
case "$1" in
show) grep "^$2\\." "$STATE/uci" ;;
get) sed -n "s/^$2='\\(.*\\)'$/\\1/p" "$STATE/uci" ;;
esac
""",
}


def run(tmp_path: Path, wan: str) -> list[str]:
    return [line for line in run_all(tmp_path, wan) if line.startswith("-t nat ")]


def run_all(tmp_path: Path, wan: str, agh: bool = True) -> list[str]:
    """Every IPv4 iptables call, without the leading "iptables -w "."""
    assert DASH is not None
    bin_dir, state = tmp_path / "bin", tmp_path / "state"
    bin_dir.mkdir()
    state.mkdir()
    for name, body in STUBS.items():
        path = bin_dir / name
        path.write_text("#!" + str(DASH) + "\n" + body)
        path.chmod(path.stat().st_mode | stat.S_IXUSR)
    on = "1" if agh else "0"
    (state / "uci").write_text(UCI_FIREWALL + f"adguardhome.config.enabled='{on}'\nadguardhome.config.dns_enabled='1'\n")
    (state / "wan").write_text(wan)
    log = tmp_path / "log"
    env = {"PATH": f"{bin_dir}:/usr/bin:/bin", "LOG": str(log), "STATE": str(state),
           "SOFIA_PERIMETER_LOCK": str(tmp_path / "lock")}
    subprocess.run([DASH, str(SCRIPT)], env=env, check=True, capture_output=True, text=True, timeout=20)
    return [line.removeprefix("iptables -w ") for line in log.read_text().splitlines()
            if line.startswith("iptables -w ")]


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_every_network_behind_opnsense_is_reflected(tmp_path: Path) -> None:
    nat = run(tmp_path, f"4: eth2    inet {WAN_IP}/20 brd 176.12.31.255 scope global eth2\n")
    for net in HAIRPIN_SRC:
        assert f"-t nat -A sofia_hairpin -s {net} -d {WAN_IP} -j sofia_hairpin_dnat" in nat
        assert (f"-t nat -A sofia_hairpin_snat -s {net} -m conntrack --ctstate DNAT --ctorigdst {WAN_IP}"
                " -j SNAT --to-source 192.168.1.1") in nat
    assert "-t nat -I PREROUTING 1 -i br-lan -j sofia_hairpin" in nat
    assert "-t nat -I POSTROUTING 1 -o br-lan -j sofia_hairpin_snat" in nat


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_enabled_forwards_are_dnated_per_protocol(tmp_path: Path) -> None:
    nat = run(tmp_path, f"4: eth2    inet {WAN_IP}/20 scope global eth2\n")
    dnat = [r for r in nat if r.startswith("-t nat -A sofia_hairpin_dnat ")]
    assert dnat == [
        "-t nat -A sofia_hairpin_dnat -p tcp --dport 25 -j DNAT --to-destination 172.31.255.2:25",
        "-t nat -A sofia_hairpin_dnat -p tcp --dport 443 -j DNAT --to-destination 172.31.255.2:443",
        "-t nat -A sofia_hairpin_dnat -p udp --dport 443 -j DNAT --to-destination 172.31.255.2:443",
        "-t nat -A sofia_hairpin_dnat -p udp --dport 49152:49252 -j DNAT --to-destination 172.31.255.2:49152-49252",
    ]


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_no_wan_address_means_no_hairpin_rules(tmp_path: Path) -> None:
    nat = run(tmp_path, "")
    assert not [r for r in nat if r.startswith(("-t nat -A sofia_hairpin ", "-t nat -A sofia_hairpin_dnat "))]
    assert "-t nat -I PREROUTING 1 -i br-lan -j sofia_hairpin" in nat


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_tailnet_reaches_the_lan_as_the_router(tmp_path: Path) -> None:
    # sofia-tailscale runs with netfilter mode off, so this SNAT stands in for
    # --snat-subnet-routes: the Proxmox host's break-glass keys accept only
    # 192.168.1.1.
    nat = run(tmp_path, f"4: eth2    inet {WAN_IP}/20 scope global eth2\n")
    assert "-t nat -A sofia_tailnet_snat -s 100.64.0.0/10 -j SNAT --to-source 192.168.1.1" in nat
    assert "-t nat -I POSTROUTING 1 -o br-lan -j sofia_tailnet_snat" in nat


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_backup_wan_carries_the_whole_flat(tmp_path: Path) -> None:
    # The backup WAN (eth1.40, via rpi-sofia and the complex line) carries the
    # whole Sofia flat: home LAN, guest and IoT Wi-Fi, and the homelab behind
    # OPNsense (10/8 and the transit link), so the devvm keeps its internet
    # while A1 is down. The WireGuard sites are not the flat and stay rejected.
    rules = run_all(tmp_path, f"4: eth2    inet {WAN_IP}/20 scope global eth2\n")
    chain = [r for r in rules if r.startswith("-A sofia_backupwan ")]
    assert chain[:5] == ["-A sofia_backupwan -s 192.168.1.0/24 -j RETURN",
                         "-A sofia_backupwan -s 192.168.11.0/24 -j RETURN",
                         "-A sofia_backupwan -s 192.168.12.0/24 -j RETURN",
                         "-A sofia_backupwan -s 10.0.0.0/8 -j RETURN",
                         "-A sofia_backupwan -s 172.31.255.0/30 -j RETURN"]
    assert chain[-1] == "-A sofia_backupwan -j REJECT"
    assert "-t filter -I FORWARD 1 -o eth1.40 -j sofia_backupwan" in rules


@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_he_tunnel_never_leaves_by_the_backup_wan(tmp_path: Path) -> None:
    rules = run_all(tmp_path, f"4: eth2    inet {WAN_IP}/20 scope global eth2\n")
    assert "-t raw -A sofia_tunnel_out -p 41 -j DROP" in rules
    assert "-t raw -I OUTPUT 1 -o eth1.40 -j sofia_tunnel_out" in rules


@pytest.mark.parametrize(("agh", "port"), [(True, "3053"), (False, "53")])
@pytest.mark.skipif(DASH is None, reason="needs dash")
def test_household_dns_to_any_address_reaches_the_flint(tmp_path: Path, agh: bool, port: str) -> None:
    # A household device with a hand-set public resolver is answered by the
    # Flint anyway: by AdGuard Home (3053) while it handles client requests,
    # by dnsmasq (53) while the watchdog has it off. The homelab behind
    # OPNsense (10/8, the transit link) also leaves through br-lan and keeps
    # its own resolvers.
    rules = run_all(tmp_path, f"4: eth2    inet {WAN_IP}/20 scope global eth2\n", agh=agh)
    chain = [r for r in rules if r.startswith("-t nat -A sofia_dns ")]
    assert chain == [f"-t nat -A sofia_dns -s {net} -p {p} --dport 53 -m addrtype ! --dst-type LOCAL"
                     f" -j REDIRECT --to-ports {port}"
                     for net in ("192.168.1.0/24", "192.168.11.0/24") for p in ("udp", "tcp")]
    assert "-t nat -I PREROUTING 1 -i br-lan -j sofia_dns" in rules
    assert "-t nat -I PREROUTING 1 -i br-guest -j sofia_dns" in rules
