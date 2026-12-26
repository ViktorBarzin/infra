---
status: executing
plan: true
---

# One identity for every device, at every site

Today each site knows a device only by its MAC, so a phone that changes networks becomes a stranger. The registry gives each device one record, one name, one role and stable addresses at all four sites.

<p class="swatches"><span style="--c:#a5d8ff">devices</span> <span style="--c:#d0bfff">admins</span> <span style="--c:#b2f2bb">the registry</span> <span style="--c:#d3f9d8">site agent</span> <span style="--c:#ffd8a8">outside service</span> <span class="deny">denied</span></p>

<details><summary>Summary</summary>
The wifi app becomes the device registry at devices.viktorbarzin.me. An agent on each site router syncs reservations and roles both ways. Names reach DNS through phpipam-import. Presence runs on the Sofia and London routers. Spec: wifi repo, specs/001-device-registry. Decision: infra ADR-0059.
</details>

## The whole system

The registry holds the truth; each router applies it and keeps working alone when the tunnel is down.

```excalidraw
[
  {"type": "rectangle", "id": "k8s", "x": 0, "y": 0, "width": 1000, "height": 260, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 14, "y": 10, "text": "Cluster", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "reg", "x": 380, "y": 60, "width": 240, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "Device registry\ndevices.viktorbarzin.me", "fontSize": 18}},
  {"type": "rectangle", "id": "ipam", "x": 40, "y": 60, "width": 220, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "phpipam-import", "fontSize": 18}},
  {"type": "rectangle", "id": "dns", "x": 40, "y": 170, "width": 220, "height": 60, "backgroundColor": "#e9ecef", "label": {"text": "Technitium DNS", "fontSize": 18}},
  {"type": "rectangle", "id": "hs", "x": 740, "y": 60, "width": 220, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "Headscale policy", "fontSize": 18}},
  {"type": "rectangle", "id": "ch", "x": 740, "y": 170, "width": 220, "height": 60, "backgroundColor": "#e9ecef", "label": {"text": "ClickHouse netsec", "fontSize": 18}},
  {"type": "arrow", "start": {"id": "ipam"}, "end": {"id": "reg"}, "strokeColor": "#495057", "label": {"text": "names", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "ipam"}, "end": {"id": "dns"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "reg"}, "end": {"id": "hs"}, "strokeColor": "#495057", "label": {"text": "role grants", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "ch"}, "end": {"id": "reg"}, "strokeColor": "#495057", "label": {"text": "MAC lookup", "fontSize": 16}},
  {"type": "rectangle", "id": "sof", "x": 0, "y": 360, "width": 220, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "Sofia router\nsite-agent + broker", "fontSize": 16}},
  {"type": "rectangle", "id": "lon", "x": 260, "y": 360, "width": 220, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "London router\nsite-agent + broker", "fontSize": 16}},
  {"type": "rectangle", "id": "val", "x": 520, "y": 360, "width": 220, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "Valchedrym router\nsite-agent", "fontSize": 16}},
  {"type": "rectangle", "id": "mla", "x": 780, "y": 360, "width": 220, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "Mladost 3 router\nsite-agent", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "sof"}, "end": {"id": "reg"}, "strokeColor": "#495057", "startArrowhead": "arrow"},
  {"type": "arrow", "start": {"id": "lon"}, "end": {"id": "reg"}, "strokeColor": "#495057", "startArrowhead": "arrow"},
  {"type": "arrow", "start": {"id": "val"}, "end": {"id": "reg"}, "strokeColor": "#495057", "startArrowhead": "arrow"},
  {"type": "arrow", "start": {"id": "mla"}, "end": {"id": "reg"}, "strokeColor": "#495057", "startArrowhead": "arrow"},
  {"type": "rectangle", "id": "has", "x": 0, "y": 540, "width": 220, "height": 70, "backgroundColor": "#ffd8a8", "label": {"text": "ha-sofia broker", "fontSize": 16}},
  {"type": "rectangle", "id": "hal", "x": 260, "y": 540, "width": 220, "height": 70, "backgroundColor": "#ffd8a8", "label": {"text": "ha-london", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "sof"}, "end": {"id": "has"}, "strokeColor": "#2f9e44", "label": {"text": "tracker topics only", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "hal"}, "end": {"id": "lon"}, "strokeColor": "#2f9e44", "label": {"text": "MQTT", "fontSize": 14}},
  {"type": "text", "x": 520, "y": 470, "text": "agents pull state and report leases,\nrouter-side reservations and would-block counts", "fontSize": 16, "strokeColor": "#495057"}
]
```

## One phone, many MACs

A merge joins MACs into one Known device; each MAC keeps its own address per site.

```excalidraw
[
  {"type": "rectangle", "id": "m1", "x": 0, "y": 0, "width": 260, "height": 70, "backgroundColor": "#a5d8ff", "label": {"text": "London MAC 46:ae:..", "fontSize": 16}},
  {"type": "rectangle", "id": "m2", "x": 0, "y": 100, "width": 260, "height": 70, "backgroundColor": "#a5d8ff", "label": {"text": "Sofia MAC 9a:12:..", "fontSize": 16}},
  {"type": "rectangle", "id": "m3", "x": 0, "y": 200, "width": 260, "height": 70, "backgroundColor": "#a5d8ff", "label": {"text": "Sofia extender MAC", "fontSize": 16}},
  {"type": "rectangle", "id": "kd", "x": 380, "y": 80, "width": 260, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "Known device\nviktor-iphone\nowner Viktor, role admin", "fontSize": 16}},
  {"type": "rectangle", "id": "r1", "x": 760, "y": 0, "width": 240, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "London 192.168.8.199", "fontSize": 16}},
  {"type": "rectangle", "id": "r2", "x": 760, "y": 100, "width": 240, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "Sofia 192.168.1.207", "fontSize": 16}},
  {"type": "rectangle", "id": "nm", "x": 760, "y": 200, "width": 240, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "viktor-iphone.viktorbarzin.lan\n= last seen site", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "m1"}, "end": {"id": "kd"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "m2"}, "end": {"id": "kd"}, "strokeColor": "#495057", "label": {"text": "merge, confirmed", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "m3"}, "end": {"id": "kd"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "kd"}, "end": {"id": "r1"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "kd"}, "end": {"id": "r2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "kd"}, "end": {"id": "nm"}, "strokeColor": "#495057"}
]
```

