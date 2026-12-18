"""The Sofia Flint's port forwards: `scripts/sofia-flint/forwards.py`.

The Flint forwards public IPv4 ports to OPNsense's transit address, and
OPNsense forwards them on to the services (ADR-0049, one forward list). The
Flint's list is rendered from OPNsense's own list,
`playbooks/files/opnsense/nat_port_forwards.yml`: an entry is public only when
it says so with `public:`, so an internal-only forward (DNS to Technitium on
OPNsense's WAN) never becomes reachable from the internet.
"""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import pytest
import yaml

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import forwards  # noqa: E402

REPO_LIST = HERE.parent.parent / "playbooks" / "files" / "opnsense" / "nat_port_forwards.yml"
TRANSIT = "172.31.255.2"


def fwd(**kw: object) -> dict[str, object]:
    base: dict[str, object] = {
        "description": "https",
        "interface": "wan",
        "ipprotocol": "inet",
        "protocol": "tcp/udp",
        "source": {"any": True},
        "destination": {"ip": "wanip", "port": "443"},
        "target": {"alias": "traefik_lb"},
        "local_port": "443",
        "disabled": False,
    }
    base.update(kw)
    return base


def render(doc: dict[str, object]) -> list[forwards.Forward]:
    return forwards.render(doc, TRANSIT)


def test_entry_without_public_is_not_forwarded() -> None:
    assert render({"port_forwards": [fwd()]}) == []


def test_public_entry_goes_to_the_same_port_on_opnsense() -> None:
    [f] = render({"port_forwards": [fwd(public=["443"])]})
    assert (f.proto, f.public_port, f.dest_ip, f.dest_port) == ("tcp udp", "443", TRANSIT, "443")


def test_extra_public_port_lands_on_the_entry_port() -> None:
    doc = {"port_forwards": [fwd(description=None, protocol="tcp",
                                 destination={"ip": "wanip", "port": "25"}, public=["25", "266"])]}
    got = [(f.public_port, f.dest_port, f.proto) for f in render(doc)]
    assert got == [("25", "25", "tcp"), ("266", "25", "tcp")]


def test_port_range_is_kept_whole_up_to_100_ports() -> None:
    doc = {"port_forwards": [fwd(protocol="udp", destination={"ip": "wanip", "port": "21115-21214"},
                                 public=["21115-21214"])]}
    [f] = render(doc)
    assert (f.public_port, f.dest_port, f.proto) == ("21115-21214", "21115-21214", "udp")


def test_port_range_over_100_ports_is_split_as_gl_form_takes_it() -> None:
    # GL's Port Forwarding form refuses a range of more than 100 ports.
    doc = {"port_forwards": [fwd(protocol="udp", destination={"ip": "wanip", "port": "49152-49252"},
                                 public=["49152-49252"])]}
    got = [(f.public_port, f.dest_port) for f in render(doc)]
    assert got == [("49152-49251", "49152-49251"), ("49252", "49252")]
    assert len({f.name for f in render(doc)}) == 2


def test_range_cannot_be_moved_to_other_ports() -> None:
    doc = {"port_forwards": [fwd(destination={"ip": "wanip", "port": "49152-49252"}, public=["1000-1100"])]}
    with pytest.raises(forwards.ForwardError, match="range"):
        render(doc)


@pytest.mark.parametrize("bad", [
    {"disabled": True},
    {"ipprotocol": "inet6"},
    {"interface": "lan"},
    {"destination": {"address": "10.0.20.201", "port": "53"}},
])
def test_public_flag_on_an_entry_the_flint_cannot_forward_fails(bad: dict[str, object]) -> None:
    with pytest.raises(forwards.ForwardError):
        render({"port_forwards": [fwd(public=["443"], **bad)]})


def test_opnsense_service_is_forwarded_to_opnsense_itself() -> None:
    doc = {"port_forwards": [], "opnsense_services": [
        {"description": "WireGuard hub", "protocol": "udp", "port": "51821"}]}
    [f] = render(doc)
    assert (f.proto, f.public_port, f.dest_ip, f.dest_port) == ("udp", "51821", TRANSIT, "51821")


def test_names_are_uci_safe_and_unique() -> None:
    doc = {"port_forwards": [
        fwd(description="RustDesk (Milka remote help) - stacks/rustdesk", protocol="tcp",
            destination={"ip": "wanip", "port": "21115-21117"}, public=["21115-21117"]),
        fwd(description="RustDesk (Milka remote help) - stacks/rustdesk", protocol="udp",
            destination={"ip": "wanip", "port": "21116"}, public=["21116"]),
        fwd(description="qBittorrent torrenting (TCP)", protocol="tcp",
            destination={"ip": "wanip", "port": "50000"}, public=["50000"]),
        fwd(description="qBittorrent torrenting (UDP)", protocol="udp",
            destination={"ip": "wanip", "port": "50000"}, public=["50000"]),
    ]}
    names = [f.name for f in render(doc)]
    assert len(set(names)) == len(names)
    for n in names:
        assert n.replace("_", "").isalnum() and n == n.lower()


