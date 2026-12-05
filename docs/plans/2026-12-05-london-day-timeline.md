---
status: executing
plan: true
---

# London Day timeline: record each step of Viktor's day

Viktor wants a record of his day, from Wake to Asleep, with no new pushes and no actions in the flat. ha-london records each Day step and shows the last 7 days on a Day tab, so later actions can start from real data.

## In numbers

```numbers
caption: Measured on 2026-12-05 after the build and the backfill of the week before.
rows:
  - {label: Day steps recorded, before: "0", after: "10 kinds"}
  - {label: Events in the backfill, before: "0", after: "55"}
  - {label: New pushes to the phone, before: "0", after: "0"}
  - {label: Sofia cameras with face recognition, before: "0", after: "0"}
  - {label: Kitchen camera internet access, before: "open", after: "blocked"}
```

## The system, with the change on it

```topology
caption: ha-london collects steps from the phone, the bike and Frigate, and stores them in Postgres in Sofia.
direction: TD
groups:
  - {id: london, label: London flat}
  - {id: sofia, label: Sofia cluster}
nodes:
  - {id: phone, label: iPhone companion app, note: "Focus, location, battery", group: london, state: same}
  - {id: bike, label: Cowboy bike, group: london, state: same}
  - {id: cam, label: Kitchen camera, note: "VStarcam, no internet", group: london, state: new, risk: medium}
  - {id: flint, label: Flint router, note: "one new tunnel rule, one block rule", group: london, state: changed, risk: medium}
  - {id: ha, label: ha-london, note: package day_timeline, group: london, state: changed, risk: low}
  - {id: frigate, label: Frigate, note: "camera london_kitchen, face Viktor", group: sofia, state: changed, risk: medium}
  - {id: pg, label: Postgres ha_london, note: table day_step, group: sofia, state: changed, risk: low}
  - {id: dash, label: Location dashboard, note: Day tab, group: london, state: new, risk: low}
edges:
  - {from: phone, to: ha, state: same}
  - {from: bike, to: ha, state: same}
  - {from: frigate, to: cam, state: new, label: RTSP over the tunnel}
  - {from: ha, to: frigate, state: new, label: first sighting since Wake}
  - {from: ha, to: pg, state: new, label: day steps}
  - {from: ha, to: dash, state: new}
checks:
  - {node: pg, text: The backfill wrote 55 events for the week before, status: passed}
  - {node: dash, text: The Day tab shows today and the 7-day table, status: passed}
  - {node: cam, text: "Factory password refused; cloud calls unanswered; RTSP from Sofia works", status: passed}
  - {node: frigate, text: 8 of 10 morning visits recognised in week 1, status: open}
  - {node: ha, text: "5 real days, 3 workdays, every step within 5 min (bike 15)", status: open}
left_out:
  - Brushing step, because the Sonicare 5300 has no Bluetooth
  - A morning briefing push
  - Hand-made iPhone Shortcuts
  - Actions in the flat
```

## Decisions

```decision
- question: What does phase 1 do with a Day step?
  options:
    - {name: Record and show it only, chosen: true}
    - {name: Act on it, note: "actions come later, one at a time, when Viktor asks"}
  why: Viktor gets many notifications already and wants data first.
- question: How is the Morning kitchen visit detected?
  options:
    - {name: Frigate face recognition on a spare camera, chosen: true}
    - {name: A motion sensor, note: cannot tell who is in the kitchen}
  why: The camera exists and Frigate already runs on a GPU in Sofia.
- question: What if face recognition misses visits?
  options:
    - {name: Fall back to a person after Wake while the others are away or asleep, chosen: true}
    - {name: Keep tuning faces, note: no end point}
  why: Below 8 of 10 in week 1 the fallback is more reliable.
- question: Where do the steps live?
  options:
    - {name: Table day_step in ha_london Postgres, kept long term, chosen: true}
    - {name: HA history only, note: the recorder purges it}
  why: Later actions and trends need months of data.
- question: How is the camera locked down?
  options:
    - {name: New admin password in Vault and no internet on the Flint, chosen: true}
    - {name: Factory password, note: anyone on the Wi-Fi can open it}
  why: The camera phones home to its maker's cloud.
```

## Order of work

```timeline
caption: Each step can be undone. Rows in day_step are kept even if the package goes.
steps:
  - {when: "2026-12-05", what: "Package, table, backfill and Day tab on ha-london", rollback: delete the package and the view}
  - {when: "2026-12-05", what: "Flint rule so ha-london reaches Frigate on Traefik", rollback: remove the rule and run provision.sh}
  - {when: "2026-12-05", what: "Camera password, internet block and fixed address", rollback: delete the traffic rule}
  - {when: "2026-12-05", what: "Frigate camera london_kitchen and face Viktor", rollback: "delete camera london_kitchen and turn face_recognition off, through the config API"}
  - {when: week 1, what: "Done test over 5 real days and Viktor's sign-off", ponr: true}
```

## Configuration

```config
- {key: face_recognition.enabled, where: Frigate config.yml, old: "false", new: "true, off on each Sofia camera"}
- {key: cameras.london_kitchen, where: Frigate config.yml, old: "-", new: "detect 1280x720 at 5 fps; record, snapshots, review off"}
- {key: london_roles lr_infra_ha, where: scripts/london-flint/london-roles.sh, old: "-", new: "10.0.20.203 tcp 443"}
- {key: kitchen_cam_no_wan, where: Flint firewall rule, old: "-", new: "lan to wan REJECT for the camera's MAC"}
- {key: zone.office, where: ha-london zones, old: "-", new: "51.5256, -0.1402, 150 m"}
```

## Commands

```sh
cd ~/code/infra/scripts/ha-london/day_timeline && python3 -m pytest -q test_day_step.py
scripts/london-flint/provision.sh
```
