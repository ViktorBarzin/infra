---
status: draft
plan: true
---

# Fleet settings: admins choose what each box installs

Fleet admins set packages, host users, the Home Assistant VM size and the time zone in the fleet manager. Every box applies them at its next run, without anyone editing the playbook.

<p class="swatches"><span style="--c:#d0bfff">admins</span> <span style="--c:#b2f2bb">the system</span> <span style="--c:#d3f9d8">a part inside it</span> <span style="--c:#e9ecef">storage</span></p>

## Where settings live

Fleet-wide settings are public; per-site settings stay in each site's private repo. The worker signs every commit with the fleet key.

```excalidraw
[
  {"type": "rectangle", "id": "admins", "x": 0, "y": 120, "width": 200, "height": 80, "backgroundColor": "#d0bfff", "label": {"text": "Fleet admins", "fontSize": 18}},
  {"type": "rectangle", "id": "web", "x": 290, "y": 40, "width": 240, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "Fleet manager\nSettings pages", "fontSize": 18}},
  {"type": "rectangle", "id": "worker", "x": 290, "y": 200, "width": 240, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "Worker\nsigns with fleet key", "fontSize": 18}},
  {"type": "rectangle", "id": "fleetrepo", "x": 640, "y": 40, "width": 300, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "ha-fleet/fleet (public)\nsettings.yml", "fontSize": 16}},
  {"type": "rectangle", "id": "siterepo", "x": 640, "y": 200, "width": 300, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "ha-fleet/site-<slug> (private)\nbranch settings", "fontSize": 16}},
  {"type": "rectangle", "id": "box", "x": 640, "y": 380, "width": 300, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "Box: fleet-pull\nevery 30 minutes", "fontSize": 18}},
  {"type": "arrow", "start": {"id": "admins"}, "end": {"id": "web"}, "strokeColor": "#6741d9", "label": {"text": "save", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "web"}, "end": {"id": "worker"}, "strokeColor": "#495057", "label": {"text": "Request", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "worker"}, "end": {"id": "fleetrepo"}, "strokeColor": "#495057", "label": {"text": "signed commit", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "worker"}, "end": {"id": "siterepo"}, "strokeColor": "#495057", "label": {"text": "signed commit", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "box"}, "end": {"id": "siterepo"}, "strokeColor": "#2f9e44", "label": {"text": "pull, verify", "fontSize": 16}},
  {"type": "arrow", "x": 940, "y": 420, "points": [[0, 0], [80, 0], [80, -340], [0, -340]], "start": {"id": "box"}, "end": {"id": "fleetrepo"}, "strokeColor": "#2f9e44", "label": {"text": "pull, verify", "fontSize": 16}}
]
```

| Setting | Fleet-wide | Per site | Removed from the page |
|---|---|---|---|
| Extra Ubuntu packages | yes | adds to fleet list | uninstalled |
| Host users (SSH keys, sudo without password) | no | yes | account deleted, home kept |
| HA VM memory, cores, disk | yes | overrides | back to the fleet value |
| Time zone | yes | overrides | back to the fleet value |

## How a box applies them

The playbook reads both files, then changes only what differs.

```excalidraw
[
  {"type": "rectangle", "id": "s1", "x": 0, "y": 0, "width": 230, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "1. Pull playbook,\nverify signature", "fontSize": 16}},
  {"type": "rectangle", "id": "s2", "x": 260, "y": 0, "width": 230, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "2. Pull site branch\nsettings, verify", "fontSize": 16}},
  {"type": "rectangle", "id": "s3", "x": 520, "y": 0, "width": 230, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "3. Merge: defaults <\nfleet < site", "fontSize": 16}},
  {"type": "rectangle", "id": "s4", "x": 780, "y": 0, "width": 230, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "4. Apply; restart HA VM\nonly if size changed", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "s1"}, "end": {"id": "s2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s2"}, "end": {"id": "s3"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s3"}, "end": {"id": "s4"}, "strokeColor": "#495057"}
]
```

| Rule | Why |
|---|---|
| The page refuses the fleet's own packages and the users `root` and `fleet` | a setting cannot break the box |
| The disk can only grow | shrinking a VM disk loses data |
| An unsigned settings commit is ignored; the box keeps its last good settings | the box's deploy key can push to its site repo, but it cannot sign |
| The box records what it manages in `/var/lib/ha-fleet/managed.json` | removal touches only what settings added |
| A new box gets its settings at its first run | it pulls the site branch like any other run |
