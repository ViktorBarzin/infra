---
status: approved
plan: true
---

# Most apps stay up while the R730 is off

Every service runs on one Dell R730 in Sofia, so its maintenance takes everything down. During a planned window, every app that fits runs read-write on the Dell Precision in London. The other sites show saved pages.

<p class="swatches"><span style="--c:#a5d8ff">visitors</span> <span style="--c:#b2f2bb">the island</span> <span style="--c:#ffd8a8">Cloudflare</span> <span style="--c:#e9ecef">existing homelab</span> <span class="deny">refused</span></p>

<details><summary>Summary</summary>
One command, <code>homelab maintenance start</code>, wakes the Precision and copies every app that passes the rules there by tier. It then moves the existing Cloudflare tunnels to it. The R730 can then go off. <code>homelab maintenance end</code> copies the data back and switches the Precision off. Unplanned outages get saved pages only.
</details>

## A normal day

The Precision is off at its smart plug. Sofia serves every host through its own tunnel connectors.

```excalidraw
[
  {"type": "rectangle", "id": "users", "x": 0, "y": 150, "width": 180, "height": 80, "backgroundColor": "#a5d8ff", "label": {"text": "Visitors", "fontSize": 18}},
  {"type": "rectangle", "id": "cf", "x": 260, "y": 150, "width": 200, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "Cloudflare tunnels\n+ outage Worker", "fontSize": 16}},
  {"type": "rectangle", "id": "sofia", "x": 540, "y": 0, "width": 460, "height": 400, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 554, "y": 10, "text": "Sofia: Dell R730", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "sconn", "x": 580, "y": 60, "width": 180, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "Sofia connectors", "fontSize": 16}},
  {"type": "rectangle", "id": "traefik", "x": 810, "y": 60, "width": 160, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "Traefik", "fontSize": 16}},
  {"type": "rectangle", "id": "apps", "x": 810, "y": 175, "width": 160, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "Vaultwarden, shop,\nother sites", "fontSize": 16}},
  {"type": "rectangle", "id": "data", "x": 810, "y": 300, "width": 160, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "Postgres, Garage,\nvolumes", "fontSize": 16}},
  {"type": "rectangle", "id": "london", "x": 540, "y": 440, "width": 460, "height": 140, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 554, "y": 450, "text": "London", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "prec", "x": 580, "y": 490, "width": 390, "height": 70, "backgroundColor": "#e9ecef", "strokeStyle": "dashed", "label": {"text": "Dell Precision: off, plug off", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "users"}, "end": {"id": "cf"}, "strokeColor": "#1971c2", "label": {"text": "HTTPS", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "sconn"}, "end": {"id": "cf"}, "strokeColor": "#495057", "label": {"text": "outbound", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "sconn"}, "end": {"id": "traefik"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "traefik"}, "end": {"id": "apps"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "apps"}, "end": {"id": "data"}, "strokeColor": "#495057"}
]
```

## During a window

The island connectors join the same two tunnels. `island-proxy` signs people in through the Authentik twin and sends moved hosts to their twins. Other hosts go to Sofia, which answers 502.

```excalidraw
[
  {"type": "rectangle", "id": "users", "x": 0, "y": 300, "width": 180, "height": 80, "backgroundColor": "#a5d8ff", "label": {"text": "Visitors", "fontSize": 18}},
  {"type": "rectangle", "id": "cf", "x": 260, "y": 300, "width": 200, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "Cloudflare tunnels\n+ outage Worker", "fontSize": 16}},
  {"type": "text", "x": 260, "y": 395, "text": "502 for other hosts:\nWorker serves saved pages", "fontSize": 16, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "sofia", "x": 540, "y": 0, "width": 460, "height": 160, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 554, "y": 10, "text": "Sofia: R730 off", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "off", "x": 580, "y": 60, "width": 390, "height": 70, "backgroundColor": "#e9ecef", "strokeStyle": "dashed", "label": {"text": "Traefik, apps, Postgres, Vault: off", "fontSize": 16}},
  {"type": "rectangle", "id": "london", "x": 540, "y": 200, "width": 460, "height": 420, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 554, "y": 210, "text": "London: Precision (dell-worker)", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "iconn", "x": 580, "y": 260, "width": 180, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "Island connectors\n(sof, com)", "fontSize": 16}},
  {"type": "rectangle", "id": "proxy", "x": 810, "y": 260, "width": 160, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "island-proxy\n(Caddy)", "fontSize": 16}},
  {"type": "rectangle", "id": "twins", "x": 810, "y": 390, "width": 160, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "Twins by tier:\nuser-facing, internal", "fontSize": 16}},
  {"type": "rectangle", "id": "ipg", "x": 580, "y": 520, "width": 180, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "Island services: Postgres,\nGarage, Redis, Authentik", "fontSize": 14}},
  {"type": "rectangle", "id": "vols", "x": 810, "y": 520, "width": 160, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "Volume copies", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "users"}, "end": {"id": "cf"}, "strokeColor": "#1971c2", "label": {"text": "HTTPS", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "iconn"}, "end": {"id": "cf"}, "strokeColor": "#495057", "label": {"text": "outbound", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "iconn"}, "end": {"id": "proxy"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "proxy"}, "end": {"id": "twins"}, "strokeColor": "#2f9e44", "label": {"text": "moved hosts", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "proxy"}, "end": {"id": "off"}, "strokeColor": "#e03131", "strokeStyle": "dashed", "endArrowhead": "bar", "label": {"text": "other hosts", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "twins"}, "end": {"id": "ipg"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "twins"}, "end": {"id": "vols"}, "strokeColor": "#495057"}
]
```

