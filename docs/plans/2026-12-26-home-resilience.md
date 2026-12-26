---
status: approved
plan: true
---

# Home internet that outlives the homelab, and a way in when it is down

On 26.12 the R730 was off for five hours. The internet line stayed up, but household DNS failed, and nobody could reach Claude to fix it. This plan keeps home internet and DNS up without the homelab. It also gives Viktor a Claude outside Sofia that can still reach the home network.

<p class="swatches"><span style="--c:#a5d8ff">household</span> <span style="--c:#d0bfff">Viktor</span> <span style="--c:#b2f2bb">new parts</span> <span style="--c:#ffd8a8">outside service</span> <span style="--c:#e9ecef">existing</span></p>

## Household DNS

The home router answers every household lookup itself. Only homelab names go to Technitium.

```excalidraw
[
  {"type": "rectangle", "id": "dev", "x": 0, "y": 90, "width": 200, "height": 80, "backgroundColor": "#a5d8ff", "label": {"text": "Household devices", "fontSize": 18}},
  {"type": "rectangle", "id": "rz", "x": 270, "y": 0, "width": 330, "height": 330, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 284, "y": 10, "text": "Home router (Flint 4)", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "agh", "x": 315, "y": 60, "width": 240, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "AdGuard Home :53\nblocklists, RAM log", "fontSize": 16}},
  {"type": "rectangle", "id": "wd", "x": 315, "y": 210, "width": 240, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "Watchdog: if AGH dies,\ndnsmasq + public DNS", "fontSize": 16}},
  {"type": "rectangle", "id": "pub", "x": 700, "y": 0, "width": 260, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "Quad9 + Cloudflare\n(encrypted, parallel)", "fontSize": 16}},
  {"type": "rectangle", "id": "tech", "x": 700, "y": 140, "width": 260, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "Technitium (cluster)\n.lan, reverse, inner .me", "fontSize": 16}},
  {"type": "rectangle", "id": "ns", "x": 700, "y": 280, "width": 260, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "netsec ClickHouse\n(pulls AGH log/min)", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "dev"}, "end": {"id": "agh"}, "strokeColor": "#1971c2", "label": {"text": "DNS", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "agh"}, "end": {"id": "pub"}, "strokeColor": "#2f9e44", "label": {"text": "internet names", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "agh"}, "end": {"id": "tech"}, "strokeColor": "#495057", "label": {"text": "fallback: public", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "ns"}, "end": {"id": "agh"}, "strokeColor": "#495057"}
]
```

## Two internet lines

The router fails over to the Vermont complex line through rpi-sofia. It returns to A1 when A1 recovers.

```excalidraw
[
  {"type": "rectangle", "id": "fl", "x": 0, "y": 100, "width": 220, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "Home router", "fontSize": 18}},
  {"type": "rectangle", "id": "a1", "x": 420, "y": 0, "width": 240, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "A1 line (main)", "fontSize": 18}},
  {"type": "rectangle", "id": "pi", "x": 300, "y": 200, "width": 240, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "rpi-sofia guestns\nNAT, rate cap", "fontSize": 16}},
  {"type": "rectangle", "id": "pr", "x": 640, "y": 200, "width": 260, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "Complex Prolan line\n(Backup WAN)", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "fl"}, "end": {"id": "a1"}, "strokeColor": "#2f9e44", "label": {"text": "WAN1", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "fl"}, "end": {"id": "pi"}, "strokeColor": "#495057", "label": {"text": "VLAN on LAN3", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "pi"}, "end": {"id": "pr"}, "strokeColor": "#495057", "label": {"text": "100M", "fontSize": 14}}
]
```

## The way in

Viktor joins the tailscale.com tailnet and opens T3. Claude on the break-glass host reaches the home network over the same tailnet.

```excalidraw
[
  {"type": "rectangle", "id": "v", "x": 0, "y": 90, "width": 180, "height": 80, "backgroundColor": "#d0bfff", "label": {"text": "Viktor\nT3 app", "fontSize": 18}},
  {"type": "rectangle", "id": "relay", "x": 250, "y": 90, "width": 180, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "tailscale.com\n(T3 over tailnet)", "fontSize": 16}},
  {"type": "rectangle", "id": "oz", "x": 480, "y": 20, "width": 250, "height": 220, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 494, "y": 30, "text": "OCI Frankfurt", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "bg", "x": 505, "y": 90, "width": 200, "height": 100, "backgroundColor": "#b2f2bb", "label": {"text": "Break-glass host\nT3 + Claude", "fontSize": 18}},
  {"type": "rectangle", "id": "ts", "x": 505, "y": 300, "width": 200, "height": 70, "backgroundColor": "#ffd8a8", "label": {"text": "tailscale.com", "fontSize": 18}},
  {"type": "rectangle", "id": "sz", "x": 800, "y": 0, "width": 230, "height": 400, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 814, "y": 10, "text": "Sofia home LAN", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "flint", "x": 830, "y": 60, "width": 170, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "Flint\nsubnet router", "fontSize": 16}},
  {"type": "rectangle", "id": "pve", "x": 830, "y": 170, "width": 170, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "PVE host", "fontSize": 16}},
  {"type": "rectangle", "id": "idrac", "x": 830, "y": 280, "width": 170, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "iDRAC (R730)", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "v"}, "end": {"id": "relay"}, "strokeColor": "#6741d9"},
  {"type": "arrow", "start": {"id": "bg"}, "end": {"id": "relay"}, "strokeColor": "#495057", "label": {"text": "tailnet", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "bg"}, "end": {"id": "ts"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "flint"}, "end": {"id": "ts"}, "strokeColor": "#495057", "label": {"text": "either WAN", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "bg"}, "end": {"id": "flint"}, "strokeColor": "#2f9e44", "label": {"text": "SSH (tailnet)", "fontSize": 14}}
]
```

## Rules

| Part | Rule |
|---|---|
| AdGuard Home | Answers clients on :53, with no rate limit. Upstreams are Quad9 and Cloudflare over DoH, in parallel, with a 2 s timeout. `.lan` names go to dnsmasq. `viktorbarzin.lan`, private reverse zones and `viktorbarzin.me` go to Technitium, and public resolvers answer when Technitium is silent. |
| Watchdog | If AGH misses 3 probes, the watchdog turns AGH off through uci. dnsmasq then serves with public upstreams. `provision.sh` does not undo that state. |
| Router logs | Syslog goes to Loki and to the NAS Log Center. Nothing is written to the router flash. |
| DNS history | A cluster job reads the AGH query log over SSH into netsec. The Sofia DNS digest reads it there. |
| Backup WAN | Used only when A1 fails, and only by household addresses. Homelab traffic stays on A1. A rate cap keeps bandwidth for the complex cameras. |
| Tailscale | Our own tailscaled service on the router, not GL's app. The ACL is in place before the route. Tailnet Lock is on, with keys on the break-glass host and the Mac. The router node is tagged, so its key does not expire. |
| Break-glass host | Free OCI E2.1.Micro with swap and a CPU keepalive, built from Terraform. It holds its own PVE and router keys and an iDRAC login. T3 is served on the tailnet only. Claude starts only when Viktor opens it. |
| Alerts | A login with the break-glass key on PVE alerts. A daily self-test on the host checks PVE, router, iDRAC and Claude, and an alert fires when it stops reporting. |
| Out of scope | Terminal Lobby on more than one host. |