## Reservations sync both ways

The agent edits the section that holds each MAC, tests dnsmasq first, and never imports a mass delete.

```excalidraw
[
  {"type": "rectangle", "id": "ui", "x": 0, "y": 0, "width": 220, "height": 80, "backgroundColor": "#d0bfff", "label": {"text": "Edit in router UI", "fontSize": 16}},
  {"type": "rectangle", "id": "re", "x": 0, "y": 160, "width": 220, "height": 80, "backgroundColor": "#d0bfff", "label": {"text": "Edit in registry", "fontSize": 16}},
  {"type": "rectangle", "id": "cmp", "x": 320, "y": 70, "width": 260, "height": 100, "backgroundColor": "#b2f2bb", "label": {"text": "Compare router, last sync\nand registry, by MAC", "fontSize": 16}},
  {"type": "rectangle", "id": "imp", "x": 700, "y": 0, "width": 300, "height": 60, "backgroundColor": "#e9ecef", "label": {"text": "router-only change: import", "fontSize": 16}},
  {"type": "rectangle", "id": "tie", "x": 700, "y": 80, "width": 300, "height": 60, "backgroundColor": "#e9ecef", "label": {"text": "both changed: registry wins, shown", "fontSize": 16}},
  {"type": "rectangle", "id": "ref", "x": 700, "y": 160, "width": 300, "height": 60, "backgroundColor": "#e9ecef", "label": {"text": "IP clash or mass delete: conflict", "fontSize": 16}},
  {"type": "rectangle", "id": "app", "x": 700, "y": 260, "width": 300, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "router applies after dnsmasq --test", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "ui"}, "end": {"id": "cmp"}, "strokeColor": "#6741d9"},
  {"type": "arrow", "start": {"id": "re"}, "end": {"id": "cmp"}, "strokeColor": "#6741d9"},
  {"type": "arrow", "start": {"id": "cmp"}, "end": {"id": "imp"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "cmp"}, "end": {"id": "tie"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "cmp"}, "end": {"id": "ref"}, "strokeColor": "#e03131", "strokeStyle": "dashed", "endArrowhead": "bar"},
  {"type": "arrow", "start": {"id": "cmp"}, "end": {"id": "app"}, "strokeColor": "#2f9e44"}
]
```

## Roles at a site

A role gates traffic that leaves the device's own LAN.

| Who | Reaches |
|---|---|
| Every main-LAN device | Traefik :443, sign-in page, syslog |
| admin, infra-k8s, infra-ha, media, storage, iot | the same grants at all four sites |
| Same-LAN neighbours | each other, without a role check |
| Guest networks | sign-in page only, even when the agent is down |
| Tailnet node | its user's grants, plus its role |

Each site starts in log mode and counts what enforce would block. A site with no running agent enforces nothing on its main LAN.

> [!WARNING]
> Roles rest on MACs, which a LAN device can copy. The server firewall and each service's sign-in stay the security boundary.

## Delivery order

Each step leaves every site working. Phase 1, steps 1, 2, 5 and 7, is live since 2026-12-26: the registry manages London and observes Sofia. Phase 2 is steps 3, 4, 6, 8 and 9: `2026-12-26-device-registry-phase-2.md`.

```excalidraw
[
  {"type": "rectangle", "id": "a", "x": 0, "y": 0, "width": 230, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "1. Registry core\n+ London data", "fontSize": 16}},
  {"type": "rectangle", "id": "b", "x": 255, "y": 0, "width": 230, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "2. London agent\n(enforce)", "fontSize": 16}},
  {"type": "rectangle", "id": "c", "x": 510, "y": 0, "width": 230, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "3. Sofia agent\n(log)", "fontSize": 16}},
  {"type": "rectangle", "id": "d", "x": 765, "y": 0, "width": 230, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "4. Valchedrym, Mladost 3\n(log)", "fontSize": 16}},
  {"type": "rectangle", "id": "e", "x": 0, "y": 130, "width": 230, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "5. Names to DNS", "fontSize": 16}},
  {"type": "rectangle", "id": "f", "x": 255, "y": 130, "width": 230, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "6. Rename to devices", "fontSize": 16}},
  {"type": "rectangle", "id": "g", "x": 510, "y": 130, "width": 230, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "7. Presence + logs", "fontSize": 16}},
  {"type": "rectangle", "id": "h", "x": 765, "y": 130, "width": 230, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "8. Tailnet policy", "fontSize": 16}},
  {"type": "rectangle", "id": "i", "x": 382, "y": 260, "width": 230, "height": 80, "backgroundColor": "#d0bfff", "label": {"text": "9. Viktor enforces\nper site", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "a"}, "end": {"id": "b"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "b"}, "end": {"id": "c"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "c"}, "end": {"id": "d"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "e"}, "end": {"id": "f"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "f"}, "end": {"id": "g"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "g"}, "end": {"id": "h"}, "strokeColor": "#495057"}
]
```
