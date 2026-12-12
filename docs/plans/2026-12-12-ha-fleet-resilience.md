---
status: done
plan: true
---

# Boxes that survive rough Sites

A Box must keep Home Assistant running through power cuts, lost internet, a moved cable and a hostile Site network. The Box handles each failure itself, records it, and the fleet manager shows it.

<p class="swatches"><span style="--c:#a5d8ff">devices on the Site network</span> <span style="--c:#d0bfff">Fleet admins</span> <span style="--c:#b2f2bb">the Box</span> <span style="--c:#ffd8a8">our services</span> <span class="deny">blocked</span></p>

<details><summary>Summary</summary>
The Box and Home Assistant keep their own Site network addresses. HA keeps every port open; a guard on the Box blocks a device that floods or scans it.
Watchdogs restart a hung Box, VM or HA Core, with backoff. A replugged cable renews both addresses.
Each failure becomes an event in the Box history, which the fleet manager pulls with its status poll and shows on the Box page.
</details>

## Who reaches what on the Site network

The Box answers only SSH and Tailscale. HA answers on every port, behind the guard.

```excalidraw
[
  {"type": "rectangle", "id": "site", "x": 0, "y": 0, "width": 1000, "height": 470, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 14, "y": 10, "text": "Site network (untrusted)", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "dev", "x": 30, "y": 70, "width": 210, "height": 80, "backgroundColor": "#a5d8ff", "label": {"text": "phones, sensors,\nadd-on clients", "fontSize": 16}},
  {"type": "rectangle", "id": "bad", "x": 30, "y": 300, "width": 210, "height": 80, "backgroundColor": "#a5d8ff", "label": {"text": "a device that\nfloods or scans", "fontSize": 16}},
  {"type": "rectangle", "id": "box", "x": 360, "y": 50, "width": 610, "height": 390, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 374, "y": 60, "text": "Box (Ubuntu)", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "guard", "x": 390, "y": 170, "width": 220, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "guard on br0\nstrict: 22, 22222, 4357\ngeneral: every port", "fontSize": 16}},
  {"type": "rectangle", "id": "host", "x": 700, "y": 100, "width": 240, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "Box address\nSSH, Tailscale UDP", "fontSize": 16}},
  {"type": "rectangle", "id": "ha", "x": 700, "y": 290, "width": 240, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "HA address\nevery port", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "dev"}, "end": {"id": "guard"}, "strokeColor": "#1971c2", "label": {"text": "new connections", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "bad"}, "end": {"id": "guard"}, "strokeColor": "#e03131", "strokeStyle": "dashed", "endArrowhead": "bar", "label": {"text": "blocked", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "guard"}, "end": {"id": "host"}, "strokeColor": "#2f9e44"},
  {"type": "arrow", "start": {"id": "guard"}, "end": {"id": "ha"}, "strokeColor": "#2f9e44"}
]
```

| tier | where | a source is blocked when it opens | block |
|---|---|---|---|
| strict | Box SSH 22 (inet input); HA 22222, 4357 (bridge) | more than 5 completed connections a minute to the port | that port, 1 hour |
| general | every other HA port (bridge) | more than 60 completed connections a minute, burst 120 | HA, 10 minutes |
| scan | every HA port (bridge) | more than 20 attempts a minute that HA refuses as closed ports | HA, 10 minutes |
| never | an exempt IP, the Site router, replies, ICMPv6, multicast and broadcast discovery | | |

The guard is a `bridge` table on frames toward the VM's tap, with `nf_conntrack_bridge`; no `br_netfilter`. A source is an IPv4 address or an IPv6 /64. Only completed handshakes count, so a spoofed SYN flood cannot block a real device.
HA bans an IP after 5 failed logins on top of this. Only new connections count, so a long-lived connection never trips the guard.

## What the Box does when something fails

Each line is one event in the Box history.

