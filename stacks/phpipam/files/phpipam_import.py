"""Fill phpIPAM with every address range and IPv4 address in use, and publish the names it owns.

Run every 5 minutes by the phpipam-import CronJob (stacks/phpipam/main.tf).
Design and rules: docs/adr/0032-phpipam-is-an-auto-filled-address-inventory.md
and docs/plans/2026-10-13-phpipam-inventory.md; terms in CONTEXT.md, "Address
inventory".

Each run reads every Source first:
  - the OpenWrt site routers (London, Valchedrym, Mladost 3): leases, static
    leases and ARP, fetched by the job's shell wrapper over the pfSense SSH hop
    into SOURCE_DIR/<site>.txt;
  - the Sofia home router, a GL.iNet Flint 4 (SOURCE_DIR/sofia-flint.txt):
    leases, reservations, ARP after a ping sweep of the home LAN, its bridge
    table and its Wi-Fi clients, so each home address also gets the port or
    SSID it is on;
  - OPNsense (SOURCE_DIR/sofia.txt): Kea leases and reservations, its ARP
    table, and the WireGuard peers;
  - Kubernetes: node addresses and LoadBalancer addresses, from the API;
  - Headscale: tailnet nodes, from its API;
  - Technitium: the viktorbarzin.lan zone, for existing names;
  - the device registry (stacks/wifi, GET /api/registry/names, research R4 of
    wifi specs/001-device-registry): each named device once, at the site it
    was last seen. Skipped when REGISTRY_URL or REGISTRY_TOKEN is unset.
Ranges with no Source (tunnels, the Vermont complex alias, Kubernetes, IPv6)
and STATIC_HOSTS, a few addresses no Source reports, are declared below.
Before the rows, it asserts the layout: sections, locations, VLANs, each
subnet's custom_registry_kind field (the network kind the device registry's
access map reads, Net.registry_kind) and the read-only API app wifi, whose
code comes from WIFI_API_CODE (the registry reads the subnets with it).
Then it reconciles phpIPAM rows (hand rows are never touched), publishes the
registry names, the OpenWrt sites' lease names and the hand-row names to
viktorbarzin.lan, and exits non-zero if any Source failed. Hand rows win a
name over the registry, and the registry wins over router and lease names.
If the registry fetch fails, every DNS pass only adds missing records, so its
names survive. A failed Source's rows are left as they are. A site router
that answers neither SSH nor ping from the firewall is offline (fetch_sources.sh marks it ---OFFLINE---): it is skipped like a failed
Source but does not fail the run, because <Site>TunnelDown reports it. DRY_RUN=1 prints every write instead of making it.
"""
from __future__ import annotations

import csv
import datetime as dt
import io
import ipaddress
import json
import os
import re
import ssl
import sys
import time
import urllib.parse
import urllib.request
from collections import Counter, defaultdict
from collections.abc import Callable
from dataclasses import dataclass, field

ZONE = "viktorbarzin.lan"
TTL = 300
# The replicas copy only the zones in Technitium's catalog zone, so a zone this
# job creates joins it. The name is stacks/technitium config.tf local.catalog_zone.
CATALOG = "catalog.invalid"
# Technitium record comment marking records this job owns outside the site
# ranges (hand-row names), so a renamed or deleted hand row can be cleaned up.
COMMENT = "phpipam"
GRACE_HOURS = 24

# The device registry's network kinds (wifi src/lib/access.ts NETWORK_KINDS).
REGISTRY_KINDS = ("home", "guest", "iot", "management", "servers", "cameras", "tailnet")


@dataclass(frozen=True)
class Net:
    cidr: str
    description: str
    location: str | None
    vlan: int | None = None
    # The OpenWrt site whose lease names this job publishes to DNS, or None.
    publish: str | None = None
    # The reverse zone whose PTR records this job owns. For a site net, the
    # PTRs follow the published names; otherwise every named row gets one.
    reverse_zone: str | None = None
    # A range shown in phpIPAM that never holds a row (Kubernetes pods and services).
    ranges_only: bool = False
    # What the device registry calls this network (wifi specs/001-device-registry,
    # access.networks-from-inventory): one of REGISTRY_KINDS, written to the
    # subnet's custom_registry_kind field. None keeps the network off the
    # registry's access map.
    registry_kind: str | None = None

    def __post_init__(self) -> None:
        if self.registry_kind is not None and self.registry_kind not in REGISTRY_KINDS:
            raise ValueError(f"{self.cidr}: registry_kind {self.registry_kind!r} is not one of {REGISTRY_KINDS}")


NETWORKS = [
    Net("192.168.1.0/24", "Sofia home LAN", "Sofia", reverse_zone="1.168.192.in-addr.arpa", registry_kind="home"),
    Net("192.168.11.0/24", "Sofia guest Wi-Fi", "Sofia", registry_kind="guest"),
    Net("192.168.12.0/24", "Sofia IoT (not in use yet)", "Sofia", registry_kind="iot"),
    # Home router .1 to OPNsense .2, a second subnet on the home LAN segment (ADR-0049).
    Net("172.31.255.0/30", "Sofia transit link (home router to OPNsense)", "Sofia"),
    Net("10.0.10.0/24", "Sofia management (VLAN 10)", "Sofia", vlan=10, registry_kind="management"),
    Net("10.0.20.0/24", "Sofia Kubernetes (VLAN 20)", "Sofia", vlan=20, registry_kind="servers"),
    Net("10.0.30.0/24", "Sofia CCTV (VLAN 30)", "Sofia", vlan=30, registry_kind="cameras"),
    Net("10.3.2.0/24", "WireGuard site tunnels", "Sofia"),
    # The break-glass WireGuard on the home router (scripts/sofia-flint/provision.sh, bgwg).
    Net("172.31.254.0/24", "Sofia break-glass WireGuard (home router)", "Sofia"),
    # rpi-sofia NETMAPs this onto the Vermont complex's own 192.168.1.0/24 (ADR-0035).
    Net("10.77.1.0/24", "Vermont complex alias (NETMAP on rpi-sofia)", "Sofia"),
    Net("10.10.0.0/16", "Kubernetes pods (Calico)", "Sofia", ranges_only=True),
    Net("10.96.0.0/12", "Kubernetes services", "Sofia", ranges_only=True),
    Net("fd62:f088:7d06:100::/56", "Kubernetes pods IPv6 (Calico, ULA)", "Sofia", ranges_only=True),
    Net("fd62:f088:7d06:96::/112", "Kubernetes services IPv6 (ULA)", "Sofia", ranges_only=True),
    # Hurricane Electric: the routed /48 and its subnets, the tunnel /64 and the
    # routed /64 on VLAN 10 (docs/architecture/networking.md, "IPv6"). A parent
    # comes before its children, so ensure_layout can nest them.
    Net("2001:470:5a7f::/48", "HE routed /48", "Sofia"),
    Net("2001:470:5a7f:1::/64", "HE link, home router to OPNsense", "Sofia"),
    Net("2001:470:5a7f:20::/64", "HE IPv6 on VLAN 20 (Kubernetes)", "Sofia", vlan=20),
    Net("2001:470:6e:43d::/64", "HE tunnel /64 (he6 on the home router)", "Sofia"),
    Net("2001:470:6f:43d::/64", "HE routed /64 on VLAN 10 (SLAAC)", "Sofia", vlan=10),
    Net("fdfe:e989:d3ce:1::/64", "Sofia home LAN ULA (Matter)", "Sofia"),
    Net("192.168.8.0/24", "London LAN", "London", publish="london", reverse_zone="8.168.192.in-addr.arpa",
        registry_kind="home"),
    Net("192.168.9.0/24", "London Guest", "London", publish="london", reverse_zone="9.168.192.in-addr.arpa",
        registry_kind="guest"),
    # GL's IoT network on the London Flint (uci network.iot), set up but not brought up.
    Net("192.168.10.0/24", "London IoT (set up on the Flint, not in use)", "London", registry_kind="iot"),
    Net("2a01:4b00:ab23:1200::/56", "London native IPv6 (Hyperoptic delegation)", "London"),
    # Carved from Sofia's HE /48 and routed to London over the WireGuard tunnel, so
    # Sofia's Kubernetes nodes reach dell-worker's Calico IPv6 address. A London
    # range: parent_of nests only within a Site, so it stays out of the Sofia /48.
    Net("2001:470:5a7f:8::/64", "London IPv6 from the HE /48, over the tunnel (dell-worker)", "London"),
    Net("192.168.0.0/24", "Valchedrym LAN", "Valchedrym", publish="valchedrym", reverse_zone="0.168.192.in-addr.arpa",
        registry_kind="home"),
    Net("192.168.3.0/24", "Mladost 3 LAN", "Mladost 3", publish="mladost3", reverse_zone="3.168.192.in-addr.arpa",
        registry_kind="home"),
    # mx2's subnet in its Oracle VCN (stacks/backup-mx); its tunnel address is in 10.3.2.0/24.
    Net("10.99.0.0/24", "mx2 Oracle VCN", "mx2"),
    Net("100.64.0.0/10", "Headscale tailnet", None, registry_kind="tailnet"),
]
_PARSED = [(ipaddress.ip_network(n.cidr), n) for n in NETWORKS]
# Addresses no Source reports, kept as declared rows: address -> (name, what it is).
# The k8s Source already reports the nodes' and LoadBalancers' IPv6 addresses.
STATIC_HOSTS = {
    "172.31.254.2": ("breakglass-phone", "break-glass WireGuard peer"),  # BREAKGLASS_PEERS
    # Assigned by Oracle; changes only if the instance is rebuilt.
    "10.99.0.221": ("mx2", "mx2 in its Oracle VCN"),
    "2001:470:6e:43d::1": ("he-tunnel-server", "HE tunnel, HE end"),
    "2001:470:6e:43d::2": ("main-router", "HE tunnel, home router he6"),
    "2001:470:5a7f:1::1": ("main-router", "HE link, home router"),
    "2001:470:5a7f:1::2": ("opnsense", "HE link, OPNsense WAN"),
    "2001:470:5a7f:20::1": ("opnsense", "VLAN 20 gateway"),
    "2001:470:6f:43d::1": ("opnsense", "VLAN 10 gateway"),
    "2001:470:5a7f:8::1": ("opnsense", "WireGuard tunnel, London IPv6"),
    "fdfe:e989:d3ce:1::1": ("opnsense", "home LAN ULA, Matter RAs"),
    "2a01:4b00:ab23:1200::1": ("openwrt-london", "London router"),
}
# Site -> (latitude, longitude) for the phpIPAM Locations map, at town or
# district level, not a street address. Filled only where phpIPAM has none, so
# coordinates typed in the UI win.
LOCATIONS = {
    "Sofia": ("42.6977", "23.3219"),
    "London": ("51.5072", "-0.1276"),
    "Valchedrym": ("43.6939", "23.4447"),
    "Mladost 3": ("42.6475", "23.3800"),
    "mx2": ("50.1109", "8.6821"),
}
# phpIPAM holds one section per Site (ADR-0050), each a subsection of the
# first top-level section, which keeps the networks that belong to no Site.
ROOT_SECTION = "Home Lab"
VLANS = {10: "Management", 20: "Kubernetes", 30: "CCTV"}
DEMO_VLANS = {(2001, "IPv6 private 1"), (4001, "Servers DMZ")}
SITES = ["london", "valchedrym", "mladost3"]
# Each router's own addresses, which never appear in its own lease or ARP
# table. A router that answered the fetch is up, so these count as seen. Keep
# the LAN address in step with fetch_sources.sh.
SITE_ROUTERS = {
    "london": ["192.168.8.1", "192.168.9.1"],
    "valchedrym": ["192.168.0.1"],
    "mladost3": ["192.168.3.1"],
    "sofia": ["10.3.2.1"],  # pfSense's WireGuard hub address
    "sofia-flint": ["192.168.1.1", "192.168.11.1", "172.31.254.1"],
}  # publishing order; earlier sites keep a contested name
SOURCES = {"sofia", "sofia-flint", "london", "valchedrym", "mladost3", "k8s", "headscale"}

