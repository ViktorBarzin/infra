---
status: done
plan: true
---

# The Flint becomes Sofia's perimeter firewall

The Flint's hardware NAT breaks the HE IPv6 tunnel while OPNsense ends it behind that NAT. So the Flint takes the tunnel, the bans and the internet filtering.

<p class="swatches"><span style="--c:#a5d8ff">household</span> <span style="--c:#d0bfff">our side</span> <span style="--c:#b2f2bb">the perimeter firewall</span> <span style="--c:#ffd8a8">outside service</span> <span class="deny">denied</span></p>

## The whole system

The Flint filters everything from the internet; OPNsense guards the homelab VLANs.

```excalidraw
[
  {"type": "rectangle", "id": "inet", "x": 0, "y": 160, "width": 180, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "Internet\n(IPv4)", "fontSize": 18}},
  {"type": "rectangle", "id": "he", "x": 0, "y": 20, "width": 180, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "HE tunnel server\n216.66.86.122", "fontSize": 16}},
  {"type": "rectangle", "id": "feodo", "x": 0, "y": 300, "width": 180, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "abuse.ch\nFeodo list", "fontSize": 16}},
  {"type": "rectangle", "id": "flint", "x": 280, "y": 100, "width": 240, "height": 200, "backgroundColor": "#b2f2bb", "label": {"text": "Flint 4\nperimeter firewall\nNAT, 6in4, bans,\nC2 blocks, pass list", "fontSize": 18}},
  {"type": "rectangle", "id": "home", "x": 620, "y": 300, "width": 200, "height": 80, "backgroundColor": "#a5d8ff", "label": {"text": "Household devices\nIPv4 only", "fontSize": 16}},
  {"type": "rectangle", "id": "zone", "x": 600, "y": -20, "width": 260, "height": 280, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 614, "y": -10, "text": "R730", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "opn", "x": 620, "y": 30, "width": 200, "height": 90, "backgroundColor": "#d0bfff", "label": {"text": "OPNsense\nserver firewall\nVLANs, IDS, 2nd layer", "fontSize": 16}},
  {"type": "rectangle", "id": "k8s", "x": 620, "y": 160, "width": 200, "height": 70, "backgroundColor": "#d0bfff", "label": {"text": "VLAN 20 cluster\n::203 ::204", "fontSize": 16}},
  {"type": "rectangle", "id": "mirror", "x": 220, "y": 420, "width": 170, "height": 70, "backgroundColor": "#d0bfff", "label": {"text": "ban mirror\n(cluster)", "fontSize": 16}},
  {"type": "rectangle", "id": "pve", "x": 420, "y": 420, "width": 170, "height": 70, "backgroundColor": "#d0bfff", "label": {"text": "weekly backup\n(PVE host)", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "he"}, "end": {"id": "flint"}, "strokeColor": "#495057", "label": {"text": "6in4", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "inet"}, "end": {"id": "flint"}, "strokeColor": "#495057", "label": {"text": "forwards", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "flint"}, "end": {"id": "feodo"}, "strokeColor": "#495057", "label": {"text": "hourly", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "flint"}, "end": {"id": "opn"}, "strokeColor": "#2f9e44", "label": {"text": "passed traffic", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "home"}, "end": {"id": "flint"}, "strokeColor": "#1971c2", "label": {"text": "out", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "opn"}, "end": {"id": "k8s"}, "strokeColor": "#2f9e44"},
  {"type": "arrow", "start": {"id": "flint"}, "end": {"id": "mirror"}, "strokeColor": "#495057", "label": {"text": "pull 60 s", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "pve"}, "end": {"id": "flint"}, "strokeColor": "#6741d9", "label": {"text": "SSH, Sundays", "fontSize": 16}}
]
```

| Part | Role |
|---|---|
| Flint | IPv4 NAT, 25 live forwards and UPnP, HE 6in4 `2001:470:6e:43d::2`, IPv6 routes to OPNsense, bans, C2 blocks. SSH keys only |
| Flint files | `scripts/sofia-flint/`: IPv6 watcher (`sofia-ipv6`), ban and Feodo fetchers, boot reinstall of `kmod-sit` and `6in4`. Kept by `/etc/sysupgrade.conf` |
| OPNsense | VLAN routing, IDS, IPv6 pass list on WAN. Tunnel `opt3` off; CrowdSec agent stays, its bouncer and ban rules go |
| Ban mirror | Second `cs-blocklist-mirror` in `stacks/crowdsec`: type `ban`, without the `cscli-import` ASN lists, admits `192.168.1.1` |
| Backup | `router-config-backup` pulls GL's `sysupgrade -b` on Sundays into `/mnt/backup/routers/flint-sofia/`, keeps 8, root only, offsite with the chain |

