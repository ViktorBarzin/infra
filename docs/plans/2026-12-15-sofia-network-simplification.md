---
status: done
plan: true
---

# A simpler Sofia network: one forward list, one NAT, symmetric paths

OPNsense sits on the home LAN, so paths are one-sided, forwards live in two lists, and dead rules pile up. This plan removes the dead config, moves NFS off OPNsense and moves OPNsense onto a transit link to the home router.

<p class="swatches"><span style="--c:#a5d8ff">household</span> <span style="--c:#d0bfff">our side</span> <span style="--c:#b2f2bb">the home router</span> <span style="--c:#ffd8a8">outside service</span></p>

<details><summary>Summary</summary>
The home router renders its forwards from OPNsense's Ansible forward list, so the repo holds one list.
OPNsense keeps VLANs 10, 20 and 30 and the home-to-server filter, and stops its NAT.
The Proxmox host gets a VLAN 20 address, so NFS stays inside the R730.
The household VLAN split waits for phpIPAM and emo's sign-off.
</details>

## The whole system after the plan

Every home-to-server packet crosses the transit link in both directions; NFS never leaves VLAN 20.

```excalidraw
[
  {"type": "rectangle", "id": "inet", "x": 0, "y": 40, "width": 180, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "Internet", "fontSize": 18}},
  {"type": "rectangle", "id": "flint", "x": 260, "y": 20, "width": 240, "height": 130, "backgroundColor": "#b2f2bb", "label": {"text": "Home router (Flint 4)\nonly NAT, bans, C2 lists,\nDNS, rendered forwards,\nbreak-glass WireGuard", "fontSize": 16}},
  {"type": "rectangle", "id": "home", "x": 260, "y": 260, "width": 240, "height": 80, "backgroundColor": "#a5d8ff", "label": {"text": "Home LAN 192.168.1.0/24", "fontSize": 16}},
  {"type": "rectangle", "id": "zone", "x": 600, "y": -20, "width": 400, "height": 400, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 614, "y": -10, "text": "R730", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "opn", "x": 640, "y": 30, "width": 320, "height": 100, "backgroundColor": "#d0bfff", "label": {"text": "OPNsense 172.31.255.2\nforward list source, IDS,\nWireGuard hub, Tailscale", "fontSize": 16}},
  {"type": "rectangle", "id": "v20", "x": 640, "y": 180, "width": 320, "height": 70, "backgroundColor": "#d0bfff", "label": {"text": "VLAN 10 / 20 / 30", "fontSize": 16}},
  {"type": "rectangle", "id": "pve", "x": 640, "y": 290, "width": 320, "height": 70, "backgroundColor": "#d0bfff", "label": {"text": "Proxmox host .127 + 10.0.20.3 (NFS)", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "inet"}, "end": {"id": "flint"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "flint"}, "end": {"id": "opn"}, "strokeColor": "#2f9e44", "startArrowhead": "arrow", "label": {"text": "transit /30", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "home"}, "end": {"id": "flint"}, "strokeColor": "#1971c2"},
  {"type": "arrow", "start": {"id": "opn"}, "end": {"id": "v20"}, "strokeColor": "#2f9e44"},
  {"type": "arrow", "start": {"id": "v20"}, "end": {"id": "pve"}, "strokeColor": "#495057", "startArrowhead": "arrow", "label": {"text": "NFS, no router", "fontSize": 16}}
]
```

## Steps

Each step ends in a state we check live before the next one starts.

```excalidraw
[
  {"type": "rectangle", "id": "s1", "x": 0, "y": 0, "width": 230, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "1. dead config,\ncoturn range", "fontSize": 16}},
  {"type": "rectangle", "id": "s2", "x": 260, "y": 0, "width": 230, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "2. one DNS chain,\nC2 lists on Flint", "fontSize": 16}},
  {"type": "rectangle", "id": "s3", "x": 520, "y": 0, "width": 230, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "3. roaming WireGuard\nretired", "fontSize": 16}},
  {"type": "rectangle", "id": "s4", "x": 780, "y": 0, "width": 230, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "4. tailscaled\nmemory", "fontSize": 16}},
  {"type": "rectangle", "id": "s5", "x": 0, "y": 150, "width": 230, "height": 90, "backgroundColor": "#d0bfff", "label": {"text": "5. break-glass WG,\nnew sources, Proxmox\non VLAN 20", "fontSize": 16}},
  {"type": "rectangle", "id": "s6", "x": 260, "y": 150, "width": 230, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "6. transit flip with\ndead-man reverts", "fontSize": 16}},
  {"type": "rectangle", "id": "s7", "x": 520, "y": 150, "width": 230, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "7. a week later:\nclose :52222,\ndrop .2 sources", "fontSize": 16}},
  {"type": "rectangle", "id": "ip", "x": 780, "y": 150, "width": 230, "height": 90, "backgroundColor": "#a5d8ff", "label": {"text": "phpIPAM + infra-map,\nthen emo signs off", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "s1"}, "end": {"id": "s2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s2"}, "end": {"id": "s3"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s3"}, "end": {"id": "s4"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s5"}, "end": {"id": "s6"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s6"}, "end": {"id": "s7"}, "strokeColor": "#495057"}
]
```

