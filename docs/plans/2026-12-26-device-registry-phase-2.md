---
status: executing
plan: true
---

# Device registry phase 2: roles at every site

Sofia, Valchedrym and Mladost 3 give every device full homelab access today. Phase 2 gives them London's model, where a device is a guest until it has a role, adds roles on the tailnet, and gives the app its final name.

<details><summary>Summary</summary>
Phase 1 (`2026-12-26-device-registry.md`) is live: London manages and enforces, Sofia observes. Phase 2 is the wifi spec's steps 3, 4, 6, 8 and 9 (wifi repo, `specs/001-device-registry/plan.md`). Decision: ADR-0059. Viktor approved this plan on 2026-12-26.
</details>

## Order of work

Each site logs for 7 days before it enforces. Enforce starts only after 3 days with no unexplained would-block count.

```excalidraw
[
  {"type": "rectangle", "id": "s1", "x": 0, "y": 0, "width": 170, "height": 70, "backgroundColor": "#a5d8ff", "label": {"text": "1 Rename", "fontSize": 18}},
  {"type": "rectangle", "id": "s2", "x": 210, "y": 0, "width": 170, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "2 Sofia log\n7 days", "fontSize": 18}},
  {"type": "rectangle", "id": "s3", "x": 420, "y": 0, "width": 170, "height": 70, "backgroundColor": "#d0bfff", "label": {"text": "3 Review roles", "fontSize": 18}},
  {"type": "rectangle", "id": "s4", "x": 630, "y": 0, "width": 170, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "4 Sofia enforce", "fontSize": 18}},
  {"type": "rectangle", "id": "s5", "x": 210, "y": 120, "width": 170, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "5 Tailnet roles", "fontSize": 18}},
  {"type": "rectangle", "id": "s6", "x": 630, "y": 120, "width": 170, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "6 Valchedrym,\nMladost 3", "fontSize": 18}},
  {"type": "arrow", "start": {"id": "s1"}, "end": {"id": "s2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s2"}, "end": {"id": "s3"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s3"}, "end": {"id": "s4"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s1"}, "end": {"id": "s5"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s4"}, "end": {"id": "s6"}, "strokeColor": "#495057"}
]
```

## Steps

| Step | Build | Check | Undo |
|---|---|---|---|
| 1. Rename | New host name `devices.viktorbarzin.me` and an A record to `10.0.20.215`. Browser pages redirect. `/api/router/` stays on the old name, because the routers' curl does not follow redirects. | A London guest signs in. Both routers sync. | Put the old host back. |
| 2. Sofia log | A rule only for connections that a Sofia LAN device starts (`-s 192.168.1.0/24`). A heartbeat line with mode and rule. Import of the 53 reservations with the approved names. A section with two MACs stays one reservation. | Leases still issued. One rule. Counts per device. | `/etc/site-agent.force-log` on the router. |
| 3. Review | One list: device, counts, proposed role. | Viktor approves. Emil signs in. | Change a role. |
| 4. Sofia enforce | Nothing new. | 3 days with a heartbeat and no unexplained count. | The force-log file, or mode log. |
| 5. Tailnet | Registry push. Admin as two half ranges (`0.0.0.0/1`, `128.0.0.0/1`), because Headscale rejects `0.0.0.0/0`. The registry is the only writer. A drift alert. The mode switch happens while Headscale is stopped. | A probe node cannot reach the API server. The live policy equals the base plus roles. | Load the base policy from Vault. |
| 6. Small routers | Rule counters, a 60 s poll, conntrack. | Valchedrym keeps 4 MB available over 24 h with the agent, else it stays unmanaged. | Remove the agent. |

Connections that the homelab starts toward a site stay open. Traefik reaching ha-sofia and the cluster polling the NAS and the SNMP devices are examples.

## Inventory and names

Viktor reviewed every device at the four sites on 2026-12-26. The import uses these names.

| Site | Names | Owners |
|---|---|---|
| Sofia | The current DNS names, except `ipad`→`emo-ipad`, `iphone`→`valia-iphone`, `home-assistant`→`ha-sofia`, `pfsense-wan`→`opnsense-wan`. `proxmox` and `rpi-sofia` stay, because infra config uses them. `192.168.1.200` is `hydrawise`. | Emil, Valia, Viktor, Anca |
| London | The registry's names, plus `ha-london`, `apollo-air-1`, `anca-phone`, `iphone-old`. | Viktor, Anca (applied 2026-12-26) |
| Valchedrym | `valchedrym-alarm`, `valchedrym-video`, `valchedrym-termoregulator`. | none |
| Mladost 3 | `portal-mladost3`, `a55-na-milka`, `tv-mladost3`. | Milka |

Devices with two MACs stay one Known device: `rpi-sofia`, `sony-tv-hol`, `marantz-player`, `anca-mba`, `re605x-extender`. The RE605X extender answers with its own MAC for the device behind it at `192.168.1.95`.

Presence: phones only. Anca has presence in both houses.

## Monitoring

`SiteAgentSyncStale` per site (exists). Would-block counts in `/admin`. New: a Headscale policy drift alert, a push-age alert, and an API key expiry alert.