## IPv6 inbound path

The tunnel ends on the Flint, which routes the HE prefixes to OPNsense over a public link /64.

```excalidraw
[
  {"type": "rectangle", "id": "v", "x": 0, "y": 0, "width": 180, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "IPv6 visitor", "fontSize": 16}},
  {"type": "rectangle", "id": "f", "x": 260, "y": 0, "width": 220, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "Flint he6, zone he6\nMTU 1480, MSS clamp", "fontSize": 16}},
  {"type": "rectangle", "id": "o", "x": 560, "y": 0, "width": 200, "height": 80, "backgroundColor": "#d0bfff", "label": {"text": "OPNsense WAN\n2001:470:5a7f:1::2", "fontSize": 16}},
  {"type": "rectangle", "id": "t", "x": 840, "y": 0, "width": 160, "height": 80, "backgroundColor": "#d0bfff", "label": {"text": "Traefik ::203\nmail ::204", "fontSize": 16}},
  {"type": "rectangle", "id": "x", "x": 260, "y": 160, "width": 220, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "banned, spoofed,\nunlisted, Flint itself", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "v"}, "end": {"id": "f"}, "strokeColor": "#495057", "label": {"text": "via HE", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "f"}, "end": {"id": "o"}, "strokeColor": "#2f9e44", "label": {"text": "link :1::/64", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "o"}, "end": {"id": "t"}, "strokeColor": "#2f9e44", "label": {"text": "same pass list", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "f"}, "end": {"id": "x"}, "strokeColor": "#e03131", "strokeStyle": "dashed", "endArrowhead": "bar", "label": {"text": "dropped", "fontSize": 16}}
]
```

| On the Flint | From | To | Result |
|---|---|---|---|
| raw PREROUTING, eth2 and he6 | CrowdSec ban sets, IPv4 and IPv6 | anything, incl. UPnP forwards | dropped |
| he6 in, out | `fc00::/7`, `ff00::/8`, our prefixes as source | any | dropped |
| he6 in | any | 4 ICMPv6 types | allowed |
| he6 in | any | `::203` TCP 80, 443, 25, 465, 587, 993, UDP 443; `::204` TCP 25, 465, 587, 993 | allowed |
| he6 in | any | the Flint itself, the rest of the prefixes | dropped |
| lan, guest, iot out | household | Feodo set | rejected and logged |
| lan, guest, iot | the Flint | router adverts, DHCPv6 | off; household stays IPv4 only |
| wan | any | IPSec rules | IPv4 only; `ssh_wan6`, `https_wan6` deleted |

| On OPNsense | Change |
|---|---|
| Routes | IPv6 default via `2001:470:5a7f:1::1` |
| vtnet0 | IPv6 pass list and the `::203` mail redirects to `::204`, above the pass-all rule |
| VLAN 10 adverts | MTU 1480 |
| Alerts | `CrowdSecOpnsenseBouncerNotPulling` out; Flint ban, Feodo and backup freshness in |

## Cutover order

A failed check stops the order and rolls that step back; the operator works over IPv4 meanwhile.

| Step | Action | Check |
|---|---|---|
| 1 | Back up OPNsense `config.xml` and the Flint (`sysupgrade -b`); install `kmod-sit`, `6in4`, the hotplug fix; SSH keys only | `ifup guest` keeps br-lan IPv6 on |
| 2 | Open a test HE tunnel to the Flint on another HE server; give the PVE host a static address from its /64 | tunnel pings. If HE refuses, skip to step 4 |
| 3 | A detached Flint script turns hardware NAT on for 60 s; the PVE host uploads 3 MB over the test tunnel | upload completes. If not, delete the test tunnel and stop |
| 4 | Delete the test tunnel; commit the OPNsense playbook change; turn off `opt3`; `conntrack -D -p 41`; bring up he6, routes and rules; apply OPNsense WAN rules | devvm `curl -6` 3 MB upload; mx2 reaches `::203` 443, 993, 25 and `::204` 25 |
| 5 | Hardware NAT on | step 4 checks again; Flint reboot keeps all of it |
| 6 | Ban mirror; Flint ban sets; OPNsense bouncer and ban rules off; alerts swapped | a 5-minute test ban of a documentation address appears in the set |
| 7 | Feodo set and rule | a listed address is refused from the PVE host |
| 8 | Weekly backup and its alert; docs, ADR, glossary, memory | a manual backup run writes `/mnt/backup/routers/flint-sofia/` |

Rollback for steps 4 and 5: delete he6, `conntrack -D -p 41`, revert the OPNsense playbook commit and apply it, and turn hardware NAT off.