# The Sofia home router (ADR-0032 amendment of 2026-12-15). Its names get no
# A records, which keeps the hand-row names and the static records in
# 192.168.1.0/24 as they are. They do get PTR records (amendment of
# 2026-12-16), so the DNS digest can name a household device by its address.
FLINT = "sofia-flint"
PORT_LEN = 32  # ipaddresses.port is varchar(32)
# Bridge ports by the name printed on the case (ADR-0017 rev 6). eth1.1 is the
# YT9215 switch block (WAN/LAN2, LAN3-5), which keeps no per-port MAC table.
FLINT_PORTS = {"lan5": "LAN6", "lan6": "LAN7", "lan7": "LAN8", "lan8": "LAN9", "eth1.1": "LAN2-5"}
# LAN7 goes to SW2, the garage switch. Its wired devices, by address (emo's
# port map of 2026-10-26); the R730's addresses show up here only when its
# bond fails over to eno2. Anything else learned on LAN7 is a Wi-Fi client of
# the MR200 in the garage.
BEHIND_LAN7 = {
    "192.168.1.6": "LAN7",
    "192.168.1.7": "LAN7 > SW2 P2",
    "192.168.1.4": "LAN7 > SW2 P2 > MR200 P2",
    "192.168.1.5": "LAN7 > SW2 P3",
    **{ip: "LAN7 > SW2 P5 (R730)" for ip in ("172.31.255.2", "192.168.1.8", "192.168.1.127", "192.168.1.230")},
}
MR200_CLIENT = "LAN7 > MR200 Wi-Fi"
# TP-Link extenders swap their clients' MACs for one of their own, so every
# client behind one shows on the Flint with that MAC. MAC prefix -> (name, the
# extender's own address).
EXTENDERS = {
    "c6:fb:b3:59:d1": ("RE605X", "192.168.1.18"),
    "8e:90:2d:0c:c3:d2": ("RE305", "192.168.11.9"),
}
# Who edits a site's addresses in the phpIPAM UI besides Admin: one group per
# site, with read on the root section and the site's section and write on the
# site's subnets. Its members
# sign in as their Authentik user through phpIPAM's Apache authentication
# (usersAuthMethod 2, which reads REMOTE_USER; main.tf has Apache fill it from
# X-authentik-username). Site -> (group, {Authentik username: real name}).
EDITORS = {"Sofia": ("Sofia household", {"emil.barzin@gmail.com": "Emil Barzin"})}
# Address fields phpIPAM hides until settings.IPfilter lists them.
SHOWN_FIELDS = ("port",)
# Reservation and lease names that say nothing about the device: firmware
# defaults that dozens of devices share, and GL's address-shaped names.
GENERIC_NAMES = {"wlan0", "lwip0", "network-device", "espressif", "ty-wr", "android", "esp32", "esp8266"}
DYNAMIC_KINDS = {"dhcp", "arp"}
DECLARED_KINDS = {"reservation", "interface", "wireguard", "k8s", "headscale", "static"}


@dataclass(frozen=True)
class Lease:
    mac: str
    ip: str
    hostname: str


@dataclass(frozen=True)
class Host:
    """A reservation: a Kea reservation or an OpenWrt static lease."""
    mac: str
    ip: str | None
    name: str | None


@dataclass(frozen=True)
class Obs:
    """One address a Source reports this run."""
    ip: str
    subnet_id: int
    kind: str  # "dynamic" or "declared"
    mac: str
    name: str | None
    desc: str
    source: str
    tier: int  # 0 declared, 1 DHCP lease, 2 ARP entry: the lower wins an address


@dataclass(frozen=True)
class Row:
    id: int
    ip: str
    subnet_id: int
    mac: str
    hostname: str
    description: str
    last_seen: dt.datetime


@dataclass
class RowPlan:
    inserts: list[Obs] = field(default_factory=list)
    updates: list[tuple[int, Obs]] = field(default_factory=list)
    deletes: list[int] = field(default_factory=list)
    skipped: list[Obs] = field(default_factory=list)


# --- pure helpers ------------------------------------------------------------


def network_of(ip: str) -> Net | None:
    """The most specific tracked range that holds rows for `ip`, or None."""
    try:
        addr = ipaddress.ip_address(ip)
    except ValueError:
        return None
    hits = [(net.prefixlen, n) for net, n in _PARSED if addr in net]
    if not hits:
        return None
    n = max(hits, key=lambda h: h[0])[1]
    return None if n.ranges_only else n


def parent_of(n: Net) -> Net | None:
    """The smallest other range of the same Site that contains `n`, for phpIPAM's nesting.

    Only within a Site: mx2's 10.99.0.0/24 lies inside Sofia's service range 10.96.0.0/12.
    """
    net = ipaddress.ip_network(n.cidr)
    outer = [(o.prefixlen, m) for o, m in _PARSED
             if m.location == n.location and o.version == net.version and o != net and net.subnet_of(o)]
    return max(outer, key=lambda h: h[0])[1] if outer else None


def ip_to_db(ip: str) -> str:
    """An address as phpIPAM stores it: its decimal value, IPv4 and IPv6 alike."""
    return str(int(ipaddress.ip_address(ip)))


def ip_from_db(value: str) -> str:
    return str(ipaddress.ip_address(int(value)))


def sanitize(raw: str | None) -> str | None:
    """A hostname as a DNS label: lowercase [a-z0-9-], at most 63 long."""
    if not raw or raw == "*":
        return None
    label = raw.split(".")[0].lower()
    label = re.sub(r"[^a-z0-9-]+", "-", label)
    label = re.sub(r"-+", "-", label).strip("-")[:63].strip("-")
    return label or None


def mac4(mac: str) -> str:
    return mac.replace(":", "").lower()[-4:]


def split_sections(text: str) -> dict[str, str]:
    """Split a source dump on ---NAME--- lines; text before the first is ''."""
    out: dict[str, list[str]] = {"": []}
    cur = ""
    for line in text.splitlines(keepends=True):
        m = re.match(r"^---([A-Z0-9_]+)---\s*$", line)
        if m:
            cur = m.group(1)
            out.setdefault(cur, [])
        else:
            out[cur].append(line)
    return {k: "".join(v) for k, v in out.items()}


def parse_leases(text: str) -> list[Lease]:
    """dnsmasq lease lines, newest lease per MAC, tracked networks only."""
    newest: dict[str, tuple[int, Lease]] = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) < 4 or not parts[0].isdigit():
            continue
        expiry, mac, ip, hostname = int(parts[0]), parts[1].lower(), parts[2], parts[3]
        if network_of(ip) is None:
            continue
        if mac not in newest or expiry > newest[mac][0]:
            newest[mac] = (expiry, Lease(mac=mac, ip=ip, hostname=hostname))
    return [lease for _, lease in newest.values()]


_MAC_RE = re.compile(r"[0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5}")


def parse_uci_hosts(text: str) -> list[Host]:
    """One Host per MAC (or one without a MAC) for every `uci show dhcp` host section."""
    sections: dict[str, dict[str, str]] = {}
    kinds: dict[str, str] = {}
    for line in text.splitlines():
        m = re.match(r"^dhcp\.([^.=]+)=(\S+)$", line)
        if m:
            kinds[m.group(1)] = m.group(2)
            continue
        m = re.match(r"^dhcp\.([^.=]+)\.(mac|name|ip)=(.*)$", line)
        if m:
            sections.setdefault(m.group(1), {})[m.group(2)] = m.group(3)
    hosts: list[Host] = []
    for sec, opts in sections.items():
        if kinds.get(sec) != "host":
            continue
        name = sanitize(opts.get("name", "").strip("'"))
        ip = opts.get("ip", "").strip("'") or None
        macs = [m.lower() for m in _MAC_RE.findall(opts.get("mac", ""))]
        for mac in macs or [""]:
            hosts.append(Host(mac=mac, ip=ip, name=name))
    return hosts


def curated_names(hosts: list[Host]) -> dict[str, str]:
    return {h.mac: h.name for h in hosts if h.mac and h.name}


def parse_proc_arp(text: str) -> list[tuple[str, str]]:
    """(ip, mac) for complete entries of Linux /proc/net/arp, tracked networks only."""
    out = []
    for line in text.splitlines():
        parts = line.split()
        if len(parts) < 4 or parts[2] != "0x2" or network_of(parts[0]) is None:
            continue
        if _MAC_RE.fullmatch(parts[3]) and parts[3] != "00:00:00:00:00:00":
            out.append((parts[0], parts[3].lower()))
    return out


def parse_bsd_arp(text: str) -> list[tuple[str, str, bool]]:
    """(ip, mac, is_own_interface) from FreeBSD `arp -an`, tracked networks only."""
    out = []
    for line in text.splitlines():
        m = re.match(r"^\S+ \((\d+\.\d+\.\d+\.\d+)\) at ([0-9a-fA-F:]{17}) on \S+ (.*)$", line)
        if m and network_of(m.group(1)) is not None:
            out.append((m.group(1), m.group(2).lower(), "permanent" in m.group(3)))
    return out


