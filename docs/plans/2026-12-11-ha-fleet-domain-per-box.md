---
status: executing
plan: true
---

# A domain for each Home Assistant box

Different clients want their boxes under their own company domain. With this plan, each box has its own domain, and the fleet default covers every box that does not choose one.

<p class="swatches"><span style="--c:#d0bfff">admins</span> <span style="--c:#b2f2bb">the system</span></p>

<details><summary>Summary</summary>
The Connections page sets the fleet default domain and prefix.
A box page can set its own domain and prefix, or follow the default.
A change moves only the boxes it applies to, with a new tunnel and no downtime.
</details>

## Where a box's address comes from

A box uses its own choice when it has one, and the fleet default when it does not.

```excalidraw
[
  {"type": "rectangle", "id": "admin", "x": 0, "y": 150, "width": 180, "height": 80, "backgroundColor": "#d0bfff", "label": {"text": "Fleet admin", "fontSize": 18}},
  {"type": "rectangle", "id": "conn", "x": 280, "y": 40, "width": 260, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "Connections page\nfleet default:\nviktorbarzin.me, fleet-", "fontSize": 16}},
  {"type": "rectangle", "id": "page", "x": 280, "y": 250, "width": 260, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "Box page\nown choice:\nclient.example, no prefix", "fontSize": 16}},
  {"type": "rectangle", "id": "b1", "x": 680, "y": 0, "width": 300, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "box 1, follows default\nfleet-box1.viktorbarzin.me", "fontSize": 16}},
  {"type": "rectangle", "id": "b2", "x": 680, "y": 110, "width": 300, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "box 2, follows default\nfleet-box2.viktorbarzin.me", "fontSize": 16}},
  {"type": "rectangle", "id": "b3", "x": 680, "y": 265, "width": 300, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "box 3, own choice\nbox3.client.example", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "admin"}, "end": {"id": "conn"}, "strokeColor": "#6741d9"},
  {"type": "arrow", "start": {"id": "admin"}, "end": {"id": "page"}, "strokeColor": "#6741d9"},
  {"type": "arrow", "start": {"id": "conn"}, "end": {"id": "b1"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "conn"}, "end": {"id": "b2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "page"}, "end": {"id": "b3"}, "strokeColor": "#495057"}
]
```

| Action | Where | Boxes that move |
|---|---|---|
| Change the fleet default | Connections | every box that follows the default |
| Pick a domain for one box | box page | that box only |
| Set a box back to "Fleet default" | box page | that box only |
| Register a new box | /stick | none; the dropdown starts on the fleet default |

## How one box moves

The fleet's one Cloudflare key reaches every client account, so a box can move to any active domain.

```excalidraw
[
  {"type": "rectangle", "id": "s1", "x": 0, "y": 0, "width": 220, "height": 90, "backgroundColor": "#d0bfff", "label": {"text": "1. Admin picks\na domain", "fontSize": 16}},
  {"type": "rectangle", "id": "s2", "x": 260, "y": 0, "width": 220, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "2. New tunnel and\nname in that account", "fontSize": 16}},
  {"type": "rectangle", "id": "s3", "x": 520, "y": 0, "width": 220, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "3. Box switches,\nnew name answers", "fontSize": 16}},
  {"type": "rectangle", "id": "s4", "x": 780, "y": 0, "width": 220, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "4. Old tunnel and\nname are removed", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "s1"}, "end": {"id": "s2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s2"}, "end": {"id": "s3"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s3"}, "end": {"id": "s4"}, "strokeColor": "#495057"}
]
```

| Rule | Why |
|---|---|
| Only domains with status active can be picked | a pending domain does not answer on the internet |
| The prefix is optional and empty by default | the admin chose this for the fleet default |
| Each domain in use gets one login rate limit | the Cloudflare free plan allows one rate-limit rule per domain |
| A failed move keeps the old tunnel | the box stays reachable at its old name |
| The two connection slots are removed | the one key replaces their separate tokens |

## Delivery

1. CLI: `homelab fleet domain default` and `homelab fleet domain set <box>`, with tests against fakes.
2. Terraform `stacks/ha-fleet`: one Cloudflare provider on the fleet key; tunnels keyed by box and generation.
3. Fleet manager: the Connections page, a Domain card on the box page, and the dropdown on /stick.
4. Live test: give a simulated box its own prefix, then set it back to the fleet default. Repeat with a client domain once it is active.

No box is registered today, so the change needs no migration. Register the first box after this ships.
