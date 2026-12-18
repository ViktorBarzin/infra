---
status: done
plan: true
---

# The Sofia Flint's settings move into its own UIs

Today `provision.sh` writes settings that GL's UI cannot show, so the UI shows 0 port forwards and the wrong DNS servers. After this plan, each setting lives in a UI that shows and edits it, and the scripts keep only what no UI can hold.

<p class="swatches"><span style="--c:#d0bfff">admins</span> <span style="--c:#b2f2bb">owner after the move</span> <span style="--c:#e9ecef">unchanged</span></p>

## Who owns what

Each box owns the settings in it. `provision.sh` keeps files and checks only.

```excalidraw
[
  {"type": "rectangle", "id": "admin", "x": 380, "y": 0, "width": 240, "height": 70, "backgroundColor": "#d0bfff", "label": {"text": "Viktor, emo", "fontSize": 18}},
  {"type": "rectangle", "id": "gl", "x": 0, "y": 160, "width": 300, "height": 260, "backgroundColor": "#b2f2bb", "label": {"text": "GL UI\n\n23 port forwards\nDNS upstreams\nalready: Wi-Fi, 52 reservations,\nDHCP pool, guest net, HW NAT", "fontSize": 16}},
  {"type": "rectangle", "id": "luci", "x": 350, "y": 160, "width": 300, "height": 260, "backgroundColor": "#b2f2bb", "label": {"text": "LuCI (new, :8443)\n\n7 static routes\nUPnP\nNo-IP DDNS", "fontSize": 16}},
  {"type": "rectangle", "id": "prov", "x": 700, "y": 160, "width": 300, "height": 260, "backgroundColor": "#e9ecef", "label": {"text": "provision.sh\n\nIPv6 tunnel, perimeter rules,\nbans, transit + UPS interfaces,\nbreak-glass WireGuard,\nDNS split-domain lines\nchecks: forwards, DNS order", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "admin"}, "end": {"id": "gl"}, "strokeColor": "#6741d9", "label": {"text": "edit", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "admin"}, "end": {"id": "luci"}, "strokeColor": "#6741d9", "label": {"text": "edit", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "prov"}, "end": {"id": "gl"}, "strokeColor": "#495057", "strokeStyle": "dashed", "label": {"text": "WARNING on drift", "fontSize": 16}}
]
```

| Setting | Owner after | Note |
|---|---|---|
| Port forwards | GL UI | `/etc/config/port_forward`, DNAT by GL's `port_forward.ko`. TURN 49152-49252 is two entries: the form takes at most 100 ports |
| `nat_port_forwards.yml` `public:` | stays | `provision.sh` warns when the UI list differs; ADR-0049 amended |
| DNS upstreams | GL DNS page, manual | Listed backwards: Server 1 Quad9, Server 2 Technitium. dnsmasq asks the last one first |
| Routes, UPnP, DDNS | LuCI | Already in uci; `provision.sh` creates a missing route only |
| Transit and UPS interfaces, `bgwg` | `provision.sh` | LuCI's Interfaces page converts GL's `ifname` options and restarts the network first |
| Remote access | GL UI, unchanged | SSH stays on; outage path is break-glass WireGuard UDP 51830 |

## Forward cutover

The scripts change first, then two pilot forwards prove GL's module, then the rest move one at a time.

```excalidraw
[
  {"type": "rectangle", "id": "s1", "x": 0, "y": 0, "width": 230, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "1. Scripts read\nboth forward lists", "fontSize": 16}},
  {"type": "rectangle", "id": "s2", "x": 260, "y": 0, "width": 230, "height": 110, "backgroundColor": "#d3f9d8", "label": {"text": "2. Pilot: 2 forwards\nin GL UI", "fontSize": 16}},
  {"type": "rectangle", "id": "s3", "x": 520, "y": 0, "width": 230, "height": 110, "backgroundColor": "#d3f9d8", "label": {"text": "3. Test from mx2,\nLAN, 10/8, ban set", "fontSize": 16}},
  {"type": "rectangle", "id": "s4", "x": 780, "y": 0, "width": 230, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "4. Move 21 more,\nprobe each from mx2", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "s1"}, "end": {"id": "s2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s2"}, "end": {"id": "s3"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s3"}, "end": {"id": "s4"}, "strokeColor": "#495057"}
]
```

