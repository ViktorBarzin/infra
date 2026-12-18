#!/usr/bin/env python3
"""Render the Sofia Flint's IPv4 port forwards from OPNsense's forward list.

ADR-0049: the repo holds one forward list, OPNsense's
playbooks/files/opnsense/nat_port_forwards.yml. The Flint forwards each public
port to OPNsense's transit address, and OPNsense forwards it on to the service.

An entry is public only when it carries `public:`, the list of ports the
Flint opens for it; each lands on the entry's own destination port on
OPNsense. `opnsense_services` lists ports that end on OPNsense itself
(the WireGuard hub, tailscaled) and have no OPNsense forward.

The forwards themselves live in GL's web UI, page Port Forwarding
(/etc/config/port_forward), so they can be edited there. This list is what
the page should hold; provision.sh compares the two.

    forwards.py NAT_PORT_FORWARDS_YML TRANSIT_ADDRESS

prints one line per forward, the rows to enter in GL's page:
    <name> <tcp|udp|tcp+udp> <public port> <address> <port>

    forwards.py check NAT_PORT_FORWARDS_YML TRANSIT_ADDRESS [EXTRA_LINE...] <UCI_SHOW

reads `uci show firewall; uci show port_forward` from the Flint and prints a
WARNING for each forward that is missing or not in the list. An EXTRA_LINE,
in the format above, is a forward that is not in the yml.
"""

from __future__ import annotations

import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import yaml

PROTOS = {"tcp": "tcp", "udp": "udp", "tcp/udp": "tcp udp"}


class ForwardError(Exception):
    pass


@dataclass(frozen=True)
class Forward:
    name: str
    proto: str  # "tcp", "udp" or "tcp udp", as uci's firewall takes it
    public_port: str
    dest_ip: str
    dest_port: str

    def line(self) -> str:
        return f"{self.name} {self.proto.replace(' ', '+')} {self.public_port} {self.dest_ip} {self.dest_port}"


def _slug(text: str) -> str:
    words = re.sub(r"[^a-z0-9]+", "_", text.lower()).strip("_")
    return "_".join(words.split("_")[:3]) or "forward"


def _proto(raw: Any, where: str) -> str:
    proto = PROTOS.get(str(raw or "").lower())
    if proto is None:
        raise ForwardError(f"{where}: protocol {raw!r} is not tcp, udp or tcp/udp")
    return proto


# GL's Port Forwarding form refuses a range of more than 100 ports.
GL_MAX_RANGE = 100


def _split(port: str) -> list[str]:
    if "-" not in port:
        return [port]
    lo, hi = (int(x) for x in port.split("-"))
    out = []
    while lo <= hi:
        end = min(lo + GL_MAX_RANGE - 1, hi)
        out.append(f"{lo}-{end}" if end > lo else str(lo))
        lo = end + 1
    return out


def _ports(entry: dict[str, Any], dest_port: str, where: str) -> list[str]:
    public = entry.get("public")
    if not isinstance(public, list) or not public:
        raise ForwardError(f"{where}: public must be a list of ports")
    ports = [str(p) for p in public]
    for p in ports:
        if ("-" in p or "-" in dest_port) and p != dest_port:
            raise ForwardError(f"{where}: port range {p} must match the destination {dest_port}")
    return [chunk for p in ports for chunk in _split(p)]


def render(doc: dict[str, Any], transit: str) -> list[Forward]:
    out: list[Forward] = []
    for i, f in enumerate(doc.get("port_forwards") or []):
        if "public" not in f:
            continue
        where = f"port_forwards[{i}] ({f.get('description')})"
        dst = f.get("destination") or {}
        if f.get("disabled"):
            raise ForwardError(f"{where}: disabled, so it cannot be public")
        if (f.get("ipprotocol") or "inet") != "inet" or f.get("interface") != "wan" or dst.get("ip") != "wanip":
            raise ForwardError(f"{where}: only IPv4 forwards to the WAN address can be public")
        dest_port = str(dst.get("port") or "")
        proto = _proto(f.get("protocol"), where)
        label = f.get("description") or "forward"
        for p in _ports(f, dest_port, where):
            # A range lands on the same range, so a split range lands on its own part.
            out.append(Forward(f"{_slug(label)}_{proto.replace(' ', '')}_{p.replace('-', '_')}",
                               proto, p, transit, p if "-" in dest_port else dest_port))
    for i, s in enumerate(doc.get("opnsense_services") or []):
        where = f"opnsense_services[{i}] ({s.get('description')})"
        port = str(s["port"])
        proto = _proto(s.get("protocol"), where)
        for p in _ports({"public": s.get("public") or [port]}, port, where):
            out.append(Forward(f"{_slug(s['description'])}_{proto.replace(' ', '')}_{p.replace('-', '_')}",
                               proto, p, transit, port))
    seen: dict[tuple[str, str], str] = {}
    for f in out:
        for pr in f.proto.split():
            key = (pr, f.public_port)
            if key in seen:
                raise ForwardError(f"{pr} {f.public_port} is forwarded twice ({seen[key]}, {f.name})")
            seen[key] = f.name
    if len({f.name for f in out}) != len(out):
        raise ForwardError("two forwards render to the same name")
    return out


