---
status: approved
plan: true
---

# Fewer disk operations on the R730: pods, Postgres and CI

The R730's HDD pairs are limited by operations per second, and most of the steady load comes from short-lived pods, etcd writes and Postgres reads. This plan removes that work at the source, in six units that each end in a measured check.

<p class="swatches"><span style="--c:#a5d8ff">apps</span> <span style="--c:#b2f2bb">the system</span> <span style="--c:#ffd8a8">outside service</span> <span style="--c:#e9ecef">other</span> <span class="deny">removed</span></p>

```stats
149/s | node-disk writes, median hour (baseline)
8.6/s | etcd writes (baseline)
3,438 | CronJob pods a day (baseline)
4.5 GiB | Postgres's own memory (baseline)
```

## Delivery order

Each unit lands, is measured against the baseline, then the next starts. Units 1, 3 and 4 get two blind challengers before they start.

```excalidraw
[
  {"type": "rectangle", "id": "u1", "x": 0, "y": 0, "width": 300, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "1 Quick wins\nCronJob schedules, retirements,\ncontrol-plane leases, CI cuts", "fontSize": 16}},
  {"type": "rectangle", "id": "u2", "x": 350, "y": 0, "width": 300, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "2 Postgres read cuts\nDawarich, Wrongmove indexes,\ndump scope, autovacuum", "fontSize": 16}},
  {"type": "rectangle", "id": "u3", "x": 700, "y": 0, "width": 300, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "3 Pooler\none transaction pooler,\napps move one at a time", "fontSize": 16}},
  {"type": "rectangle", "id": "u4", "x": 0, "y": 170, "width": 300, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "4 ci-route service\nreplaces the relay pipelines,\nrouters by hand", "fontSize": 16}},
  {"type": "rectangle", "id": "u5", "x": 350, "y": 170, "width": 300, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "5 CI scratch folders\nOpenEBS hostpath for CI,\nno helper pods", "fontSize": 16}},
  {"type": "rectangle", "id": "u6", "x": 700, "y": 170, "width": 300, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "6 Event-driven jobs\nfixer, Redis ACL, Kyverno, phpIPAM,\ntripit, Kuma, Nextcloud, Technitium", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "u1"}, "end": {"id": "u2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "u2"}, "end": {"id": "u3"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "u4"}, "end": {"id": "u5"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "u5"}, "end": {"id": "u6"}, "strokeColor": "#495057"}
]
```

## Postgres behind one pooler

Apps keep their own connection pools and connect to the Pooler. Work that needs one session stays on a Direct connection.

```excalidraw
[
  {"type": "rectangle", "id": "apps", "x": 0, "y": 20, "width": 260, "height": 90, "backgroundColor": "#a5d8ff", "label": {"text": "apps incl. Authentik\n(their own pools)", "fontSize": 16}},
  {"type": "rectangle", "id": "direct", "x": 0, "y": 200, "width": 260, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "backups, Vault, Terraform state,\nmigrations, LISTEN", "fontSize": 16}},
  {"type": "rectangle", "id": "pool", "x": 360, "y": 20, "width": 260, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "Pooler, 2 pods\ntransaction mode", "fontSize": 16}},
  {"type": "rectangle", "id": "pg", "x": 720, "y": 110, "width": 260, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "shared Postgres\n~60-140 server connections", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "apps"}, "end": {"id": "pool"}, "strokeColor": "#1971c2", "label": {"text": "new service name", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "pool"}, "end": {"id": "pg"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "direct"}, "end": {"id": "pg"}, "strokeColor": "#495057", "label": {"text": "Direct connection", "fontSize": 14}}
]
```

## A push starts a build without relay pods

One Forgejo webhook reaches ci-route, which applies the Build rules and starts the build. No pipeline pod runs per push.

```excalidraw
[
  {"type": "rectangle", "id": "fj", "x": 0, "y": 60, "width": 220, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "Forgejo push", "fontSize": 16}},
  {"type": "rectangle", "id": "cr", "x": 320, "y": 60, "width": 240, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "ci-route service\nBuild rules, narrow tokens", "fontSize": 16}},
  {"type": "rectangle", "id": "gh", "x": 680, "y": 0, "width": 300, "height": 80, "backgroundColor": "#ffd8a8", "label": {"text": "GitHub workflow\n(hosted runner)", "fontSize": 16}},
  {"type": "rectangle", "id": "ic", "x": 680, "y": 130, "width": 300, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "In-cluster build\n(when minutes run out)", "fontSize": 16}},
  {"type": "rectangle", "id": "relay", "x": 320, "y": 230, "width": 240, "height": 60, "backgroundColor": "#e9ecef", "strokeStyle": "dashed", "label": {"text": "relay pipelines (removed)", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "fj"}, "end": {"id": "cr"}, "strokeColor": "#495057", "label": {"text": "one webhook", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "cr"}, "end": {"id": "gh"}, "strokeColor": "#2f9e44"},
  {"type": "arrow", "start": {"id": "cr"}, "end": {"id": "ic"}, "strokeColor": "#2f9e44"},
  {"type": "arrow", "start": {"id": "fj"}, "end": {"id": "relay"}, "strokeColor": "#e03131", "strokeStyle": "dashed", "endArrowhead": "bar"}
]
```

## CronJob changes

| Change | Jobs |
|---|---|
| Retire | camera-cap, mam-farming-janitor, egress-country-probe, qbittorrent-ratio-monitor, valia-sites-sync, immich-download-truncation, technitium-zone-sync (catalog zones), nextcloud-watchdog (after its root causes) |
| Suspend | saksii-poller, with a note to emo |
| Event-driven | fixer-tick, redis-acl-sync, kyverno post-boot-reconcile, phpipam-import, internal-view-sync, Kuma syncs, tripit's five jobs, net-worth and price sync |
| Loop pod | crowdsec reconcile and ban-widen, netsec-alerts |
| Slower | hourly: archive probe, thumbnails, email roundtrip, DNS stats; 4 h: immich search check; 6 h: netsec-technitium, csi-ghost-reconcile; daily: registry integrity |
| Hand to the CI speed thread | helm-unstick, infra-ci-status, PVC reaper |

## Control plane

| Setting | Target |
|---|---|
| controller-manager, scheduler | no leader election |
| Kyverno, proxmox-csi leases | renew every 30 s |
| apiserver endpoint reconciler | off |
| node heartbeat lease | 120 s |
| External Secrets refresh | slower, except rotating DB passwords |
