---
status: done
plan: true
---

# Sites route to each other without NAT

Today three NATs hide a device's real address when traffic crosses from one Site to another. After this plan every device sees the real address of the other side, and a new range goes on the map first (ADR-0050).

<p class="swatches"><span style="--c:#d0bfff">Sofia, the hub</span> <span style="--c:#b2f2bb">a Site</span> <span style="--c:#ffd8a8">outside service</span> <span style="--c:#e9ecef">NAT that stays</span></p>

## The whole system after the plan

All Site traffic goes through the OPNsense hub; only the tailnet and Vermont keep a NAT.

```excalidraw
[
  {"type": "rectangle", "id": "zone", "x": 330, "y": 120, "width": 340, "height": 330, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 344, "y": 130, "text": "Sofia", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "opn", "x": 370, "y": 170, "width": 260, "height": 90, "backgroundColor": "#d0bfff", "label": {"text": "OPNsense hub\n10.3.2.1, wg0", "fontSize": 18}},
  {"type": "rectangle", "id": "vlan", "x": 370, "y": 300, "width": 260, "height": 50, "backgroundColor": "#d0bfff", "label": {"text": "VLAN 10 / 20 / 30", "fontSize": 16}},
  {"type": "rectangle", "id": "home", "x": 370, "y": 380, "width": 260, "height": 50, "backgroundColor": "#d0bfff", "label": {"text": "home LAN 192.168.1.0/24", "fontSize": 16}},
  {"type": "rectangle", "id": "lon", "x": 0, "y": 0, "width": 250, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "London\n192.168.8, .9, .10", "fontSize": 16}},
  {"type": "rectangle", "id": "mla", "x": 750, "y": 0, "width": 250, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "Mladost 3\n192.168.3", "fontSize": 16}},
  {"type": "rectangle", "id": "val", "x": 0, "y": 400, "width": 250, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "Valchedrym\n192.168.0", "fontSize": 16}},
  {"type": "rectangle", "id": "mx2", "x": 750, "y": 400, "width": 250, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "mx2 (Oracle)\n10.3.2.10", "fontSize": 16}},
  {"type": "rectangle", "id": "ts", "x": 750, "y": 200, "width": 250, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "tailnet clients\nNAT to 10.3.2.1", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "lon"}, "end": {"id": "opn"}, "strokeColor": "#2f9e44", "startArrowhead": "arrow", "label": {"text": "real address", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "mla"}, "end": {"id": "opn"}, "strokeColor": "#2f9e44", "startArrowhead": "arrow", "label": {"text": "real address", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "val"}, "end": {"id": "opn"}, "strokeColor": "#2f9e44", "startArrowhead": "arrow", "label": {"text": "real address", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "mx2"}, "end": {"id": "opn"}, "strokeColor": "#2f9e44", "label": {"text": "mail drain", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "ts"}, "end": {"id": "opn"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "opn"}, "end": {"id": "vlan"}, "strokeColor": "#495057", "startArrowhead": "arrow"}
]
```

| NAT | Where | Result |
|---|---|---|
| homelab VLANs to the Sites, as `10.3.2.1` | OPNsense `nat_outbound.yml` | removed |
| tunnel masquerade, as `10.3.2.7` | Mladost 3 router, zone `vpn` | removed |
| tunnel masquerade, as `10.3.2.5`, and LAN masquerade, as `192.168.0.1` | Valchedrym router, zones `vpn` and `lan` | removed |
| tailnet to the Sites | OPNsense | stays: tailscaled forwards in user space |
| Vermont `10.77.1.0/24` | rpi-sofia | stays: their LAN reuses `192.168.1.0/24` |
| hairpin to the public address, UPS SNMP | Sofia Flint | stays: not Site-to-Site traffic |

## What we checked before the change

Each far side already admits homelab sources, so no allowlist blocks the change.

| Site | Admits from the tunnel | Keys on a NAT address today |
|---|---|---|
| London | WireGuard `10.0.0.0/8`, zone accepts all | nothing: ha-london trusts `10.0.0.0/8` |
| Mladost 3 | WireGuard `10.0.0.0/8`, rules for `10.0.0.0/8` | the photo frame, which `home-lans-only` admits as `192.168.3.0/24` |
| Valchedrym | WireGuard `10.0.0.0/8`, zone accepts all | nothing |
| mx2 | only `10.0.20.1/32`, the drain target | nothing: mx2 starts every flow |

`192.168.10.0/24` is the London Flint's IoT network, set up but not in use. No traffic went between two spokes in 14 days, so spokes keep their current routes.

## Steps

One Site at a time, lowest risk first; each step reverts itself after 5 minutes unless we cancel it.

```excalidraw
[
  {"type": "rectangle", "id": "s1", "x": 0, "y": 0, "width": 220, "height": 100, "backgroundColor": "#ffd8a8", "label": {"text": "1. mx2\nno flow to it", "fontSize": 16}},
  {"type": "rectangle", "id": "s2", "x": 260, "y": 0, "width": 220, "height": 100, "backgroundColor": "#b2f2bb", "label": {"text": "2. Mladost 3\npublic SSH\nas way back", "fontSize": 16}},
  {"type": "rectangle", "id": "s3", "x": 520, "y": 0, "width": 220, "height": 100, "backgroundColor": "#b2f2bb", "label": {"text": "3. London\nhub change only", "fontSize": 16}},
  {"type": "rectangle", "id": "s4", "x": 780, "y": 0, "width": 220, "height": 100, "backgroundColor": "#b2f2bb", "label": {"text": "4. Valchedrym\nalarm and NVR\nbehind it", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "s1"}, "end": {"id": "s2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s2"}, "end": {"id": "s3"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s3"}, "end": {"id": "s4"}, "strokeColor": "#495057"}
]
```

| Step | Change | Result, 2026-12-16 |
|---|---|---|
| 1 mx2 | alias `wg_snat_pending` loses `10.3.2.10` | mx2 reached `10.0.20.1:25`; queue empty |
| 2 Mladost 3 | alias loses `10.3.2.7`, `192.168.3.0/24`; router `vpn` masq off | router conntrack shows `10.0.10.10` and `10.0.20.104`; router to Traefik 200 with no NAT |
| 3 London | alias loses `10.3.2.6`, `192.168.8-10.0/24` | Flint conntrack shows `10.0.10.10` and `10.0.20.104`; ha-london 200 both ways |
| 4 Valchedrym | rule deleted, then the alias; router `vpn` and `lan` masq off | NVR and alarm answer `10.0.10.10`; HA Sofia's new NVR polls return to `192.168.1.8`; forwards answer mx2 |

The map: phpIPAM holds one section per Site, and `networking.md` holds the Site table.

## Commands

```sh
ansible-playbook -i playbooks/inventory.ini playbooks/opnsense.yml --tags aliases,nat -e opnsense_allow_production=true --check --diff
ansible-playbook -i playbooks/inventory.ini playbooks/opnsense.yml --tags aliases,nat -e opnsense_allow_production=true
scripts/mladost3-openwrt/provision.sh
scripts/valchedrym-openwrt/provision.sh
```
