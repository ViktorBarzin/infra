#!/usr/bin/env python3
"""Render the Sofia Flint 4 cutover script from the live TP-Link Archer AX6000.

Reads the AX6000 (192.168.1.1) read-only and writes a POSIX shell script for
the Flint. The script sets the Flint up to take the AX6000's place: same LAN
address and MAC, same WAN MAC, the DHCP pool and its reservations, the static
routes to OPNsense, the port forwards, the Wi-Fi networks, UPnP and DDNS.

The rendered script holds Wi-Fi and DDNS passwords: it is written mode 600 and
must not be committed. It runs on the Flint as

    sh cutover.sh            # stage into /etc/config and commit
    CONFDIR=/tmp/cfg sh cutover.sh   # dry run against a copy of /etc/config

and only commits; nothing is reloaded. The new settings take effect at the
next boot, which is the power cycle in the cutover runbook.

Usage: cutover.py OUT.sh
"""
import json
import os
import re
import subprocess
import sys

import urllib3
from tplinkrouterc6u import TplinkRouterProvider

urllib3.disable_warnings()

# Vaultwarden item holding the AX6000 admin password (Emil's vault).
AX6000_ITEM = os.environ.get("AX6000_ITEM", "879d48a1-d614-4313-84bb-3b1c90560218")
GUEST_NET = "192.168.11.1"  # 192.168.9/24 and 192.168.10/24 are London's
IOT_NET = "192.168.12.1"
CONNTRACK_CONF = "/etc/sysctl.d/90-sofia-conntrack.conf"


def q(s: str) -> str:
    """Single-quote for sh and uci."""
    return "'" + str(s).replace("'", "'\"'\"'") + "'"


def read_ax6000() -> dict:
    pw = subprocess.run(["homelab", "vault", "get", AX6000_ITEM, "--field", "password"],
                        capture_output=True, text=True, check=True).stdout.strip()
    r = TplinkRouterProvider.get_client("https://192.168.1.1", pw, verify_ssl=False)
    r.authorize()
    forms = {
        "lan": ("admin/network?form=lan_ipv4", "read"),
        "wan": ("admin/network?form=wan_ipv4_dynamic", "read"),
        "dhcp": ("admin/dhcps?form=setting", "read"),
        "hosts": ("admin/dhcps?form=reservation", "load"),
        "routes": ("admin/network?form=routes_static", "load"),
        "vs": ("admin/nat?form=vs", "load"),
        "w2": ("admin/wireless?form=wireless_2g", "read"),
        "w5": ("admin/wireless?form=wireless_5g", "read"),
        "g2": ("admin/wireless?form=guest_2g", "read"),
        "g5": ("admin/wireless?form=guest_5g", "read"),
        "guest": ("admin/wireless?form=guest", "read"),
        "ddns": ("admin/ddns?form=noip", "read"),
        "upnp": ("admin/upnp?form=enable", "read"),
        "clone": ("admin/network?form=mac_clone_advanced", "read"),
    }
    out = {}
    try:
        for k, (path, op) in forms.items():
            out[k] = r.request(path, f"operation={op}")
    finally:
        r.logout()
    return out


def mac(s: str) -> str:
    return s.replace("-", ":").upper()


def ports(spec: str) -> str:
    # TP-Link writes ranges as 21115-21117; fw3 wants 21115-21117 too.
    if not re.fullmatch(r"\d+(-\d+)?", spec):
        raise ValueError(f"unexpected port spec {spec!r}")
    return spec


def slug(s: str, used: set) -> str:
    base = re.sub(r"[^a-z0-9]+", "_", s.lower()).strip("_")[:24] or "x"
    name, n = base, 2
    while name in used:
        name, n = f"{base}_{n}", n + 1
    used.add(name)
    return name