def parse_kea_leases(text: str, now_epoch: float) -> list[Lease]:
    """Active Kea memfile leases: the last line per address wins; state 0 and unexpired only."""
    last: dict[str, dict[str, str]] = {}
    for rec in csv.DictReader(io.StringIO(text)):
        if rec.get("address") and rec["address"] != "address":
            last[rec["address"]] = rec
    out = []
    for ip, rec in last.items():
        try:
            expire = int(rec.get("expire") or 0)
        except ValueError:
            continue
        if rec.get("state", "0") != "0" or expire <= now_epoch or network_of(ip) is None:
            continue
        out.append(Lease(mac=(rec.get("hwaddr") or "").lower(), ip=ip, hostname=rec.get("hostname") or "*"))
    return out


def parse_kea_reservations(text: str) -> list[Host]:
    conf = json.loads(text)
    out = []
    for subnet in conf.get("Dhcp4", {}).get("subnet4", []):
        for r in subnet.get("reservations", []):
            if r.get("ip-address"):
                out.append(Host(mac=(r.get("hw-address") or "").lower(), ip=r["ip-address"],
                                name=sanitize(r.get("hostname"))))
    return out


def parse_wg_allowed_ips(text: str) -> list[tuple[str, str]]:
    """(tunnel address, the peer's other routes) from `wg show <if> allowed-ips`."""
    out = []
    for line in text.splitlines():
        if "\t" not in line:
            continue
        nets = line.split("\t", 1)[1].split()
        hosts = [n.split("/")[0] for n in nets if n.endswith("/32") and network_of(n.split("/")[0])]
        others = " ".join(n for n in nets if not n.endswith("/32"))
        for h in hosts:
            out.append((h, others))
    return out


def assign_names(leases: list[Lease], curated: dict[str, str], taken: set[str], site: str) -> dict[str, str | None]:
    """MAC -> DNS name (or None) for one OpenWrt site. Deterministic regardless of lease order.

    Curated names win over announced ones. A name shared by several devices at
    the site gets each device's MAC suffix (a curated holder keeps the bare
    name). A name in `taken` (held outside the site) gets "-<site>". The result
    never repeats a name and never uses one from `taken`.
    """
    base: dict[str, tuple[str, bool]] = {}
    for lease in leases:
        if lease.mac in curated:
            base[lease.mac] = (curated[lease.mac], True)
        else:
            name = sanitize(lease.hostname)
            if name:
                base[lease.mac] = (name, False)

    counts = Counter(name for name, _ in base.values())
    curated_counts = Counter(name for name, is_curated in base.values() if is_curated)

    out: dict[str, str | None] = {lease.mac: None for lease in leases}
    for mac in sorted(base):
        name, is_curated = base[mac]
        if counts[name] > 1 and not (is_curated and curated_counts[name] == 1):
            name = f"{name}-{mac4(mac)}"
        if name in taken:
            name = f"{name}-{site}"
        out[mac] = name

    # A rename above can land on a name another device already holds. Those,
    # and anything still in `taken`, get the MAC suffix; if even that clashes
    # the device stays unnamed rather than share a name.
    used: set[str] = set()
    for mac in sorted(out, key=lambda m: (out[m] is None, out[m] or "", m)):
        name = out[mac]
        if name is None:
            continue
        if name in used or name in taken:
            name = f"{name}-{mac4(mac)}"
        if name in used or name in taken:
            print(f"  WARN {mac}: no free name for {out[mac]!r}, left unnamed")
            out[mac] = None
            continue
        used.add(name)
        out[mac] = name
    return out


def pick_name(reserved: str | None, leased: str | None, from_dns: str | None) -> str | None:
    """Name precedence below a hand row: reservation, then lease hostname, then DNS.

    A generic name (GENERIC_NAMES, or an address written with dashes) is skipped.
    """
    for candidate in (reserved, leased, from_dns):
        name = sanitize(candidate)
        if name and name not in GENERIC_NAMES and not re.fullmatch(r"\d+-\d+-\d+-\d+", name):
            return name
    return None


@dataclass(frozen=True)
class Radio:
    ssid: str
    band: str  # "2.4 GHz", "5 GHz" or "6 GHz"


def parse_fdb(text: str) -> dict[str, str]:
    """MAC -> bridge port for the learned entries of `bridge fdb show`."""
    out = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[1] == "dev" and "master" in parts and "permanent" not in parts \
                and _MAC_RE.fullmatch(parts[0]):
            out[parts[0].lower()] = parts[2]
    return out


def parse_wifi(text: str) -> tuple[dict[str, Radio], dict[str, str]]:
    """(interface -> Radio, client MAC -> interface) from `@<if>` + `iwinfo <if> info` + `assoclist` blocks."""
    radios: dict[str, Radio] = {}
    assoc: dict[str, str] = {}
    ifname = ssid = None
    for line in text.splitlines():
        if line.startswith("@"):
            ifname, ssid = line[1:].strip(), None
            continue
        if ifname is None:
            continue
        m = re.search(r'ESSID: "(.+)"', line)
        if m:
            ssid = m.group(1)
            continue
        m = re.search(r"Channel: \d+ \((\d+)\.\d+ GHz\)", line)
        if m and ssid:
            ghz = int(m.group(1))
            radios[ifname] = Radio(ssid, "2.4 GHz" if ghz == 2 else f"{ghz} GHz")
            continue
        m = re.match(r"^([0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5})\s", line)
        if m:
            assoc[m.group(1).lower()] = ifname
    return radios, assoc


@dataclass(frozen=True)
class Flint:
    """One read of the Sofia home router."""
    leases: list[Lease]
    hosts: list[Host]
    arp: list[tuple[str, str]]
    fdb: dict[str, str]
    radios: dict[str, Radio]
    assoc: dict[str, str]

    def links(self) -> dict[str, str]:
        """Address -> where its device meets the home network: a port, an SSID, or the AP behind one."""
        pairs = dict(self.arp)
        for lease in self.leases:
            pairs.setdefault(lease.ip, lease.mac)
        out = {}
        for ip, mac in pairs.items():
            label = self._link(ip, mac)
            if label:
                out[ip] = label[:PORT_LEN]
        return out

    def _link(self, ip: str, mac: str) -> str | None:
        wifi = self.radios.get(self.assoc.get(mac) or self.fdb.get(mac, ""))
        ssid = f"{wifi.ssid} ({wifi.band})" if wifi else None
        for prefix, (name, own_ip) in EXTENDERS.items():
            if mac.startswith(prefix) and ip != own_ip:
                return f"{wifi.ssid} > {name}" if wifi else name
        if ssid:
            return ssid
        port = self.fdb.get(mac)
        if port == "lan6":
            return BEHIND_LAN7.get(ip, MR200_CLIENT)
        return FLINT_PORTS.get(port or "")


def plan_ports(current: list[tuple[int, str, str | None]], links: dict[str, str]) -> list[tuple[int, str]]:
    """(row id, port) for each row whose port differs from where the Flint sees its address."""
    out = []
    for rid, ip, port in current:
        want = links.get(ip)
        if want is not None and want[:PORT_LEN] != (port or ""):
            out.append((rid, want[:PORT_LEN]))
    return out


def grant(permissions: str | None, group_id: int, level: int) -> str | None:
    """phpIPAM permission JSON with the group raised to `level`, or None when it already has it."""
    perms = json.loads(permissions) if permissions and permissions != "null" else {}
    if int(perms.get(str(group_id), 0)) >= level:
        return None
    perms[str(group_id)] = str(level)
    return json.dumps(perms, separators=(",", ":"))


def row_kind(description: str) -> tuple[str, str | None]:
    """("hand", None), ("dynamic", source) or ("declared", source) from a row description."""
    if not description.startswith("-- "):
        return ("hand", None)
    tokens = description.strip("- ").split()
    kind = tokens[0] if tokens else ""
    if kind in DYNAMIC_KINDS and len(tokens) > 1 and tokens[1] in SOURCES:
        return ("dynamic", tokens[1])
    if kind in DECLARED_KINDS:
        if kind in ("k8s", "headscale", "static"):
            return ("declared", kind)
        if kind == "wireguard":
            return ("declared", "sofia")
        if len(tokens) > 1 and tokens[1] in SOURCES:
            return ("declared", tokens[1])
    # Rows from before 2026-10-13 ("-- autodiscovered --", "-- wg tunnel scan --",
    # the first London marker): treated as dynamic, so they expire unless seen.
    return ("dynamic", "legacy")


def plan_rows(seen: list[Obs], rows: list[Row], now: dt.datetime, failed: set[str],
              grace_hours: int = GRACE_HOURS) -> RowPlan:
    """What to change in phpIPAM so each observed address has exactly one row."""
    plan = RowPlan()

    # One observation per address: declared beats a lease, a lease beats ARP.
    by_ip: dict[str, Obs] = {}
    for o in sorted(seen, key=lambda o: o.tier):
        by_ip.setdefault(o.ip, o)
    obs_list = sorted(by_ip.values(), key=lambda o: (ipaddress.ip_address(o.ip).version, ipaddress.ip_address(o.ip)))

    hand_ips = {r.ip for r in rows if row_kind(r.description)[0] == "hand"}
    owned = [r for r in rows if row_kind(r.description)[0] != "hand"]
    owned_by_ip = {r.ip: r for r in owned}
    owned_by_mac: dict[str, list[Row]] = defaultdict(list)
    for r in owned:
        if r.mac:
            owned_by_mac[r.mac.lower()].append(r)
    dyn_ips_per_mac = Counter(o.mac for o in obs_list if o.kind == "dynamic" and o.mac)

    matched: dict[int, Obs] = {}
    for o in obs_list:
        if o.ip in hand_ips:
            plan.skipped.append(o)
            continue
        mine = None
        if o.kind == "declared":
            mine = owned_by_ip.get(o.ip)
        elif o.mac:
            candidates = [r for r in owned_by_mac.get(o.mac, []) if r.id not in matched]
            if dyn_ips_per_mac[o.mac] > 1:
                candidates = [r for r in candidates if r.ip == o.ip]
            # Prefer the row already at this address, then the most recently seen.
            candidates.sort(key=lambda r: (r.ip != o.ip, -r.last_seen.timestamp()))
            mine = candidates[0] if candidates else None
        else:
            mine = owned_by_ip.get(o.ip)
        if mine is not None and mine.id in matched:
            mine = None
        if mine is None:
            plan.inserts.append(o)
        else:
            matched[mine.id] = o
            plan.updates.append((mine.id, o))

    # A row sitting on an address that now belongs to another observation goes,
    # unless it is itself moving elsewhere in this plan.
    targets = {o.ip for o in plan.inserts} | {o.ip for _, o in plan.updates}
    deletes: set[int] = set()
    for r in owned:
        if r.id in matched:
            continue
        if r.ip in targets:
            deletes.add(r.id)
            continue
        kind, source = row_kind(r.description)
        if source in failed:
            continue
        if kind == "declared" or r.last_seen < now - dt.timedelta(hours=grace_hours):
            deletes.add(r.id)
    plan.deletes = sorted(deletes)
    return plan