Until the last forward moves, the scripts read both `sofia_pf_*` and `port_forward`. Pilots: shadowsocks 70 to 8388 (remap, TCP and UDP) and coturn 3478 (STUN answers).

| Pilot check | Pass when |
|---|---|
| GL accepts `172.31.255.2` as the target | The entry saves; otherwise stop and keep the scripts |
| From mx2, after `conntrack -D` for the port | TCP connects; a STUN request to 3478 gets an answer |
| Client address | `tcpdump` on `br-lan` shows mx2's own address going to `172.31.255.2` |
| mx2 address in `sofia_ban4` | A new connection fails |
| From rpi-sofia (LAN) and the devvm (10/8) | The public address reaches the service |
| After 443 moves | The same download from mx2 runs at the same speed, and `hnat` has entries for it |

Each moved port gets `conntrack -D`, then a probe from mx2; TURN is probed at 49152 and 49252. A failed check: delete the GL entries, then run `provision.sh` from commit `11ba467e1`, which puts every `sofia_pf_*` back. I hold `presence claim device:flint-sofia` for the whole move.

## DNS and LuCI checks

GL's DNS code writes `noresolv` and `rebind_protection`, and `gl_dns` runs it again at boot.

| Check | Pass when |
|---|---|
| After a save of GL's DNS page, and after `/etc/init.d/gl_dns restart` | `noresolv=1`, `strictorder=1`, `serversfile` set, rebind protection off |
| dnsmasq log `using nameserver` | `10.0.20.201` comes before `9.9.9.9` |
| An internal-only `viktorbarzin.me` name and `idrac.viktorbarzin.lan` | Both get internal addresses |
| A route edit in LuCI (Vermont route) | A hotplug script on the Flint puts the lost route back within seconds |

## Changes in the repo

| File | Change |
|---|---|
| `sofia-perimeter.firewall` | The 10/8 hairpin reads `port_forward`, and `sofia_pf_*` until the move ends; test first |
| `provision.sh` | Stops writing forwards and DNS upstreams. Creates routes, interfaces and `bgwg` only when they are missing, never over a LuCI edit. Installs a route-repair hotplug script. Warns on forward drift, on the DNS options above, on missing LuCI packages, and on `miniupnpd` or `ddns` not enabled |
| `forwards.py` | Renders the expected list for the check; a split range counts as one |
| `stacks/infra-map/files/sofia_flint_topology.sh` | Reads `port_forward`; the pinned key is renewed |
| Docs | `networking.md`, `breakglass-ssh.md`, ADR-0049 amendment |

LuCI comes from GL's Advanced page only, plus `luci-app-upnp`, `luci-app-ddns` and `luci-proto-wireguard` from GL's feed. A firmware upgrade removes them; the config stays, and `provision.sh` warns.

## As built, 2026-12-18

| Step | Result |
|---|---|
| DNS page | Done. The right-looking order sent lookups to Quad9 first for 48 s; rolled back, then set backwards |
| LuCI | Installed. Interfaces page not used (migration prompt) |
| Forwards | 23 in GL's page, 0 fw3 redirects. Same banners and codes from mx2, the LAN and 10/8 as before |
| LAN hairpin | GL's module does not source-NAT; `sofia-perimeter` now covers `192.168.1.0/24` |
| Ban, client address, hardware NAT | Ban blocks a GL forward; OPNsense sees the real source; the chip offloads 443 flows |
| Route repair | Hotplug script plus a cron run every minute; a deleted route came back in 55 s |