## Who moves

`check` and `start` sort every app Deployment by these rules. The scheduler places the movers by tier.

```excalidraw
[
  {"type": "rectangle", "id": "all", "x": 0, "y": 120, "width": 200, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "213 app Deployments\nin 146 namespaces", "fontSize": 16}},
  {"type": "rectangle", "id": "rules", "x": 260, "y": 120, "width": 220, "height": 90, "backgroundColor": "#ffd8a8", "label": {"text": "Rules: not excluded,\ndata <= 1 GiB, no MySQL,\nevery name on the island", "fontSize": 14}},
  {"type": "rectangle", "id": "stay", "x": 260, "y": 280, "width": 220, "height": 80, "backgroundColor": "#ffffff", "strokeStyle": "dashed", "label": {"text": "Stay in Sofia:\nsaved pages", "fontSize": 16}},
  {"type": "rectangle", "id": "isl", "x": 540, "y": 0, "width": 320, "height": 330, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 554, "y": 10, "text": "Island tiers, highest first", "fontSize": 18, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "t1", "x": 570, "y": 50, "width": 260, "height": 70, "backgroundColor": "#b2f2bb", "label": {"text": "1. Island services: Authentik,\nPostgres, Redis, Garage, proxy", "fontSize": 14}},
  {"type": "rectangle", "id": "t2", "x": 570, "y": 140, "width": 260, "height": 70, "backgroundColor": "#d3f9d8", "label": {"text": "2. User-facing: public or\nown sign-in (shop, Vaultwarden)", "fontSize": 14}},
  {"type": "rectangle", "id": "t3", "x": 570, "y": 230, "width": 260, "height": 70, "backgroundColor": "#ebfbee", "label": {"text": "3. Internal: forward auth,\nworkers with no host", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "all"}, "end": {"id": "rules"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "rules"}, "end": {"id": "t2"}, "strokeColor": "#2f9e44", "label": {"text": "passes", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "rules"}, "end": {"id": "stay"}, "strokeColor": "#e03131", "strokeStyle": "dashed", "endArrowhead": "bar", "label": {"text": "fails", "fontSize": 16}}
]
```

```stats
40 | Deployments that move today: 34 of the 36 approved, plus workers
24.1 GiB | reserved of 48 GB on the Precision
1 GiB | largest database, volume or bucket that moves
395 MB | Authentik database, copied at start and end
```

## `homelab maintenance start`

Each step checks the one before it and stops on failure. Sofia stays fully up until step 6.

```excalidraw
[
  {"type": "rectangle", "id": "s1", "x": 0, "y": 0, "width": 300, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "1. Set the marker:\nCI refuses every stack", "fontSize": 16}},
  {"type": "rectangle", "id": "s2", "x": 350, "y": 0, "width": 300, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "2. Plug on, Precision joins,\nisland services up", "fontSize": 16}},
  {"type": "rectangle", "id": "s3", "x": 700, "y": 0, "width": 300, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "3. By tier: Sofia app to 0,\ncopy data, start twin", "fontSize": 16}},
  {"type": "rectangle", "id": "s4", "x": 700, "y": 150, "width": 300, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "4. island-proxy and island\nconnectors up, local check", "fontSize": 16}},
  {"type": "rectangle", "id": "s5", "x": 350, "y": 150, "width": 300, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "5. Sofia connectors to 0,\npublic check", "fontSize": 16}},
  {"type": "rectangle", "id": "s6", "x": 0, "y": 150, "width": 300, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "6. Report: R730 safe\nto shut down", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "s1"}, "end": {"id": "s2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s2"}, "end": {"id": "s3"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s3"}, "end": {"id": "s4"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s4"}, "end": {"id": "s5"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s5"}, "end": {"id": "s6"}, "strokeColor": "#495057"}
]
```

