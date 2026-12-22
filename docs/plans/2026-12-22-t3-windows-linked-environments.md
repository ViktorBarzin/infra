---
status: done
plan: true
---

# Windows linked environments on VM 300

Agents on the devvm need a real Windows machine to build, test and drive Windows apps. Each devvm user's T3 links to a T3 server on VM 300, so their agents start threads there like on any other machine.

<p class="swatches"><span style="--c:#a5d8ff">users</span> <span style="--c:#d0bfff">our side</span> <span style="--c:#b2f2bb">the system</span> <span style="--c:#ffd8a8">outside service</span> <span class="deny">denied</span></p>

## The whole system

Each user's devvm T3 reaches its own Windows T3 over https through Traefik. Nothing on Windows calls back.

```excalidraw
[
  {"type": "rectangle", "id": "devz", "x": -20, "y": -50, "width": 280, "height": 330, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": -6, "y": -40, "text": "devvm 10.0.10.10", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "t3w", "x": 0, "y": 10, "width": 240, "height": 80, "backgroundColor": "#d0bfff", "label": {"text": "wizard's T3", "fontSize": 18}},
  {"type": "rectangle", "id": "t3e", "x": 0, "y": 170, "width": 240, "height": 80, "backgroundColor": "#d0bfff", "label": {"text": "emo's T3", "fontSize": 18}},
  {"type": "rectangle", "id": "trf", "x": 350, "y": 60, "width": 240, "height": 140, "backgroundColor": "#e9ecef", "label": {"text": "Traefik 10.0.20.203\nallowlist: devvm only\nt3-windows[-emo]", "fontSize": 16}},
  {"type": "rectangle", "id": "vmz", "x": 680, "y": -50, "width": 330, "height": 470, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 694, "y": -40, "text": "VM 300 192.168.1.230", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "ww", "x": 710, "y": 10, "width": 270, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "T3 :3773 as wizard", "fontSize": 18}},
  {"type": "rectangle", "id": "we", "x": 710, "y": 170, "width": 270, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "T3 :3774 as Emo", "fontSize": 18}},
  {"type": "rectangle", "id": "lock", "x": 710, "y": 320, "width": 270, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "console lock + Windows-MCP", "fontSize": 16}},
  {"type": "rectangle", "id": "pool", "x": 350, "y": 330, "width": 240, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "Pool ai.viktorbarzin.me", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "t3w"}, "end": {"id": "trf"}, "strokeColor": "#6741d9", "label": {"text": "link, https", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "t3e"}, "end": {"id": "trf"}, "strokeColor": "#6741d9"},
  {"type": "arrow", "start": {"id": "trf"}, "end": {"id": "ww"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "trf"}, "end": {"id": "we"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "we"}, "end": {"id": "pool"}, "strokeColor": "#495057", "label": {"text": "Claude", "fontSize": 14}}
]
```

| Part | Rule |
|---|---|
| Traefik route | `dns_type = "internal"`, allowlist `10.0.10.10/32`, T3's own pairing is the login |
| Windows firewall | ports 3773 and 3774 admit only `10.0.20.0/24` (cluster nodes) |
| Each Windows T3 | Claude only, the user's own Pool Client key, the user's Forgejo token and GitHub PAT, no `gh` token |
| Link | `full-access`, made once from each user's devvm T3 |
| Versions | `t3-autoupdate` runs the deployer after each bump, so both sides run one T3 version |

## The screen

Win10 Pro shows one desktop at a time. One lock decides who uses it.

```excalidraw
[
  {"type": "rectangle", "id": "a", "x": 0, "y": 0, "width": 260, "height": 90, "backgroundColor": "#a5d8ff", "label": {"text": "1. GUI job or Viber send\nasks for the lock", "fontSize": 16}},
  {"type": "rectangle", "id": "b", "x": 360, "y": 0, "width": 260, "height": 90, "backgroundColor": "#d0bfff", "label": {"text": "2. Emo active < 30 min?\nwait, max 10 min", "fontSize": 16}},
  {"type": "rectangle", "id": "c", "x": 720, "y": 0, "width": 260, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "3. tscon to console,\nwork, give screen back", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "a"}, "end": {"id": "b"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "b"}, "end": {"id": "c"}, "strokeColor": "#495057"}
]
```

> [!NOTE]
> VM 300 runs with 12 GB RAM. After a restart the `second-signin` boot task signs Emo in, and `after-restart` restarts his apps. GUI agents, `second-signin`, the Viber deployer and both Viber relays all take the one screen lock.

## Commands

```sh
homelab tf apply t3code
scripts/windows-t3-deploy.py setup --account wizard
scripts/windows-t3-deploy.py setup --account emo
scripts/windows-t3-deploy.py link --account wizard
scripts/windows-t3-deploy.py link --account emo
scripts/windows-t3-deploy.py before-restart   # then qm reboot 300
scripts/windows-t3-deploy.py after-restart
```