def plan_dns(desired: dict[str, str], current: dict[str, set[str]],
             add_only: bool = False) -> tuple[dict[str, str], dict[str, set[str]]]:
    """(upserts, deletes): write a key whose value set differs, drop keys no longer wanted.
    add_only writes only missing keys and drops nothing, so no existing record changes."""
    upserts = {k: v for k, v in desired.items() if (k not in current if add_only else current.get(k) != {v})}
    deletes = {} if add_only else {k: set(v) for k, v in current.items() if k not in desired}
    return upserts, deletes


def name_ptrs(desired: dict[str, str], net: Net) -> dict[str, str]:
    """PTR owner -> target for the published names (name -> address) that fall in `net`."""
    netobj = ipaddress.ip_network(net.cidr)
    return {ipaddress.ip_address(ip).reverse_pointer: f"{name}.{ZONE}"
            for name, ip in desired.items() if ipaddress.ip_address(ip) in netobj}


def row_ptrs(rows: list[Row], net: Net) -> dict[str, str]:
    """PTR owner -> target for every phpIPAM row in `net` that has a name, hand rows included."""
    netobj = ipaddress.ip_network(net.cidr)
    out: dict[str, str] = {}
    for r in rows:
        name = sanitize(r.hostname)
        if name and ipaddress.ip_address(r.ip) in netobj:
            out[ipaddress.ip_address(r.ip).reverse_pointer] = f"{name}.{ZONE}"
    return out


class Zone:
    """An in-memory copy of one Technitium zone, kept current as this run writes."""

    def __init__(self) -> None:
        self.recs: dict[str, list[tuple[str, str, str]]] = defaultdict(list)

    def add(self, name: str, rtype: str, value: str, comment: str = "") -> None:
        self.recs[name].append((rtype, value, comment))

    def set_a(self, name: str, ip: str, comment: str = "") -> None:
        self.recs[name] = [r for r in self.recs[name] if r[0] != "A"] + [("A", ip, comment)]

    def delete_a(self, name: str, ip: str) -> None:
        self.recs[name] = [r for r in self.recs[name] if not (r[0] == "A" and r[1] == ip)]

    def a(self, name: str) -> set[str]:
        return {v for t, v, _ in self.recs.get(name, []) if t == "A"}

    def names(self) -> set[str]:
        return {n for n, rs in self.recs.items() if rs}

    def names_outside(self, nets: list[Net]) -> set[str]:
        """Names with any record that is not an A record into `nets`."""
        out = set()
        for name, rs in self.recs.items():
            for t, v, _ in rs:
                if not (t == "A" and network_of(v) in nets):
                    out.add(name)
        return out

    def a_into(self, nets: list[Net]) -> dict[str, set[str]]:
        out: dict[str, set[str]] = {}
        for name, rs in self.recs.items():
            for t, v, _ in rs:
                if t == "A" and network_of(v) in nets:
                    out.setdefault(name, set()).add(v)
        return out

    def marked_a(self) -> dict[str, set[str]]:
        out: dict[str, set[str]] = {}
        for name, rs in self.recs.items():
            for t, v, c in rs:
                if t == "A" and c == COMMENT:
                    out.setdefault(name, set()).add(v)
        return out

    def marked_outside(self, name: str, nets: list[Net]) -> bool:
        """Whether every record of `name` outside `nets` is an A record this job marked."""
        return all(t == "A" and c == COMMENT for t, v, c in self.recs.get(name, []) if network_of(v) not in nets or t != "A")

    def is_marked(self, name: str) -> bool:
        rs = self.recs.get(name, [])
        return bool(rs) and all(t == "A" and c == COMMENT for t, _, c in rs)

    def name_for_ip(self, ip: str) -> str | None:
        names = sorted((n for n, rs in self.recs.items() if any(t == "A" and v == ip for t, v, _ in rs)),
                       key=lambda n: (len(n), n))
        return names[0] if names else None


def hand_names(rows: list[Row], zone: Zone) -> tuple[dict[str, str], list[str]]:
    """Name -> address for hand rows; a name several rows share goes to the one DNS already has."""
    by_name: dict[str, list[str]] = defaultdict(list)
    for r in rows:
        if row_kind(r.description)[0] == "hand":
            name = sanitize(r.hostname)
            if name:
                by_name[name].append(r.ip)
    want: dict[str, str] = {}
    dups: list[str] = []
    for name, ips in sorted(by_name.items()):
        if len(set(ips)) == 1:
            want[name] = ips[0]
            continue
        dups.append(name)
        current = zone.a(name) & set(ips)
        if len(current) == 1:
            want[name] = current.pop()
    return want, dups


def plan_hand_dns(want: dict[str, str], zone: Zone,
                  add_only: bool = False) -> tuple[dict[str, str], dict[str, set[str]], list[str]]:
    """(writes, deletes, conflicts) for hand-row and registry names outside the site ranges."""
    writes: dict[str, str] = {}
    conflicts: list[str] = []
    for name, ip in sorted(want.items()):
        rs = zone.recs.get(name, [])
        if not rs:
            writes[name] = ip
        elif zone.a(name) == {ip} and all(t == "A" for t, _, _ in rs):
            if not zone.is_marked(name):
                writes[name] = ip  # adopt: rewrite with the comment
        elif zone.is_marked(name):
            writes[name] = ip
        else:
            conflicts.append(name)
    deletes = {} if add_only else {n: ips for n, ips in zone.marked_a().items() if n not in want}
    return writes, deletes, conflicts


# --- the device registry's names ----------------------------------------------

REGISTRY_HEADER = ["name", "site", "ip", "macs"]
TAILNET = "100.64.0.0/10"


@dataclass(frozen=True)
class RegistryName:
    """One row of GET /api/registry/names: a named device at its last-seen site."""
    name: str
    site: str
    ip: str
    macs: tuple[str, ...]


def parse_registry_names(text: str) -> list[RegistryName]:
    """The registry's TSV (header name, site, ip, macs). A row whose name is not
    a DNS label or whose address is not IPv4 is dropped; a missing header raises."""
    lines = text.splitlines()
    if not lines or lines[0].split("\t") != REGISTRY_HEADER:
        raise ValueError(f"registry: unexpected header {lines[0][:80] if lines else ''!r}")
    out = []
    for line in lines[1:]:
        parts = line.split("\t")
        if len(parts) != 4:
            continue
        name, site, ip, macs = parts
        if sanitize(name) != name:
            continue
        try:
            if ipaddress.ip_address(ip).version != 4:
                continue
        except ValueError:
            continue
        out.append(RegistryName(name=name, site=site, ip=ip,
                                macs=tuple(m.lower() for m in macs.split(",") if _MAC_RE.fullmatch(m))))
    return out


def load_registry(env: dict[str, str], fetch: Callable[[str, str], str]) -> tuple[list[RegistryName], bool]:
    """(names, failed). Without REGISTRY_URL and REGISTRY_TOKEN, no names and not failed."""
    url, token = env.get("REGISTRY_URL"), env.get("REGISTRY_TOKEN")
    if not url or not token:
        return [], False
    try:
        return parse_registry_names(fetch(f"{url.rstrip('/')}/api/registry/names", token)), False
    except Exception as e:  # the run goes on add-only and fails at the end
        print(f"SOURCE FAILED registry: {e}; DNS passes delete nothing this run")
        return [], True


@dataclass(frozen=True)
class Registry:
    """The registry's names this run, after hand rows took theirs."""
    at_site: dict[str, dict[str, str]]  # OpenWrt site -> name -> address
    outside: dict[str, str]  # name -> address outside the site ranges (Sofia)
    mac_names: dict[str, RegistryName]  # MAC -> its device's entry
    held_by_hand: list[str]
    skipped: list[str]  # address in no range that holds rows

    def names(self) -> set[str]:
        return set(self.outside) | {n for names in self.at_site.values() for n in names}


def merge_registry(entries: list[RegistryName], rows: list[Row]) -> Registry:
    hand = {sanitize(r.hostname) for r in rows if row_kind(r.description)[0] == "hand"} - {None}
    at_site: dict[str, dict[str, str]] = {}
    outside: dict[str, str] = {}
    mac_names: dict[str, RegistryName] = {}
    held, skipped = [], []
    for e in entries:
        net = network_of(e.ip)
        if e.name in hand:
            held.append(e.name)
            continue
        if net is None or net.cidr == TAILNET:
            skipped.append(e.name)
            continue
        if net.publish:
            at_site.setdefault(net.publish, {})[e.name] = e.ip
        else:
            outside[e.name] = e.ip
        for mac in e.macs:
            mac_names.setdefault(mac, e)
    return Registry(at_site, outside, mac_names, held, skipped)


def registry_name_for(registry: Registry, mac: str, ip: str) -> str | None:
    """The registry name for `mac` when the registry places its device in the network of `ip`."""
    e = registry.mac_names.get(mac)
    return e.name if e and network_of(e.ip) == network_of(ip) else None


def site_lease_names(leases: list[Lease], curated: dict[str, str], taken: set[str], site: str,
                     registry: Registry) -> dict[str, str | None]:
    """assign_names for the leases the registry does not know; its devices get the registry
    name where it was last seen (no site suffix) and no name elsewhere."""
    names = assign_names([lease for lease in leases if lease.mac not in registry.mac_names], curated, taken, site)
    for lease in leases:
        if lease.mac in registry.mac_names:
            names[lease.mac] = registry_name_for(registry, lease.mac, lease.ip)
    return names


def site_desired(fixed: dict[str, str], registry_at: dict[str, str], site_rows: list[Row], zone: Zone,
                 nets: list[Net]) -> tuple[dict[str, str], set[str]]:
    """(desired name -> address, names held outside the site) for one OpenWrt site:
    hand rows, then registry names, then the newest row per name. A registry name
    whose only records elsewhere are this job's (it moved here) is no clash."""
    desired = dict(fixed)
    for name, ip in registry_at.items():
        desired.setdefault(name, ip)
    for r in sorted(site_rows, key=lambda r: r.last_seen, reverse=True):
        if r.hostname:
            desired.setdefault(r.hostname.lower(), r.ip)
    clash = {n for n in set(desired) & zone.names_outside(nets)
             if not (n in registry_at and zone.marked_outside(n, nets))}
    for n in clash:
        desired.pop(n)
    return desired, clash