Key = tuple[str, str, str, str]  # (tcp|udp, public port, address, port)


def _keys(proto: str, public_port: str, dest_ip: str, dest_port: str) -> set[Key]:
    return {(p, public_port, dest_ip, dest_port) for p in proto.replace(",", " ").split()}


def _sections(uci_show: str) -> dict[tuple[str, str], dict[str, str]]:
    """`uci show` lines -> {(config, section): {option: value}}; `type` holds the section type."""
    out: dict[tuple[str, str], dict[str, str]] = {}
    for line in uci_show.splitlines():
        m = re.fullmatch(r"([a-z_]+)\.([^.=]+)(?:\.([^.=]+))?=(.*)", line.strip())
        if not m:
            continue
        config, section, option, value = m.groups()
        value = value[1:-1] if value.startswith("'") and value.endswith("'") else value
        out.setdefault((config, section), {})[option or "type"] = value
    return out


def _redirects(uci_show: str) -> list[tuple[str, dict[str, str]]]:
    """Live forwards: GL's page (port_forward, enabled='1') and the old script ones (firewall.sofia_pf_*)."""
    out = []
    for (config, section), o in _sections(uci_show).items():
        if o.get("type") != "redirect":
            continue
        if config == "port_forward" and o.get("enabled") == "1":
            out.append((config, o))
        elif config == "firewall" and section.startswith("sofia_pf_") and o.get("enabled", "1") != "0":
            out.append((config, o))
    return out


def installed(uci_show: str) -> set[Key]:
    found: set[Key] = set()
    for _, o in _redirects(uci_show):
        found |= _keys(o.get("proto", "tcp"), o.get("src_dport", ""), o.get("dest_ip", ""), o.get("dest_port", ""))
    return found


def check(expected: list[Forward], uci_show: str) -> list[str]:
    want: dict[Key, str] = {}
    for f in expected:
        for k in _keys(f.proto, f.public_port, f.dest_ip, f.dest_port):
            want[k] = f.name
    have = installed(uci_show)
    out = []
    for k in sorted(set(want) - have):
        out.append(f"WARNING forward: {k[0]} {k[1]} -> {k[2]}:{k[3]} ({want[k]}) is missing from GL's Port Forwarding page")
    for k in sorted(have - set(want)):
        out.append(f"WARNING forward: {k[0]} {k[1]} -> {k[2]}:{k[3]} is on the Flint but not in nat_port_forwards.yml")
    left = sum(1 for config, _ in _redirects(uci_show) if config == "firewall")
    gl = sum(1 for config, _ in _redirects(uci_show) if config == "port_forward")
    out.append(f"forwards: {gl} in GL's Port Forwarding page")
    if left:
        out.append(f"forwards: {left} left in firewall.sofia_pf_*; move them to GL's Port Forwarding page")
    return out


def _extra(line: str) -> Forward:
    name, proto, port, ip, dport = line.split()
    return Forward(name, proto.replace("+", " "), port, ip, dport)


def main(argv: list[str]) -> int:
    if len(argv) >= 4 and argv[1] == "check":
        doc = yaml.safe_load(Path(argv[2]).read_text())
        expected = render(doc, argv[3]) + [_extra(x) for x in argv[4:]]
        for line in check(expected, sys.stdin.read()):
            print(line)
        return 0
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    doc = yaml.safe_load(Path(argv[1]).read_text())
    for f in render(doc, argv[2]):
        print(f.line())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
