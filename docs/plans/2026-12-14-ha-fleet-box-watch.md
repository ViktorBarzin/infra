---
status: draft
plan: true
---

# One watch on each Box that repairs its own links

A Box must come back from a hung Tunnel, Admin link, network port or Home Assistant without a person on site. It must not act when the fault is on our side.

<p class="swatches"><span style="--c:#d0bfff">our side</span> <span style="--c:#b2f2bb">the watch</span> <span style="--c:#d3f9d8">a part of the Box</span> <span style="--c:#ffd8a8">outside service</span> <span class="deny">no Repair</span></p>

## What the watch checks

A timer runs the watch every minute. Healthy checks cost no network traffic; the line probe stays at one handshake a minute.

```excalidraw
[
  {"type": "rectangle", "id": "box", "x": 0, "y": 0, "width": 640, "height": 470, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 14, "y": 10, "text": "Box", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "watch", "x": 200, "y": 190, "width": 240, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "fleet-watch\nevery minute", "fontSize": 18}},
  {"type": "rectangle", "id": "tunnel", "x": 30, "y": 60, "width": 170, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "Tunnel\nlocal ready page", "fontSize": 16}},
  {"type": "rectangle", "id": "admin", "x": 235, "y": 60, "width": 170, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "Admin link\nlocal status", "fontSize": 16}},
  {"type": "rectangle", "id": "ha", "x": 440, "y": 60, "width": 170, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "Home Assistant\npage", "fontSize": 16}},
  {"type": "rectangle", "id": "port", "x": 30, "y": 360, "width": 170, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "Network port\ncarrier", "fontSize": 16}},
  {"type": "rectangle", "id": "proxy", "x": 235, "y": 360, "width": 170, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "Admin page", "fontSize": 16}},
  {"type": "rectangle", "id": "sd", "x": 440, "y": 360, "width": 170, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "heartbeat\nown timer", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "watch"}, "end": {"id": "tunnel"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "watch"}, "end": {"id": "admin"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "watch"}, "end": {"id": "ha"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "watch"}, "end": {"id": "port"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "watch"}, "end": {"id": "proxy"}, "strokeColor": "#495057"},
    {"type": "rectangle", "id": "router", "x": 760, "y": 360, "width": 200, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "Site router", "fontSize": 18}},
  {"type": "rectangle", "id": "net", "x": 760, "y": 200, "width": 200, "height": 70, "backgroundColor": "#ffd8a8", "label": {"text": "Internet\n2 public checks", "fontSize": 16}},
  {"type": "rectangle", "id": "ours", "x": 760, "y": 40, "width": 200, "height": 70, "backgroundColor": "#d0bfff", "label": {"text": "Our endpoints\nboot server, VPN", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "watch"}, "end": {"id": "router"}, "strokeColor": "#495057", "label": {"text": "hop 1", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "watch"}, "end": {"id": "net"}, "strokeColor": "#495057", "label": {"text": "hop 2", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "watch"}, "end": {"id": "ours"}, "strokeColor": "#495057", "label": {"text": "hop 3", "fontSize": 16}}
]
```

## When the watch acts

A Repair needs proof that the fault is on the Box. Our endpoints down means the watch waits.

| Broken | Proof that it is local | Repair |
|---|---|---|
| Tunnel | its local ready port refuses or hangs, twice in a row | restart the Tunnel; never reboot |
| Admin link | its local status socket refuses or hangs, twice in a row | restart the Admin link; never reboot |
| Tunnel or Admin link runs but cannot connect | none: Cloudflare, our side or the Site | Box event only |
| Network chip | cable in, no packet received for 5 min, or a kernel transmit timeout | reset the chip; reboot if that fails |
| Router silent | none: the Site's router or line | Box event only |
| Home Assistant page | page silent 15 min, no Supervisor job, VM up 20 min | restart Core, then the VM, with today's backoff |
| Home Assistant VM stopped | VM not running | start it |
| Admin page | process stopped | systemd restarts it |

## The limits on every Repair

Only a stuck network chip can reboot a Box. One budget limits that, so no fault can make a Box reboot in a loop.

```excalidraw
[
  {"type": "rectangle", "id": "bad", "x": 0, "y": 0, "width": 200, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "check fails", "fontSize": 18}},
  {"type": "rectangle", "id": "gate", "x": 280, "y": 0, "width": 220, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "local fault?\nquiet or on hold?", "fontSize": 18}},
  {"type": "rectangle", "id": "fix", "x": 580, "y": 0, "width": 200, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "restart or reset", "fontSize": 18}},
  {"type": "rectangle", "id": "boot", "x": 860, "y": 0, "width": 200, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "reboot, chip only\n1 per 6 h uptime", "fontSize": 18}},
  {"type": "rectangle", "id": "person", "x": 860, "y": 180, "width": 200, "height": 90, "backgroundColor": "#d0bfff", "label": {"text": "needs_person\nSlack", "fontSize": 18}},
  {"type": "rectangle", "id": "wait", "x": 280, "y": 180, "width": 220, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "log it and wait", "fontSize": 18}},
  {"type": "arrow", "start": {"id": "bad"}, "end": {"id": "gate"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "gate"}, "end": {"id": "fix"}, "strokeColor": "#2f9e44", "label": {"text": "yes", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "gate"}, "end": {"id": "wait"}, "strokeColor": "#e03131", "strokeStyle": "dashed", "endArrowhead": "bar", "label": {"text": "no", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "fix"}, "end": {"id": "boot"}, "strokeColor": "#495057", "label": {"text": "still broken", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "boot"}, "end": {"id": "person"}, "strokeColor": "#6741d9", "label": {"text": "2 did not help", "fontSize": 16}}
]
```

| Rule | Value |
|---|---|
| Quiet times | 03:00 to 05:00 site time, 20 min after a boot, and while a Fleet admin holds the Box |
| Repair reboot | network chip only; at most 1 per 6 h of uptime; never during a Run, a Reset, dpkg, a pending Reseal or with a boot file missing |
| Give up | after 2 Repair reboots that did not help: needs_person |
| Start again | after 24 h healthy |
| Long Repairs | run as their own systemd units, so the watch never blocks |
| Box events | only when a check turns bad or good, each Repair, and needs_person |
| Slack | the fleet manager posts each needs_person; a Box with no Admin link already gets the offline alert |

## Delivery

| Step | Where | Proof |
|---|---|---|
| fleet-watch replaces the HA watch and the line check, keeping their events and guards | ha-fleet/fleet | unit tests for each row above |
| Admin page restarts on failure | ha-fleet/fleet | unit setting |
| Each failure, our side down, a held Box, two failed reboots | simulated Box | Box events match the tables |
| needs_person reaches Slack | fleet manager worker | test, then one real message |
| A signed Release reaches every Box | fleet repo `main` | each Box reports the Release |