def site_ptrs(desired: dict[str, str], fixed: dict[str, str], registry_at: dict[str, str], net: Net) -> dict[str, str]:
    """PTRs for a site net: a hand row's name wins its address, then a registry name, then a lease name."""
    out = name_ptrs(desired, net)
    out.update(name_ptrs({n: ip for n, ip in registry_at.items() if desired.get(n) == ip}, net))
    out.update(name_ptrs({n: ip for n, ip in fixed.items() if desired.get(n) == ip}, net))
    return out


def outside_want(hand_want: dict[str, str], claimed: set[str], registry_outside: dict[str, str]) -> dict[str, str]:
    """Names to publish outside the site ranges: hand rows, then registry names (Sofia)."""
    want = {n: ip for n, ip in hand_want.items() if n not in claimed}
    for name, ip in registry_outside.items():
        want.setdefault(name, ip)
    return want


def merged_row_ptrs(rows: list[Row], registry_outside: dict[str, str], net: Net) -> dict[str, str]:
    """row_ptrs, with a registry name ahead of a lease row's name and a hand row's ahead of both."""
    out = row_ptrs([r for r in rows if row_kind(r.description)[0] != "hand"], net)
    out.update(name_ptrs(registry_outside, net))
    out.update(row_ptrs([r for r in rows if row_kind(r.description)[0] == "hand"], net))
    return out


# --- I/O -----------------------------------------------------------------------


class Technitium:
    def __init__(self, url: str, token: str | None, user: str, password: str, dry_run: bool):
        self.url = url.rstrip("/")
        self.dry_run = dry_run
        self.token = token or self._call("/api/user/login", {"user": user, "pass": password})["token"]

    def _call(self, path: str, params: dict[str, str]) -> dict:
        req = urllib.request.Request(f"{self.url}{path}", data=urllib.parse.urlencode(params).encode(), method="POST")
        with urllib.request.urlopen(req, timeout=20) as resp:
            body = json.load(resp)
        # Technitium answers HTTP 200 for failures too; the outcome is "status".
        if body.get("status") != "ok":
            raise RuntimeError(f"technitium {path}: {json.dumps(body)[:300]}")
        return body.get("response", {})

    def call(self, path: str, **params: str) -> dict:
        return self._call(path, {"token": self.token, **params})

    def write(self, path: str, **params: str) -> None:
        if self.dry_run:
            print(f"    DRY-RUN {path} {params}")
            return
        self.call(path, **params)

    def zone(self, zone: str) -> Zone:
        z = Zone()
        suffix = "." + zone
        for rec in self.call("/api/zones/records/get", domain=zone, zone=zone, listZone="true")["records"]:
            fqdn = rec["name"].lower().rstrip(".")
            if not fqdn.endswith(suffix):
                continue
            label = fqdn[: -len(suffix)]
            rd = rec.get("rData", {})
            value = rd.get("ipAddress") or rd.get("cname") or rd.get("ptrName") or json.dumps(rd, sort_keys=True)
            z.add(label, rec["type"], value, rec.get("comments") or "")
        return z

    def ptrs(self, zone: str) -> dict[str, set[str]]:
        out: dict[str, set[str]] = {}
        for rec in self.call("/api/zones/records/get", domain=zone, zone=zone, listZone="true")["records"]:
            if rec["type"] == "PTR":
                out.setdefault(rec["name"].lower(), set()).add(rec["rData"]["ptrName"].lower())
        return out

    def zones(self) -> set[str]:
        return {z["name"] for z in self.call("/api/zones/list")["zones"]}


def http_json(url: str, headers: dict[str, str], ctx: ssl.SSLContext | None = None) -> dict:
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=20, context=ctx) as resp:
        return json.load(resp)


def fetch_registry(url: str, token: str) -> str:
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
    with urllib.request.urlopen(req, timeout=20) as resp:
        return resp.read().decode()


def read_text(path: str) -> str:
    with open(path) as f:
        return f.read()


class SiteOffline(RuntimeError):
    """The site router did not answer SSH nor ping from the firewall (fetch_sources.sh wrote ---OFFLINE---)."""


def read_openwrt(site: str, data: str) -> tuple[list[Lease], list[Host], list[tuple[str, str]]]:
    parts = split_sections(data)
    if "OFFLINE" in parts:
        raise SiteOffline(f"{site}: router does not answer ping from the firewall (site offline)")
    if "UCI" not in parts or "ARP" not in parts:
        raise RuntimeError(f"{site}: no data from the router (tunnel or SSH down)")
    return parse_leases(parts[""]), parse_uci_hosts(parts["UCI"]), parse_proc_arp(parts["ARP"])


def read_flint(data: str) -> Flint:
    parts = split_sections(data)
    if "FDB" not in parts or "WIFI" not in parts:
        raise RuntimeError(f"{FLINT}: no data from the router (SSH down, or the key's pinned command changed)")
    leases, hosts, arp = read_openwrt(FLINT, data)
    radios, assoc = parse_wifi(parts["WIFI"])
    return Flint(leases, hosts, arp, parse_fdb(parts["FDB"]), radios, assoc)


def read_k8s() -> tuple[list[tuple[str, str, str]], dict]:
    """(ip, kind, detail) for node InternalIPs and LoadBalancer addresses, and the raw node list."""
    dump = os.environ.get("K8S_DUMP_DIR")
    if dump:  # a dry run off the cluster: `kubectl get nodes/services -A -o json` saved as files
        nodes = json.loads(read_text(f"{dump}/nodes.json"))
        services = json.loads(read_text(f"{dump}/services.json"))
    else:
        # The address kubelet injects, not kubernetes.default.svc: Kyverno sets
        # ndots:2 and Alpine's resolver then never tries the search domains.
        base = f"https://{os.environ['KUBERNETES_SERVICE_HOST']}:{os.environ.get('KUBERNETES_SERVICE_PORT', '443')}"
        sa = "/var/run/secrets/kubernetes.io/serviceaccount"
        headers = {"Authorization": f"Bearer {read_text(sa + '/token').strip()}"}
        ctx = ssl.create_default_context(cafile=sa + "/ca.crt")
        nodes = http_json(f"{base}/api/v1/nodes", headers, ctx)
        services = http_json(f"{base}/api/v1/services", headers, ctx)
    out = []
    for node in nodes["items"]:
        for addr in node["status"].get("addresses", []):
            if addr["type"] == "InternalIP" and network_of(addr["address"]):
                out.append((addr["address"], "node", node["metadata"]["name"]))
    lbs: dict[str, list[str]] = defaultdict(list)
    for svc in services["items"]:
        if svc["spec"].get("type") != "LoadBalancer":
            continue
        for ing in (svc.get("status", {}).get("loadBalancer", {}).get("ingress") or []):
            if ing.get("ip") and network_of(ing["ip"]):
                lbs[ing["ip"]].append(f"{svc['metadata']['namespace']}/{svc['metadata']['name']}")
    for ip, svcs in lbs.items():
        svcs.sort()
        detail = svcs[0] + (f" +{len(svcs) - 1}" if len(svcs) > 1 else "")
        out.append((ip, "lb", detail))
    return out, nodes


def read_headscale(url: str, key: str) -> list[tuple[str, str]]:
    nodes = http_json(f"{url.rstrip('/')}/api/v1/node", {"Authorization": f"Bearer {key}"})["nodes"]
    return [(ip, n.get("givenName") or n.get("name") or "") for n in nodes
            for ip in n.get("ipAddresses", []) if ":" not in ip and network_of(ip)]


def desc(text: str) -> str:
    return f"-- {text} --"[:64]


# Runs start from the CronJob (daily) and from the device registry when what it
# serves changed. Forbid covers only the CronJob's own Jobs, so each run waits
# here for the one before it; a run takes about 30 s, the Job deadline is 900 s.
RUN_LOCK = "phpipam-import"
RUN_LOCK_WAIT = 600


def take_run_lock(cur) -> bool:
    """Wait for any other run to finish; False when it took longer than RUN_LOCK_WAIT."""
    cur.execute("SELECT GET_LOCK(%s, %s)", (RUN_LOCK, RUN_LOCK_WAIT))
    row = cur.fetchone()
    return bool(row) and row[0] == 1