def render(ax: dict) -> str:
    L = []
    w = L.append
    lan, wan, dh = ax["lan"], ax["wan"], ax["dhcp"]
    assert lan["ipaddr"] == "192.168.1.1" and lan["mask_type"] == "255.255.255.0", lan
    lan_mac = mac(lan["macaddr"])
    clone = ax["clone"]
    assert clone["mac_clone_type"] == "custom", clone
    wan_mac = mac(clone["mac_custom"])

    w("#!/bin/sh")
    w("# Rendered by scripts/sofia-flint/cutover.py. Holds passwords: do not copy or commit.")
    w("set -eu")
    w('CONFDIR=${CONFDIR:-/etc/config}')
    w('U="uci -c $CONFDIR"')
    w('dev_sec() { $U show network | sed -n "s/^network\\.\\([^.=]*\\)\\.name=\'$1\'$/\\1/p" | head -1; }')
    w('del_prefix() { for s in $($U show "$1" | sed -n "s/^$1\\.\\($2[a-z0-9_]*\\)=.*/\\1/p" | sort -u); do $U delete "$1.$s"; done; }')

    w("\n# LAN: the AX6000's address and MAC, so no client or OPNsense ARP entry goes stale")
    w("$U set network.lan.ipaddr='192.168.1.1'")
    w("$U set network.lan.netmask='255.255.255.0'")
    w("for d in br-lan eth1.1 lan5 lan6 lan7 lan8; do s=$(dev_sec $d); [ -n \"$s\" ] || { echo \"no device $d\"; exit 1; }; "
      f"$U set network.$s.macaddr={q(lan_mac)}; done")

    w("\n# WAN: the ISP sees the cloned MAC and hostname it knows")
    w(f"s=$(dev_sec eth2); [ -n \"$s\" ] || {{ echo 'no device eth2'; exit 1; }}; $U set network.$s.macaddr={q(wan_mac)}")
    w(f"$U set network.wan.hostname={q(wan.get('hostname') or 'OpenWrt')}")
    # The ISP binds the lease to the client ID. GL sends none by default (udhcpc -C), so the ISP saw a
    # second device: it offered another address and never acknowledged it (2026-12-15). Send 01 + MAC.
    w(f"$U set network.wan.clientid={q('01:' + wan_mac.lower())}")
    w("$U set network.wan.peerdns='0'")
    w("$U -q delete network.wan.dns || true")
    for d in (wan["manual_pridns"], wan["manual_snddns"]):
        if d and d != "0.0.0.0":
            w(f"$U add_list network.wan.dns={q(d)}")

    # Hardware NAT (mtkhnat) on. While OPNsense sent the HE 6in4 tunnel (IPv4 protocol 41) from
    # 192.168.1.2 through this NAT, the chip built IPV6_6RD entries that kept that private outer
    # source, and every IPv6 upload stalled after 95-330 KB. Since 2026-12-15 the tunnel ends on
    # the Flint itself (provision.sh, sofia-ipv6.sh), the entries carry the WAN address, and 3 MB
    # IPv6 uploads take 0.5-0.7 s with the chip on. IPv4 downloads: 33 MB/s, 12 MB/s in software.
    w("\n# Hardware NAT on: the HE tunnel ends on this router, so the chip handles it correctly")
    w("$U set mtkhnat.global.enable='1'")

    # GL ships nf_conntrack_max=23768 in /etc/sysctl.d/11-nf-conntrack.conf. On 2026-12-15 the table
    # peaked at 19,733 (83%); when it is full, new connections are dropped. 65536 entries take about
    # 20 MB of the 2 GB. A later file overrides GL's, and sysupgrade.conf keeps it across firmware updates.
    w("\n# Connection table limit 65536 (GL default 23768)")
    w(f"echo 'net.netfilter.nf_conntrack_max=65536' > {CONNTRACK_CONF}")
    w(f"grep -qx {CONNTRACK_CONF} /etc/sysupgrade.conf || echo {CONNTRACK_CONF} >> /etc/sysupgrade.conf")
    w(f"sysctl -p {CONNTRACK_CONF}")

    w(f"\n# Guest and IoT nets off 192.168.9/24 and 192.168.10/24, which route to London")
    w(f"$U set network.guest.ipaddr={q(GUEST_NET)}")
    w(f"$U set network.iot.ipaddr={q(IOT_NET)}")
    w("for s in $($U show firewall | sed -n \"s/^firewall\\.\\(@rule\\[[0-9]*\\]\\)\\.name='Block-LAN-mgmt-guest'$/\\1/p\"); do "
      f"$U set firewall.$s.dest_ip={q(GUEST_NET)}; done")
    w("for s in $($U show firewall | sed -n \"s/^firewall\\.\\(@rule\\[[0-9]*\\]\\)\\.name='Block-LAN-mgmt-iot'$/\\1/p\"); do "
      f"$U set firewall.$s.dest_ip={q(IOT_NET)}; done")

    w("\n# Static routes to the networks behind OPNsense")
    w("del_prefix network sofia_rt_")
    used = set()
    for r in ax["routes"]:
        if r.get("enable") != "on":
            continue
        s = "sofia_rt_" + slug(r["name"], used)
        w(f"$U set network.{s}=route")
        w(f"$U set network.{s}.interface='lan'")
        w(f"$U set network.{s}.target={q(r['target'])}")
        w(f"$U set network.{s}.netmask={q(r['netmask'])}")
        w(f"$U set network.{s}.gateway={q(r['gateway'])}")

    start = int(dh["ipaddr_start"].rsplit(".", 1)[1])
    end = int(dh["ipaddr_end"].rsplit(".", 1)[1])
    w("\n# DHCP pool, lease time and the DNS servers handed out")
    w(f"$U set dhcp.lan.start='{start}'")
    w(f"$U set dhcp.lan.limit='{end - start + 1}'")
    w(f"$U set dhcp.lan.leasetime='{int(dh['leasetime'])}m'")
    w("$U -q delete dhcp.lan.dhcp_option || true")
    dns = ",".join(x for x in (dh["pri_dns"], dh["snd_dns"]) if x and x != "0.0.0.0")
    if dns:
        w(f"$U add_list dhcp.lan.dhcp_option={q('6,' + dns)}")

    w("\n# Address reservations")
    w("del_prefix dhcp sofia_h_")
    used = set()
    seen_mac, seen_ip = set(), set()
    for h in sorted(ax["hosts"], key=lambda h: tuple(int(x) for x in h["ip"].split("."))):
        if h.get("enable") != "on":
            continue
        m, ip = mac(h["mac"]), h["ip"]
        if m in seen_mac or ip in seen_ip:
            raise ValueError(f"duplicate reservation {m} {ip}")
        seen_mac.add(m)
        seen_ip.add(ip)
        label = h.get("comment") or h.get("hostname") or ip
        s = "sofia_h_" + slug(label, used)
        name = re.sub(r"[^A-Za-z0-9-]+", "-", label).strip("-")[:63] or f"h{ip.rsplit('.', 1)[1]}"
        w(f"$U set dhcp.{s}=host")
        w(f"$U set dhcp.{s}.name={q(name)}")
        w(f"$U set dhcp.{s}.mac={q(m)}")
        w(f"$U set dhcp.{s}.ip={q(ip)}")

    w("\n# Port forwards; disabled rules come over disabled")
    w("del_prefix firewall sofia_pf_")
    used = set()
    for v in ax["vs"]:
        s = "sofia_pf_" + slug(v["name"], used)
        proto = {"ALL": "tcp udp", "TCP": "tcp", "UDP": "udp"}[v["protocol"]]
        w(f"$U set firewall.{s}=redirect")
        w(f"$U set firewall.{s}.name={q(v['name'])}")
        w(f"$U set firewall.{s}.target='DNAT'")
        w(f"$U set firewall.{s}.src='wan'")
        w(f"$U set firewall.{s}.dest='lan'")
        w(f"$U set firewall.{s}.proto={q(proto)}")
        w(f"$U set firewall.{s}.src_dport={q(ports(v['external_port']))}")
        w(f"$U set firewall.{s}.dest_ip={q(v['ipaddr'])}")
        w(f"$U set firewall.{s}.dest_port={q(ports(v['internal_port']))}")
        w(f"$U set firewall.{s}.enabled={q('1' if v['enable'] == 'on' else '0')}")

    w("\n# The router's own SSH and admin page from WAN: off; WAN 22 and 443 go to OPNsense. Ping stays on, as on the AX6000.")
    w("for r in ssh_wan ssh_wan6 https_wan https_wan6; do $U -q set firewall.$r.enabled='0' || true; done")

    enc = {"psk": "psk2+ccmp", "psk_sae": "sae-mixed", "sae": "sae", "none": "none"}
    w("\n# Wi-Fi: the same names and passwords, so no device needs re-pairing")
    w2, w5, g2, g5 = ax["w2"], ax["w5"], ax["g2"], ax["g5"]
    w("$U set wireless.MT7990_1_1.channel={}".format(q(w2.get("current_channel") or "1")))
    # Wi-Fi 6 on 2.4 GHz, as on the AX6000: in Wi-Fi 7 mode (EHT20) the IoT
    # devices kept leaving the network (docs/runbooks/wifi-coverage-lighting.md).
    w("$U set wireless.MT7990_1_1.htmode='HE20'")
    w("$U set wireless.MT7990_1_2.channel={}".format(q(w5.get("current_channel") or "44")))
    w("$U set wireless.MT7990_1_2.htmode='EHT80'")
    # A personal-mode password is in psk_key; wpa_key holds the enterprise one and is empty here.
    # An empty key leaves hostapd refusing the network, so no device can join (2026-12-15).
    for iface, src in (("ra0", w2), ("rai0", w5)):
        assert src.get("psk_key"), f"{iface}: no psk_key in the AX6000 export"
        w(f"$U set wireless.{iface}.ssid={q(src['ssid'])}")
        w(f"$U set wireless.{iface}.encryption={q(enc[src['encryption']])}")
        w(f"$U set wireless.{iface}.key={q(src['psk_key'])}")
        w(f"$U set wireless.{iface}.hidden={q('1' if src.get('hidden') == 'on' else '0')}")
        w(f"$U set wireless.{iface}.disabled={q('0' if src.get('enable') == 'on' else '1')}")
    # 2.4 GHz carries the IoT devices: PMF off, as on the AX6000.
    w("$U set wireless.ra0.ieee80211w='0'")
    w("$U set wireless.rax0.disabled='1'  # 6 GHz: off until decided")
    isolate = "1" if ax["guest"].get("isolate") == "on" else "0"
    for iface, src in (("guest2g", g2), ("guest5g", g5)):
        w(f"$U set wireless.{iface}.ssid={q(src['ssid'])}")
        w(f"$U set wireless.{iface}.encryption={q(enc[src['encryption']])}")
        w(f"$U set wireless.{iface}.key={q(src['psk_key'])}")
        w(f"$U set wireless.{iface}.isolate={q(isolate)}")
        w(f"$U set wireless.{iface}.disabled={q('0' if src.get('enable') == 'on' else '1')}")
    if g2.get("enable") == "on" or g5.get("enable") == "on":
        w("$U set network.guest.disabled='0'")

    w("\n# UPnP / NAT-PMP, as on the AX6000")
    up = "1" if ax["upnp"].get("enable") == "on" else "0"
    w(f"$U set upnpd.config.enabled={q(up)}")
    w("$U set upnpd.config.external_iface='wan'")
    w("$U set upnpd.config.internal_iface='lan'")

    d = ax["ddns"]
    w("\n# Dynamic DNS at No-IP")
    w("$U -q delete ddns.myddns_ipv4 || true")
    w("$U -q delete ddns.myddns_ipv6 || true")
    if d.get("domain") and d.get("password"):
        w("$U set ddns.noip=service")
        w("$U set ddns.noip.enabled='1'")
        w("$U set ddns.noip.service_name='no-ip.com'")
        w(f"$U set ddns.noip.domain={q(d['domain'])}")
        w(f"$U set ddns.noip.lookup_host={q(d['domain'])}")
        w(f"$U set ddns.noip.username={q(d['username'])}")
        w(f"$U set ddns.noip.password={q(d['password'])}")
        w("$U set ddns.noip.interface='wan'")
        w("$U set ddns.noip.ip_source='network'")
        w("$U set ddns.noip.ip_network='wan'")
        w("$U set ddns.noip.check_interval='10'")
        w("$U set ddns.noip.check_unit='minutes'")
        w("$U set ddns.noip.force_interval='24'")
        w("$U set ddns.noip.force_unit='hours'")
    else:
        w("echo 'WARNING: no No-IP login read from the AX6000; DDNS left off' >&2")

    w("\n$U commit")
    w('[ "$CONFDIR" = /etc/config ] && { /etc/init.d/miniupnpd enable; /etc/init.d/ddns enable; }')
    w("echo staged")
    return "\n".join(L) + "\n"


def main() -> None:
    out = sys.argv[1]
    ax = read_ax6000()
    text = render(ax)
    fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(text)
    print(f"wrote {out}: {len(ax['hosts'])} reservations, {len(ax['vs'])} forwards, "
          f"{len(ax['routes'])} routes", file=sys.stderr)


if __name__ == "__main__":
    main()