| failure | the Box | event |
|---|---|---|
| power cut | AC Recovery and POST Behavior "Continue" bring it up; HA starts with it | `power_cut`: no clean-shutdown marker and no crash record; time from the heartbeat file |
| crash, kernel panic, lockup | reboots 10 s after a panic; softdog for PID 1 | `crash`: a pstore record |
| power cut during a kernel install | GRUB falls back to the previous kernel | `fallback_boot` |
| planned reboot | none | `reboot` |
| cable moved | renews the Box and HA addresses (live) | `cable_out`, `cable_in` |
| internet down | HA runs on; Runs and history wait | `link_lost` and `link_back` with the failed hop: Site router, internet or fleet |
| slow line | round-trip time once a minute | `slow_line` when an hour's median is above 500 ms |
| Site DNS fails | public DNS is asked in parallel | none |
| HA page silent 15 min | skips updates, backups, the first 20 min of uptime and the night window; restarts Core, then the VM; backoff 1 h, 4 h, 24 h; stops after 2 VM restarts | `ha_restarted`, `vm_restarted`, `needs_person` |
| VM hangs | i6300esb watchdog resets it | `vm_watchdog` |
| a source trips the guard | blocks it | `blocked` with IP, MAC, tier and port, once per block |

Events go to the journal with the fleet's own message ID. An event logged before the clock was set says so.

## How history and exemptions travel

The worker pulls history with its status poll. An exemption travels like any other site setting.

```excalidraw
[
  {"type": "rectangle", "id": "log", "x": 0, "y": 0, "width": 220, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "Box: journal events\nfleet message ID", "fontSize": 16}},
  {"type": "rectangle", "id": "worker", "x": 360, "y": 0, "width": 240, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "worker: fleet status\nevery 10 min", "fontSize": 16}},
  {"type": "rectangle", "id": "page", "x": 740, "y": 0, "width": 240, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "Box page: history,\nblocked devices", "fontSize": 16}},
  {"type": "rectangle", "id": "admin", "x": 740, "y": 180, "width": 240, "height": 80, "backgroundColor": "#d0bfff", "label": {"text": "Fleet admin:\nexempt a device", "fontSize": 16}},
  {"type": "rectangle", "id": "site", "x": 360, "y": 180, "width": 240, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "site config\n(homelab fleet)", "fontSize": 16}},
  {"type": "rectangle", "id": "guard", "x": 0, "y": 180, "width": 220, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "Box: guard\nexempt IPs", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "worker"}, "end": {"id": "log"}, "startArrowhead": "arrow", "endArrowhead": null, "strokeColor": "#495057", "label": {"text": "events after cursor", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "worker"}, "end": {"id": "page"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "admin"}, "end": {"id": "site"}, "strokeColor": "#6741d9", "label": {"text": "Request", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "guard"}, "end": {"id": "site"}, "startArrowhead": "arrow", "endArrowhead": null, "strokeColor": "#495057", "label": {"text": "next Run", "fontSize": 14}}
]
```

## Build order and proof

Each step lands on its own and is proven before the next.

| step | where | proof |
|---|---|---|
| 1 guard, Box inbound, public DNS | ha-fleet/fleet firewall role | a test device in a network namespace on br0: a flood, a scan and a spoofed flood; an HA app session, an Apple-style multi-port client and discovery pass |
| 2 panic reboot, softdog, VM watchdog, HA restarts, line checks, journal events, `fleet-ops history` | ha-fleet/fleet | sim and ha1: freeze HA Core, hang the VM, cut the uplink, crash the kernel |
| 3 GRUB fallback entry, initrd check before the night reboot | ha-fleet/fleet seal | lab Box: an empty initrd boots the previous kernel and stays sealed |
| 4 history, blocked devices, exemptions | `homelab fleet status`, `homelab fleet exempt`, stacks/ha-fleet, worker, Box page | sim events and an exempt flood on the Box page |
| 5 offline alert after 1 hour; Installer page asks for AC Recovery, POST Behavior and a 50 Mbit/s line | worker, Installer page | a Box offline 61 minutes posts once |
| 6 ha1 hands-on | ha1 with Viktor | power cut and cable pull, both in the Box history |

Pages: https://pages.viktorbarzin.me/shared/2026-12-08-ha-fleet/resilience.html. Lines: installs need 50 Mbit/s. Daily operation promises 10 Mbit/s down and 2 up. Our downloads have no cap and stay in the night window.