def main() -> int:
    import pymysql  # in the job image only; the tests never need it

    dry_run = os.environ.get("DRY_RUN") == "1"
    src_dir = os.environ["SOURCE_DIR"]
    db = pymysql.connect(
        host=os.environ["DB_HOST"], port=int(os.environ.get("DB_PORT", "3306")), user=os.environ["DB_USER"],
        password=os.environ["DB_PASS"], database=os.environ["DB_NAME"],
        # TLS without verification: dbaas serves a self-signed certificate, and
        # MySQL 8.4's caching_sha2_password needs TLS for a full login.
        ssl={"check_hostname": False}, autocommit=False,
    )
    cur = db.cursor()
    # Before every read, so a run that waited reads what changed meanwhile.
    if not take_run_lock(cur):
        print(f"another run held the {RUN_LOCK} lock for {RUN_LOCK_WAIT} s; not starting")
        return 1
    now = dt.datetime.now().replace(microsecond=0)
    failed: set[str] = set()
    offline: set[str] = set()  # failed sites whose router is offline; their <Site>TunnelDown alert reports it
    obs_raw: list[tuple[str, str, str, str, str | None, str | None, str, int]] = []
    # (ip, kind, mac, desc, reserved_name, lease_name, source, tier)

    tech = Technitium(os.environ["TECH_URL"], os.environ.get("TECH_API_TOKEN"),
                      os.environ.get("TECH_USER", "admin"), os.environ.get("TECH_PASS", ""), dry_run)
    zone = tech.zone(ZONE)

    site_leases: dict[str, list[Lease]] = {}
    site_curated: dict[str, dict[str, str]] = {}
    for site in SITES:
        try:
            leases, hosts, arp = read_openwrt(site, read_text(f"{src_dir}/{site}.txt"))
        except SiteOffline as e:  # rows kept as for a failed source, but the run does not fail
            print(f"SITE OFFLINE {site}: {e}; its tunnel alert reports it")
            failed.add(site)
            offline.add(site)
            continue
        except Exception as e:  # one site down must not stop the others
            print(f"SOURCE FAILED {site}: {e}")
            failed.add(site)
            continue
        site_leases[site] = leases
        site_curated[site] = curated_names(hosts)
        leased = {l.mac for l in leases}
        for l in leases:
            obs_raw.append((l.ip, "dynamic", l.mac, desc(f"dhcp {site}"), None, None, site, 1))
        for h in hosts:
            if h.ip and network_of(h.ip):
                obs_raw.append((h.ip, "declared", h.mac, desc(f"reservation {site}"), h.name, None, site, 0))
        for ip, mac in arp:
            if mac not in leased:
                obs_raw.append((ip, "dynamic", mac, desc(f"arp {site}"), None, None, site, 2))
        for ip in SITE_ROUTERS[site]:
            obs_raw.append((ip, "declared", "", desc(f"interface {site}"), None, None, site, 0))
        print(f"source {site}: {len(leases)} leases, {len(hosts)} static, {len(arp)} ARP")

    # The Flint goes before OPNsense: for an address both see in ARP, its row
    # then says sofia-flint, the source that also knows the port.
    flint_links: dict[str, str] = {}
    try:
        flint = read_flint(read_text(f"{src_dir}/{FLINT}.txt"))
        curated = curated_names(flint.hosts)
        leased = {lease.mac for lease in flint.leases}
        for lease in flint.leases:
            obs_raw.append((lease.ip, "dynamic", lease.mac, desc(f"dhcp {FLINT}"), curated.get(lease.mac),
                            lease.hostname, FLINT, 1))
        for h in flint.hosts:
            if h.ip and network_of(h.ip):
                obs_raw.append((h.ip, "declared", h.mac, desc(f"reservation {FLINT}"), h.name, None, FLINT, 0))
        for ip, mac in flint.arp:
            if mac not in leased:
                obs_raw.append((ip, "dynamic", mac, desc(f"arp {FLINT}"), None, None, FLINT, 2))
        for ip in SITE_ROUTERS[FLINT]:
            obs_raw.append((ip, "declared", "", desc(f"interface {FLINT}"), None, None, FLINT, 0))
        flint_links = flint.links()
        print(f"source {FLINT}: {len(flint.leases)} leases, {len(flint.hosts)} reservations, {len(flint.arp)} ARP,"
              f" {len(flint_links)} ports or SSIDs")
    except Exception as e:
        print(f"SOURCE FAILED {FLINT}: {e}")
        failed.add(FLINT)

    try:
        parts = split_sections(read_text(f"{src_dir}/sofia.txt"))
        for key in ("KEA_LEASES", "KEA_CONF", "ARP", "WG"):
            if key not in parts:
                raise RuntimeError(f"no {key} section (pfSense SSH failed)")
        leases = parse_kea_leases(parts["KEA_LEASES"], time.time())
        res = parse_kea_reservations(parts["KEA_CONF"])
        arp = parse_bsd_arp(parts["ARP"])
        wg = parse_wg_allowed_ips(parts["WG"])
        leased = {l.mac for l in leases}
        for l in leases:
            obs_raw.append((l.ip, "dynamic", l.mac, desc("dhcp sofia"), None, l.hostname, "sofia", 1))
        for h in res:
            obs_raw.append((h.ip, "declared", h.mac, desc("reservation sofia"), h.name, None, "sofia", 0))
        for ip, mac, own in arp:
            if own:
                obs_raw.append((ip, "declared", mac, desc("interface sofia"), None, None, "sofia", 0))
            elif mac not in leased:
                obs_raw.append((ip, "dynamic", mac, desc("arp sofia"), None, None, "sofia", 2))
        for ip, routes in wg:
            obs_raw.append((ip, "declared", "", desc(f"wireguard peer {routes}".strip()), None, None, "sofia", 0))
        for ip in SITE_ROUTERS["sofia"]:
            obs_raw.append((ip, "declared", "", desc("interface sofia"), None, None, "sofia", 0))
        print(f"source sofia: {len(leases)} Kea leases, {len(res)} reservations, {len(arp)} ARP, {len(wg)} WireGuard peers")
    except Exception as e:
        print(f"SOURCE FAILED sofia: {e}")
        failed.add("sofia")

    k8s_nodes: dict | None = None
    try:
        k8s, k8s_nodes = read_k8s()
        for ip, kind, detail in k8s:
            if kind == "node":
                obs_raw.append((ip, "declared", "", desc("k8s node"), detail, None, "k8s", 0))
            else:
                obs_raw.append((ip, "declared", "", desc(f"k8s lb {detail}"), None, None, "k8s", 0))
        print(f"source k8s: {len(k8s)} addresses")
    except Exception as e:
        print(f"SOURCE FAILED k8s: {e}")
        failed.add("k8s")

    try:
        hs = read_headscale(os.environ["HEADSCALE_URL"], os.environ["HEADSCALE_API_KEY"])
        for ip, name in hs:
            obs_raw.append((ip, "declared", "", desc("headscale"), name, None, "headscale", 0))
        print(f"source headscale: {len(hs)} nodes")
    except Exception as e:
        print(f"SOURCE FAILED headscale: {e}")
        failed.add("headscale")

    for ip, (name, note) in STATIC_HOSTS.items():
        obs_raw.append((ip, "declared", "", desc(f"static {note}"), name, None, "static", 0))

    registry_entries, add_only = load_registry(dict(os.environ), fetch_registry)
    if add_only:
        failed.add("registry")
    elif os.environ.get("REGISTRY_URL"):
        print(f"source registry: {len(registry_entries)} names")

    subnet_ids = ensure_layout(cur, db, dry_run)

    def load_rows() -> list[Row]:
        cur.execute(
            "SELECT id, ip_addr, subnetId, COALESCE(mac,''), COALESCE(hostname,''),"
            " COALESCE(description,''), lastSeen FROM ipaddresses WHERE subnetId IN %s",
            (tuple(i for i in subnet_ids.values() if i > 0) or (-1,),),
        )
        return [Row(int(r[0]), ip_from_db(r[1]), int(r[2]), r[3].lower(), r[4], r[5], r[6] or dt.datetime(1970, 1, 1))
                for r in cur.fetchall()]

    rows = load_rows()

    # --- names for the OpenWrt sites (London rules), site by site ------------
    hand_rows = [r for r in rows if row_kind(r.description)[0] == "hand"]
    registry = merge_registry(registry_entries, rows)
    for name in registry.held_by_hand:
        print(f"  WARN registry name {name!r} is a hand row's; the hand row keeps it")
    for name in registry.skipped:
        print(f"  WARN registry name {name!r} has an address in no tracked range; not published")
    site_nets = {s: [n for n in NETWORKS if n.publish == s] for s in SITES}
    all_site_nets = [n for n in NETWORKS if n.publish]
    # Registry names first, so no lease takes one, then names given to earlier
    # sites in this run.
    claimed: set[str] = set(registry.names())
    site_names: dict[str, dict[str, str | None]] = {}
    site_fixed: dict[str, dict[str, str]] = {}
    for site in SITES:
        fixed = {sanitize(r.hostname): r.ip for r in hand_rows
                 if sanitize(r.hostname) and network_of(r.ip) in site_nets[site]}
        site_fixed[site] = fixed
        if site in failed:
            continue
        others = {sanitize(r.hostname) for r in hand_rows if sanitize(r.hostname)} - set(fixed)
        taken = zone.names_outside(site_nets[site]) | set(fixed) | others | claimed
        names = site_lease_names(site_leases[site], site_curated[site], taken, site, registry)
        site_names[site] = names
        claimed |= {n for n in names.values() if n}

    # --- one observation per address, with its name ----------------------------
    seen: list[Obs] = []
    for ip, kind, mac, d, reserved, leased_name, source, tier in obs_raw:
        net = network_of(ip)
        sid = subnet_ids.get(net.cidr, -1) if net else -1
        if source in site_names and mac in site_names[source]:
            # A leased device at an OpenWrt site: the London rules decided its
            # name, whether this observation is its lease or its static lease.
            name = site_names[source][mac]
        elif mac in registry.mac_names:
            # A registry device is named where the registry last saw it, and
            # nowhere else (inventory.names-from-registry).
            name = registry_name_for(registry, mac, ip)
        elif net and net.publish:
            name = sanitize(reserved)
        else:
            name = pick_name(reserved, leased_name, zone.name_for_ip(ip))
        seen.append(Obs(ip=ip, subnet_id=sid, kind=kind, mac=mac, name=name, desc=d, source=source, tier=tier))

    plan = plan_rows(seen, rows, now, failed)
    for o in plan.skipped:
        print(f"  hand row holds {o.ip} (seen as {o.desc} {o.mac} {o.name or '-'})")
    print(f"phpIPAM: {len(plan.inserts)} new, {len(plan.updates)} seen, {len(plan.deletes)} removed,"
          f" {len(plan.skipped)} held by hand rows")
    for rid in plan.deletes:
        r = next(r for r in rows if r.id == rid)
        print(f"  remove {r.ip} {r.hostname or '-'} ({r.description})")
    if not dry_run:
        if plan.deletes:
            cur.execute("DELETE FROM ipaddresses WHERE id IN %s", (tuple(plan.deletes),))
        # (ip_addr, subnetId) is unique, so two rows swapping addresses would
        # collide mid-update. Park every updated row on a NULL subnet first.
        if plan.updates:
            cur.execute("UPDATE ipaddresses SET subnetId=NULL WHERE id IN %s",
                        (tuple(rid for rid, _ in plan.updates),))
        for rid, o in plan.updates:
            cur.execute(
                "UPDATE ipaddresses SET ip_addr=%s, subnetId=%s, hostname=%s, mac=%s,"
                " description=%s, lastSeen=%s WHERE id=%s",
                (ip_to_db(o.ip), o.subnet_id, o.name or "", o.mac or None, o.desc, now, rid),
            )
        for o in plan.inserts:
            cur.execute(
                "INSERT INTO ipaddresses (ip_addr, subnetId, hostname, mac, description, lastSeen)"
                " VALUES (%s, %s, %s, %s, %s, %s)",
                (ip_to_db(o.ip), o.subnet_id, o.name or "", o.mac or None, o.desc, now),
            )
        db.commit()
        rows = load_rows()
    else:
        rows = apply_plan_in_memory(rows, plan, now)

    # --- DNS: OpenWrt site leases ---------------------------------------------------
    zones = tech.zones()
    for site in SITES:
        if site in failed:
            print(f"DNS {site}: skipped, source failed")
            continue
        nets = site_nets[site]
        site_rows = [r for r in rows if network_of(r.ip) in nets and row_kind(r.description)[1] == site]
        registry_at = registry.at_site.get(site, {})
        desired, clash = site_desired(site_fixed[site], registry_at, site_rows, zone, nets)
        if clash:
            print(f"  WARN {site}: names held outside the site, not written: {sorted(clash)}")
        upserts, deletes = plan_dns(desired, zone.a_into(nets), add_only=add_only)
        for name, ip in sorted(upserts.items()):
            print(f"  A {name} -> {ip}")
            tech.write("/api/zones/records/add", domain=f"{name}.{ZONE}", zone=ZONE, type="A",
                       ipAddress=ip, overwrite="true", ttl=str(TTL))
            zone.set_a(name, ip)
        for name, ips in sorted(deletes.items()):
            for ip in sorted(ips):
                print(f"  A {name} -> {ip} removed")
                tech.write("/api/zones/records/delete", domain=f"{name}.{ZONE}", zone=ZONE, type="A", ipAddress=ip)
                zone.delete_a(name, ip)
        print(f"DNS {site}: {len(upserts)} written, {len(deletes)} removed, {len(desired) - len(upserts)} unchanged")
        for net in nets:
            if net.reverse_zone:
                sync_ptrs(tech, zones, net.reverse_zone, site_ptrs(desired, site_fixed[site], registry_at, net),
                          add_only=add_only)

    # --- DNS: hand rows and registry names outside the site ranges (Sofia) ----------
    outside = [r for r in rows if network_of(r.ip) and not network_of(r.ip).publish
               and network_of(r.ip).cidr != "100.64.0.0/10"]
    want, dups = hand_names(outside, zone)
    for name in dups:
        print(f"  WARN hand rows share the name {name!r}: {'published once' if name in want else 'not published'}")
    want = outside_want(want, claimed, registry.outside)
    writes, deletes, conflicts = plan_hand_dns(want, zone, add_only=add_only)
    for name in conflicts:
        print(f"  WARN name {name!r} ({want[name]}) is held elsewhere in DNS ({sorted(zone.a(name)) or 'non-A'}); not published")
    for name, ip in sorted(writes.items()):
        print(f"  A {name} -> {ip} ({'registry' if name in registry.outside else 'hand row'})")
        tech.write("/api/zones/records/add", domain=f"{name}.{ZONE}", zone=ZONE, type="A",
                   ipAddress=ip, overwrite="true", ttl=str(TTL), comments=COMMENT)
        zone.set_a(name, ip, COMMENT)
    for name, ips in sorted(deletes.items()):
        for ip in sorted(ips):
            print(f"  A {name} -> {ip} removed (hand row or registry name gone)")
            tech.write("/api/zones/records/delete", domain=f"{name}.{ZONE}", zone=ZONE, type="A", ipAddress=ip)
            zone.delete_a(name, ip)
    print(f"DNS hand rows and registry: {len(writes)} written, {len(deletes)} removed, {len(conflicts)} conflicts")

    # --- DNS: reverse names for subnets with no published forward names ----------
    # The Sofia home LAN: each named row, lease or hand row, names its address,
    # and a registry name beats a lease row's.
    for net in NETWORKS:
        if net.reverse_zone and not net.publish:
            sync_ptrs(tech, zones, net.reverse_zone, merged_row_ptrs(rows, registry.outside, net), add_only=add_only)

    # --- where each Sofia home address is connected: port or SSID --------------
    # Live state like lastSeen, so it is kept current on hand rows too; a row
    # the Flint no longer sees keeps its last port.
    if flint_links:
        cur.execute("SELECT id, ip_addr, port FROM ipaddresses WHERE subnetId IN %s",
                    (tuple(i for i in subnet_ids.values() if i > 0) or (-1,),))
        changes = plan_ports([(int(r[0]), ip_from_db(r[1]), r[2]) for r in cur.fetchall()], flint_links)
        print(f"ports: {len(changes)} changed")
        for rid, port in changes:
            if dry_run:
                print(f"    DRY-RUN row {rid} port {port!r}")
            else:
                cur.execute("UPDATE ipaddresses SET port=%s WHERE id=%s", (port, rid))
        if not dry_run:
            db.commit()

    # --- extra inventory data: MAC, vendor, model, OS, state, Devices ---------------
    import phpipam_enrich  # next to this file in the ConfigMap

    seen_mac_by_ip: dict[str, str] = {}
    for o in sorted(seen, key=lambda o: o.tier):
        if o.mac:
            seen_mac_by_ip.setdefault(o.ip, o.mac)
    enrich_failed = phpipam_enrich.run(
        cur, db, subnet_ids=[i for i in subnet_ids.values() if i > 0], seen_mac_by_ip=seen_mac_by_ip,
        # A reservation or a static row is listed whether or not its device is up, so it does not count as seen.
        seen_ips={o.ip for o in seen if not o.desc.startswith(("-- reservation", "-- static"))}, k8s_nodes=k8s_nodes, env=dict(os.environ), now=now, dry_run=dry_run,
    )
    if enrich_failed:
        # Enrichment owns no rows, so a missing source only leaves its fields stale.
        print(f"enrichment sources skipped this run: {enrich_failed}")

    if offline:
        print(f"OFFLINE sites: {sorted(offline)}; their rows were left as they were")
    if failed - offline:
        print(f"FAILED sources: {sorted(failed - offline)}; their rows were left as they were")
        return 1
    return 0