def test_duplicate_public_port_and_protocol_fails() -> None:
    doc = {"port_forwards": [fwd(public=["443"]), fwd(description="other", public=["443"])]}
    with pytest.raises(forwards.ForwardError, match="443"):
        render(doc)


def test_line_format_is_what_provision_reads() -> None:
    [f] = render({"port_forwards": [fwd(public=["443"])]})
    assert f.line() == f"{f.name} tcp+udp 443 {TRANSIT} 443"


def test_repo_list_keeps_dns_forward_private_and_publishes_the_web() -> None:
    doc = yaml.safe_load(REPO_LIST.read_text())
    got = {(f.proto, f.public_port) for f in forwards.render(doc, TRANSIT)}
    assert ("tcp udp", "443") in got
    assert ("tcp udp", "53") not in got and ("udp", "53") not in got
    assert ("udp", "51821") in got  # the WireGuard hub on OPNsense itself


UCI_SHOW = """firewall.sofia_pf_https_tcpudp_443=redirect
firewall.sofia_pf_https_tcpudp_443.proto='tcp udp'
firewall.sofia_pf_https_tcpudp_443.src_dport='443'
firewall.sofia_pf_https_tcpudp_443.dest_ip='172.31.255.2'
firewall.sofia_pf_https_tcpudp_443.dest_port='443'
firewall.sofia_pf_https_tcpudp_443.enabled='1'
firewall.ssh_wan=rule
firewall.ssh_wan.dest_port='22'
port_forward.cfg01=redirect
port_forward.cfg01.name='smtp'
port_forward.cfg01.proto='tcp'
port_forward.cfg01.src_dport='25'
port_forward.cfg01.dest_ip='172.31.255.2'
port_forward.cfg01.dest_port='25'
port_forward.cfg01.enabled='1'
port_forward.cfg02=redirect
port_forward.cfg02.name='old'
port_forward.cfg02.proto='tcp'
port_forward.cfg02.src_dport='8006'
port_forward.cfg02.dest_ip='192.168.1.127'
port_forward.cfg02.dest_port='8006'
port_forward.cfg02.enabled='0'
port_forward.cfg03=redirect
port_forward.cfg03.name='extra'
port_forward.cfg03.proto='udp'
port_forward.cfg03.src_dport='9999'
port_forward.cfg03.dest_ip='192.168.1.50'
port_forward.cfg03.dest_port='9999'
port_forward.cfg03.enabled='1'
"""


def expected_https_smtp() -> list[forwards.Forward]:
    return [forwards.Forward("https", "tcp udp", "443", TRANSIT, "443"),
            forwards.Forward("smtp", "tcp", "25", TRANSIT, "25"),
            forwards.Forward("imaps", "tcp", "993", TRANSIT, "993")]


def test_check_reads_gl_ui_forwards_and_script_forwards() -> None:
    found = forwards.installed(UCI_SHOW)
    assert ("tcp", "443", TRANSIT, "443") in found and ("udp", "443", TRANSIT, "443") in found
    assert ("tcp", "25", TRANSIT, "25") in found


def test_disabled_gl_forward_counts_as_missing() -> None:
    assert ("tcp", "8006", "192.168.1.127", "8006") not in forwards.installed(UCI_SHOW)


def test_check_warns_on_missing_and_extra_forwards_and_on_script_leftovers() -> None:
    out = forwards.check(expected_https_smtp(), UCI_SHOW)
    assert "WARNING forward: tcp 993 -> 172.31.255.2:993 (imaps) is missing from GL's Port Forwarding page" in out
    assert "WARNING forward: udp 9999 -> 192.168.1.50:9999 is on the Flint but not in nat_port_forwards.yml" in out
    assert "forwards: 1 left in firewall.sofia_pf_*; move them to GL's Port Forwarding page" in out
    assert not [line for line in out if " 443 " in line or " 25 " in line]


def test_check_is_quiet_when_the_lists_agree() -> None:
    uci = "".join(line + "\n" for line in UCI_SHOW.splitlines() if not line.startswith("port_forward.cfg03"))
    out = forwards.check(expected_https_smtp()[:2], uci)
    assert [line for line in out if line.startswith("WARNING")] == []


def test_cli_check_reads_uci_on_stdin() -> None:
    out = subprocess.run([sys.executable, str(HERE / "forwards.py"), "check", str(REPO_LIST), TRANSIT,
                          "breakglass_ssh tcp 52222 192.168.1.127 52222"],
                         input=UCI_SHOW, check=True, capture_output=True, text=True).stdout
    assert "WARNING forward: tcp 52222 -> 192.168.1.127:52222 (breakglass_ssh) is missing from GL's Port Forwarding page" in out


def test_cli_prints_one_line_per_forward() -> None:
    out = subprocess.run([sys.executable, str(HERE / "forwards.py"), str(REPO_LIST), TRANSIT],
                         check=True, capture_output=True, text=True).stdout
    lines = out.splitlines()
    assert lines and all(len(line.split()) == 5 for line in lines)