| From | Moved hosts reach | Other hosts reach |
|---|---|---|
| Step 3 | twin, through Sofia connectors and Traefik | Sofia |
| Step 5 | twin, through island connectors | Sofia, through `island-proxy` and the site tunnel |
| R730 off | twin | saved page or outage page |
| `end` step 2 | twin, through Sofia connectors | Sofia |
| `end` step 4 | Sofia | Sofia |

## `homelab maintenance end`

The R730 boots first. If a restore check fails, that app stays on its twin and `end` stops.

```excalidraw
[
  {"type": "rectangle", "id": "e1", "x": 0, "y": 0, "width": 300, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "1. R730 boots; the marker\nkeeps moved apps off", "fontSize": 16}},
  {"type": "rectangle", "id": "e2", "x": 350, "y": 0, "width": 300, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "2. Sofia connectors up; island\nconnectors and proxy deleted", "fontSize": 16}},
  {"type": "rectangle", "id": "e3", "x": 700, "y": 0, "width": 300, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "3. Per app: twin to 0,\ncopy data back, check it", "fontSize": 16}},
  {"type": "rectangle", "id": "e4", "x": 700, "y": 150, "width": 300, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "4. Sofia app up,\nCronJobs resumed", "fontSize": 16}},
  {"type": "rectangle", "id": "e5", "x": 350, "y": 150, "width": 300, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "5. Marker cleared, Tether\nresumed, Precision off", "fontSize": 16}},
  {"type": "rectangle", "id": "fail", "x": 700, "y": 300, "width": 300, "height": 90, "backgroundColor": "#ffffff", "label": {"text": "Check fails: twin back up,\nisland data kept, end stops", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "e1"}, "end": {"id": "e2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "e2"}, "end": {"id": "e3"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "e3"}, "end": {"id": "e4"}, "strokeColor": "#2f9e44", "label": {"text": "checks pass", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "e4"}, "end": {"id": "e5"}, "strokeColor": "#495057"},
  {"type": "arrow", "x": 1000, "y": 45, "points": [[0, 0], [60, 0], [60, 300], [0, 300]], "start": {"id": "e3"}, "end": {"id": "fail"}, "strokeColor": "#e03131", "strokeStyle": "dashed", "label": {"text": "fails", "fontSize": 16}}
]
```

## Failure cases

| What happens | Moved apps | Other sites | Who acts |
|---|---|---|---|
| Unplanned R730 outage | saved pages | saved or outage pages | nobody; the Precision stays off |
| `start` fails before an app's copy | stay in Sofia | normal | `abort` undoes the done steps |
| `start` fails after a twin took writes | twin serves through Sofia | normal | `abort` runs `end` for that app |
| A twin's container crashes | restarted in place in seconds | unchanged | nobody |
| A twin's pod is deleted, or the Precision reboots | down until the R730 returns | unchanged | data stays on the State volume |
| London Wi-Fi drops | saved pages until it reconnects | unchanged | nobody |
| The R730 does not boot | the island keeps serving; alert after 12 h | saved pages | fix the R730, then `end` |
| A push to master | unchanged | unchanged | CI refuses every stack until `end` |
| The Precision is full at `start` | lower tiers stay Pending and show saved pages | unchanged | nobody |
| Vault rotates DB passwords on return | unchanged; twins use Secret copies | unchanged | nobody |

## The rules

| Rule | Value |
|---|---|
| List | `maintenance-apps.yaml` excludes namespaces, each with a reason; every other app Deployment that passes moves |
| What moves | PVCs, Garage buckets and the Postgres database at most 1 GiB each; no NFS, no MySQL; no CronJobs |
| Tiers | Island services, then user-facing apps, then internal apps; placement is final once the R730 is off |
| Shared host | the host moves; paths of a Deployment that stays answer 503 |
| Deploy gate | reads the Vault marker only; while the R730 is off Vault is down, so CI refuses every stack |
| Lost during a window | Traefik middlewares, including the Turnstile, Anubis and x402 bot guards, mail, the Authentik worker, Listmonk, Rybbit, GlitchTip and telemetry; sign-in stops while Authentik's database copies |
| Wake | an HA London smart plug and BIOS WakeOnAc; build step 0 picks the plug |
| Saved pages | HTML page loads, 30 days per colo, no `Set-Cookie`, served on 502-504 and 521-523, 530 |
| Before first use | a 2 h drill with the R730 up and the Precision cut off from `10.0.0.0/8` |

Build details: [design](2026-12-21-planned-maintenance-failover-design.md). Why this shape: [ADR-0053](../adr/0053-planned-maintenance-runs-listed-apps-on-an-island.md), [ADR-0055](../adr/0055-maintenance-moves-everything-that-fits-by-tier.md).