def apply_plan_in_memory(rows: list[Row], plan: RowPlan, now: dt.datetime) -> list[Row]:
    """The rows a real run would leave, for DRY_RUN's DNS preview."""
    out = [r for r in rows if r.id not in plan.deletes]
    upd = dict(plan.updates)
    out = [Row(r.id, upd[r.id].ip, upd[r.id].subnet_id, upd[r.id].mac, upd[r.id].name or "", upd[r.id].desc, now)
           if r.id in upd else r for r in out]
    out += [Row(-1 - i, o.ip, o.subnet_id, o.mac, o.name or "", o.desc, now) for i, o in enumerate(plan.inserts)]
    return out


def sync_ptrs(tech: Technitium, zones: set[str], rev: str, want: dict[str, str], add_only: bool = False) -> None:
    """Make the PTR records of reverse zone `rev` exactly `want` (owner -> target); add_only deletes nothing."""
    if rev not in zones:
        print(f"  creating reverse zone {rev}")
        tech.write("/api/zones/create", zone=rev, type="Primary", catalog=CATALOG)
        current: dict[str, set[str]] = {}
    else:
        current = tech.ptrs(rev)
    up, dele = plan_dns(want, current, add_only)
    for owner, target in sorted(up.items()):
        tech.write("/api/zones/records/add", domain=owner, zone=rev, type="PTR", ptrName=target,
                   overwrite="true", ttl=str(TTL))
    for owner, targets in sorted(dele.items()):
        for target in targets:
            tech.write("/api/zones/records/delete", domain=owner, zone=rev, type="PTR", ptrName=target)
    print(f"  PTR {rev}: {len(up)} written, {len(dele)} removed")


def section_of(n: Net) -> str:
    """The phpIPAM section a network belongs in: its Site's, or the root for the tailnet."""
    return n.location or ROOT_SECTION


def location_coordinates(rows: list[tuple]) -> list[tuple[int, str, str]]:
    """(id, lat, long) for each known site whose phpIPAM row has no coordinates."""
    return [(int(i), *LOCATIONS[name]) for i, name, lat, lng in rows
            if name in LOCATIONS and not (lat or lng)]


def ensure_layout(cur, db, dry_run: bool) -> dict[str, int]:
    """Subnets, locations, VLANs and API apps as NETWORKS and API_APPS describe them; returns CIDR -> subnet id."""
    # First: ALTER TABLE commits implicitly, so it runs before any other write.
    has_kind = ensure_custom_fields(cur, dry_run)
    sections = ensure_sections(cur, dry_run)
    cur.execute("SELECT id, name FROM locations")
    locations = {name: int(i) for i, name in cur.fetchall()}
    for name in LOCATIONS:
        if name not in locations:
            print(f"  creating location {name}")
            if not dry_run:
                cur.execute("INSERT INTO locations (name, description) VALUES (%s, %s)", (name, "site"))
                locations[name] = int(cur.lastrowid)
    cur.execute("SELECT id, name, lat, `long` FROM locations")
    for lid, lat, lng in location_coordinates(cur.fetchall()):
        print(f"  location {lid}: coordinates {lat},{lng}")
        if not dry_run:
            cur.execute("UPDATE locations SET lat=%s, `long`=%s WHERE id=%s", (lat, lng, lid))
    cur.execute("SELECT vlanId, number, name FROM vlans")
    vlans_rows = cur.fetchall()
    vlans = {int(num): int(vid) for vid, num, _ in vlans_rows}
    for vid, num, name in vlans_rows:
        if (int(num), name) in DEMO_VLANS:
            cur.execute("SELECT COUNT(*) FROM subnets WHERE vlanId=%s", (vid,))
            if cur.fetchone()[0] == 0:
                print(f"  removing demo VLAN {num} {name}")
                if not dry_run:
                    cur.execute("DELETE FROM vlans WHERE vlanId=%s", (vid,))
    for num, name in VLANS.items():
        if num not in vlans:
            print(f"  creating VLAN {num} {name}")
            if not dry_run:
                cur.execute("INSERT INTO vlans (domainId, name, number, description) VALUES (1, %s, %s, %s)",
                            (name, num, "Sofia"))
                vlans[num] = int(cur.lastrowid)
    ids: dict[str, int] = {}
    for n in NETWORKS:
        net = ipaddress.ip_network(n.cidr)
        # A dry run before the field exists reads NULL in its place.
        kind_col = "custom_registry_kind" if has_kind else "NULL"
        cur.execute("SELECT id, sectionId, location, vlanId, masterSubnetId, scanAgent, pingSubnet, discoverSubnet,"
                    f" resolveDNS, {kind_col}"
                    " FROM subnets WHERE subnet=%s AND mask=%s",
                    (str(int(net.network_address)), str(net.prefixlen)))
        hit = cur.fetchone()
        loc = locations.get(n.location) if n.location else None
        vlan = vlans.get(n.vlan) if n.vlan else None
        section = sections[section_of(n)]
        parent = parent_of(n)
        master = ids.get(parent.cidr, 0) if parent else 0
        if not hit:
            print(f"  creating subnet {n.cidr} ({n.description})")
            if dry_run:
                ids[n.cidr] = -1
                continue
            cur.execute(
                "INSERT INTO subnets (subnet, mask, sectionId, description, masterSubnetId, location, vlanId,"
                " showName, pingSubnet, discoverSubnet, resolveDNS, scanAgent, isFolder, custom_registry_kind)"
                " VALUES (%s, %s, %s, %s, %s, %s, %s, 1, 0, 0, 0, 0, 0, %s)",
                (str(int(net.network_address)), str(net.prefixlen), section, n.description, max(master, 0),
                 loc or 0, vlan or 0, n.registry_kind),
            )
            ids[n.cidr] = int(cur.lastrowid)
            continue
        sid = int(hit[0])
        ids[n.cidr] = sid
        want = (section, loc or 0, vlan or 0, max(master, 0), 0, 0, 0, 0, n.registry_kind)
        have = (*(int(x or 0) for x in hit[1:9]), hit[9] or None)
        if have != want:
            print(f"  subnet {n.cidr}: section/location/VLAN/parent/scan flags/registry kind {have} -> {want}")
            if not dry_run:
                cur.execute("UPDATE subnets SET sectionId=%s, location=%s, vlanId=%s, masterSubnetId=%s, scanAgent=0,"
                            " pingSubnet=0, discoverSubnet=0, resolveDNS=0, custom_registry_kind=%s WHERE id=%s",
                            (section, loc or 0, vlan or 0, max(master, 0), n.registry_kind, sid))
    ensure_access(cur, sections, dry_run)
    ensure_api_apps(cur, os.environ.get("WIFI_API_CODE"), dry_run)
    ensure_agent_app(cur, dry_run)
    if not dry_run:
        db.commit()
    return ids