| Step | Change | Owned by | Check |
|---|---|---|---|
| 1 | Remove the Flint forwards for UDP 53 and 143, Squid, pfSense VM 101 and its Headscale node, the stale HE route and `opt3`. Bound the filter log. Forward coturn 49152-49252. Fix wrong reservation names | `playbooks/opnsense.yml`, Flint | done 2026-12-15: TURN relay reached from mx2; OPNsense disk 38% |
| 2 | Flint dnsmasq is the only household DNS: Technitium first, Quad9 fallback. The Flint carries the Feodo and CrowdSec C2 lists for all egress; OPNsense drops its C2 alias | `provision.sh`, `opnsense.yml` | `.lan` resolves 20 of 20; a C2 test address is refused from VLAN 20 |
| 3 | Retire the in-cluster roaming WireGuard and its 51820 and 88 forwards | its stack, `opnsense.yml`, Flint | no listener, no forward |
| 4 | tailscaled on OPNsense runs with a Go memory limit; routing stays in user space | `opnsense.yml` | RSS below 300 MB after 24 h; subnet routes work |
| 5a | Break-glass WireGuard on the Flint, outside every forward: UDP 51830, interface `bgwg` | `provision.sh` | done 2026-12-15: a temporary peer on mx2 reached the Flint and 192.168.1.127:52222 and :22 through it |
| 5b | New sources next to `192.168.1.2`: PVE SSH keys, NAS music export, rpi-sofia routes, Flint routes with `source 192.168.1.1` (which keeps the ban mirror allowlist valid) | `pve-host.yml`, `rpi-sofia-netmap.yml`, `provision.sh`, DSM | done 2026-12-15: both keys log in from 10.0.20.102 and from 192.168.1.2; Navidrome lists music; the alias answers; the ban list updates |
| 5c | Proxmox host gets 10.0.20.3 on VLAN 20 (10.0.20.2 is OPNsense's staging address); every VLAN 20 host routes 192.168.1.127/32 through it | `pve-host.yml`, Kea option 121, `vlan20-nfs-route.yml` | done 2026-12-15: NFS clients reach the host from their own addresses; NFS bytes left OPNsense's NetFlow |
| 6 | Stage 172.31.255.0/30 beside the live `.2` on the untagged home LAN, then flip in one script with dead-man reverts on the Flint, OPNsense and the PVE host: Flint routes via `.2` of the /30, OPNsense gateway and rules move, OPNsense moves off `192.168.1.2` and stops NAT on WAN, the Flint renders its forwards from OPNsense's list, OPNsense filters home-to-server by source network, the Flint reflects its forwards for 10/8 sources too, the PVE host routes the homelab over its VLAN 20 leg | `provision.sh`, `opnsense.yml`, `pve-host.yml` | done 2026-12-16: every public service answered from mx2, mail logged mx2's own address; London's 10.3.2.6 reached the PVE host with its own address; the lock stayed available in HA; no NAT on OPNsense's WAN |
| 7 | A week after step 6: close public SSH :52222 (Flint forward `breakglass_ssh`); drop `192.168.1.2` from the PVE keys' `from=`, from Technitium's `kea_update_sources` and from the `stacks/infra/main.tf` comment; set the UPS card's SNMP manager list to `10.0.20.0/24`, then remove the Flint's `192.168.1.2/32` and its SNMP source NAT | `provision.sh`, `pve-host.yml`, `stacks/technitium`, `stacks/infra`, the UPS web UI | done 2026-12-23: :52222 times out from mx2 while a temporary break-glass WireGuard peer there logged in to the Proxmox host; no PVE login from `192.168.1.2` since 2026-12-16 and Technitium's update ACL is `10.0.20.1, 10.0.10.1, 10.10.0.0/16`; the UPS card takes single addresses only, so its list holds the nodes `10.0.20.100`-`109`, and Prometheus scrapes it with no NAT |

Rollback for step 6: the flip script reverts itself unless confirmed within 15 minutes. After the flip `192.168.1.2` is no longer OPNsense's; the Flint held `192.168.1.2/32` only for the UPS until step 7, which freed it.