# The agents' app: the devvm phpIPAM MCP (phpipam-mcp-server) sends its code
# in the token header, which phpIPAM accepts only with ssl_code; ssl_token
# wants a user login first and failed every MCP call (infra#366). It reads and
# writes, so permission 3. Its code lives in the owner's MCP settings
# (~/.config/agents/mcp/phpipam.env, Vault secret/workstation/wizard/files),
# not here, so this only puts the mode back and never creates the row or
# touches the code.
AGENT_APP = ("claude", 3, "ssl_code", 0, "Agents' phpIPAM MCP on the devvm, read-write (phpipam-import keeps the mode)")


def ensure_agent_app(cur, dry_run: bool) -> None:
    """The agents' API app back in ssl_code mode with its permission; the code is left as it is."""
    app_id, perms, security, nest, comment = AGENT_APP
    cur.execute("SELECT id, app_permissions, app_security, app_nest_custom_fields, app_comment"
                " FROM api WHERE app_id=%s", (app_id,))
    hit = cur.fetchone()
    if not hit:
        print(f"  API app {app_id}: absent, not created (its code is the MCP's)")
        return
    have = {"permissions": int(hit[1] or 0), "security": hit[2] or "",
            "nest_custom_fields": int(hit[3] or 0), "comment": hit[4] or ""}
    want = {"permissions": perms, "security": security, "nest_custom_fields": nest, "comment": comment}
    changed = [k for k in want if have[k] != want[k]]
    if not changed:
        return
    print(f"  API app {app_id}: {', '.join(changed)} changed")
    if not dry_run:
        cur.execute("UPDATE api SET app_permissions=%s, app_security=%s, app_nest_custom_fields=%s, app_comment=%s"
                    " WHERE id=%s", (perms, security, nest, comment, int(hit[0])))


def ensure_custom_fields(cur, dry_run: bool) -> bool:
    """The subnets.custom_registry_kind custom field; True when the column exists (or a real run just added it).

    phpIPAM treats every extra subnets column as a custom field, and its API
    returns it as a top-level key of each subnet (app_nest_custom_fields 0)."""
    cur.execute("SHOW COLUMNS FROM subnets LIKE 'custom_registry_kind'")
    if cur.fetchone():
        return True
    print("  adding subnet field custom_registry_kind")
    if dry_run:
        return False
    cur.execute("ALTER TABLE subnets ADD COLUMN custom_registry_kind VARCHAR(16) NULL DEFAULT NULL")
    return True


# Read-only API apps: app_id -> (app_permissions, app_security, app_nest_custom_fields, app_comment).
# Permission 1 is read. ssl_code takes the app code as a token header over HTTPS;
# phpIPAM counts X-Forwarded-Proto https as HTTPS (IPAM_TRUST_X_FORWARDED).
API_APPS = {
    "wifi": (1, "ssl_code", 0, "Device registry, read-only (phpipam-import)"),
}


def ensure_api_apps(cur, code: str | None, dry_run: bool) -> None:
    """The API switched on and the wifi app (the device registry's network read) with code; skipped without a code.

    Prints what changes and never the code itself."""
    if not code:
        print("  API app wifi: WIFI_API_CODE unset, left as it is")
        return
    cur.execute("SELECT api FROM settings WHERE id=1")
    hit = cur.fetchone()
    # settings.api is binary(1): pymysql returns b"1".
    if hit and (hit[0].decode() if isinstance(hit[0], bytes) else str(hit[0])) != "1":
        print("  turning the API on")
        if not dry_run:
            cur.execute("UPDATE settings SET api='1' WHERE id=1")
    for app_id, (perms, security, nest, comment) in API_APPS.items():
        cur.execute("SELECT id, app_code, app_permissions, app_security, app_nest_custom_fields, app_comment"
                    " FROM api WHERE app_id=%s", (app_id,))
        hit = cur.fetchone()
        if not hit:
            print(f"  creating API app {app_id} (permission {perms}, {security})")
            if not dry_run:
                cur.execute("INSERT INTO api (app_id, app_code, app_permissions, app_security, app_nest_custom_fields,"
                            " app_comment) VALUES (%s, %s, %s, %s, %s, %s)",
                            (app_id, code, perms, security, nest, comment))
            continue
        have = {"code": hit[1], "permissions": int(hit[2] or 0), "security": hit[3] or "",
                "nest_custom_fields": int(hit[4] or 0), "comment": hit[5] or ""}
        want = {"code": code, "permissions": perms, "security": security,
                "nest_custom_fields": nest, "comment": comment}
        changed = [k for k in want if have[k] != want[k]]
        if not changed:
            continue
        print(f"  API app {app_id}: {', '.join(changed)} changed")
        if not dry_run:
            cur.execute("UPDATE api SET app_code=%s, app_permissions=%s, app_security=%s, app_nest_custom_fields=%s,"
                        " app_comment=%s WHERE id=%s", (code, perms, security, nest, comment, int(hit[0])))


def ensure_sections(cur, dry_run: bool) -> dict[str, int]:
    """The root section and one subsection per Site; returns section name -> id (-1 if not yet made)."""
    cur.execute("SELECT id FROM sections WHERE masterSection=0 ORDER BY id LIMIT 1")
    root = cur.fetchone()[0]
    sections = {ROOT_SECTION: int(root)}
    cur.execute("SELECT id, name FROM sections WHERE masterSection=%s", (root,))
    sections.update({name: int(i) for i, name in cur.fetchall()})
    for site in LOCATIONS:
        if site in sections:
            continue
        print(f"  creating section {site}")
        sections[site] = -1
        if not dry_run:
            # No grants: Admin sees every section, and ensure_access grants each
            # Site's editors their own Site.
            cur.execute("INSERT INTO sections (name, description, masterSection, showVLAN)"
                        " VALUES (%s, %s, %s, 1)", (site, f"Site {site} (phpipam-import)", root))
            sections[site] = int(cur.lastrowid)
    return sections


def ensure_access(cur, sections: dict[str, int], dry_run: bool) -> None:
    """The EDITORS groups, members and grants, Apache authentication on REMOTE_USER, and SHOWN_FIELDS."""
    params = json.dumps({"server_var": "REMOTE_USER"})
    cur.execute("SELECT params FROM usersAuthMethod WHERE id=2 AND type='http'")
    hit = cur.fetchone()
    if hit and (hit[0] or "") != params:
        print(f"  Apache authentication: params {hit[0]!r} -> {params}")
        if not dry_run:
            cur.execute("UPDATE usersAuthMethod SET params=%s WHERE id=2", (params,))
    cur.execute("SELECT IPfilter FROM settings WHERE id=1")
    shown = [f for f in (cur.fetchone()[0] or "").split(";") if f]
    missing = [f for f in SHOWN_FIELDS if f not in shown]
    if missing:
        print(f"  showing address fields {missing}")
        if not dry_run:
            cur.execute("UPDATE settings SET IPfilter=%s WHERE id=1", (";".join(shown + missing),))
    for site, (group, people) in EDITORS.items():
        cur.execute("SELECT g_id FROM userGroups WHERE g_name=%s", (group,))
        hit = cur.fetchone()
        if not hit:
            print(f"  creating group {group}")
            if dry_run:
                continue
            cur.execute("INSERT INTO userGroups (g_name, g_desc) VALUES (%s, %s)",
                        (group, f"read and edit {site} (phpipam-import)"))
            gid = int(cur.lastrowid)
        else:
            gid = int(hit[0])
        cur.execute("SELECT id, permissions FROM sections WHERE id IN (%s, %s)", (sections[ROOT_SECTION], sections[site]))
        targets = [("sections", int(i), perms, 1) for i, perms in cur.fetchall()]
        cur.execute("SELECT s.id, s.permissions FROM subnets s JOIN locations l ON l.id = s.location"
                    " WHERE l.name=%s AND s.sectionId=%s", (site, sections[site]))
        targets += [("subnets", int(i), perms, 2) for i, perms in cur.fetchall()]
        for table, rid, perms, level in targets:
            new = grant(perms, gid, level)
            if new:
                print(f"  {table} {rid}: {group} gets level {level}")
                if not dry_run:
                    cur.execute(f"UPDATE {table} SET permissions=%s WHERE id=%s", (new, rid))
        for username, real_name in people.items():
            cur.execute("SELECT id, `groups` FROM users WHERE username=%s", (username,))
            hit = cur.fetchone()
            if not hit:
                print(f"  creating user {username} (Apache authentication) in {group}")
                if not dry_run:
                    cur.execute("INSERT INTO users (username, authMethod, `groups`, role, real_name, email, passChange)"
                                " VALUES (%s, 2, %s, 'User', %s, %s, 'No')",
                                (username, json.dumps({str(gid): str(gid)}), real_name, username))
                continue
            groups = json.loads(hit[1]) if hit[1] and hit[1] != "null" else {}
            if str(gid) not in groups:
                groups[str(gid)] = str(gid)
                print(f"  adding {username} to {group}")
                if not dry_run:
                    cur.execute("UPDATE users SET `groups`=%s WHERE id=%s", (json.dumps(groups), int(hit[0])))


if __name__ == "__main__":
    sys.exit(main())
