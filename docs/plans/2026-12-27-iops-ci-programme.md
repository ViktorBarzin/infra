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

Each unit lands, is measured against the baseline, then the next starts. Two blind challengers reviewed units 1, 3 and 4.

```excalidraw
[
  {"type": "rectangle", "id": "u1", "x": 0, "y": 0, "width": 300, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "1 Quick wins\nCronJob schedules, retirements,\ncontrol-plane leases, CI cuts", "fontSize": 16}},
  {"type": "rectangle", "id": "u2", "x": 350, "y": 0, "width": 300, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "2 Postgres read cuts\nDawarich, Wrongmove indexes,\ndump scope, autovacuum", "fontSize": 16}},
  {"type": "rectangle", "id": "u3", "x": 700, "y": 0, "width": 300, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "3 Postgres connections\napps close idle connections,\nAuthentik pooler in transaction mode", "fontSize": 16}},
  {"type": "rectangle", "id": "u4", "x": 0, "y": 170, "width": 300, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "4 ci-route service\nreplaces the relay pipelines,\nrouters by hand", "fontSize": 16}},
  {"type": "rectangle", "id": "u5", "x": 350, "y": 170, "width": 300, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "5 CI scratch folders\nOpenEBS hostpath for CI,\nno helper pods", "fontSize": 16}},
  {"type": "rectangle", "id": "u6", "x": 700, "y": 170, "width": 300, "height": 110, "backgroundColor": "#b2f2bb", "label": {"text": "6 Event-driven jobs\nfixer, Redis ACL, Kyverno, phpIPAM,\ntripit, Kuma, Nextcloud, Technitium", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "u1"}, "end": {"id": "u2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "u2"}, "end": {"id": "u3"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "u4"}, "end": {"id": "u5"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "u5"}, "end": {"id": "u6"}, "strokeColor": "#495057"}
]
```

## Postgres connections

Apps close idle connections themselves. Authentik keeps its own pooler, so no other app can take its connections.

```excalidraw
[
  {"type": "rectangle", "id": "apps", "x": 0, "y": 20, "width": 280, "height": 90, "backgroundColor": "#a5d8ff", "label": {"text": "apps\nidle connections close after 30-300 s", "fontSize": 16}},
  {"type": "rectangle", "id": "ak", "x": 0, "y": 200, "width": 280, "height": 90, "backgroundColor": "#a5d8ff", "label": {"text": "Authentik", "fontSize": 16}},
  {"type": "rectangle", "id": "akp", "x": 360, "y": 200, "width": 260, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "Authentik's own pooler\ntransaction mode", "fontSize": 16}},
  {"type": "rectangle", "id": "pg", "x": 720, "y": 110, "width": 260, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "shared Postgres\nslots reserved for Authentik", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "apps"}, "end": {"id": "pg"}, "strokeColor": "#1971c2"},
  {"type": "arrow", "start": {"id": "ak"}, "end": {"id": "akp"}, "strokeColor": "#1971c2"},
  {"type": "arrow", "start": {"id": "akp"}, "end": {"id": "pg"}, "strokeColor": "#495057"}
]
```

## A push starts a build without relay pods

One Forgejo webhook reaches ci-route. It builds only listed repos, waits for the GitHub mirror, and rebuilds any push it missed.

```excalidraw
[
  {"type": "rectangle", "id": "fj", "x": 0, "y": 60, "width": 220, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "Forgejo push", "fontSize": 16}},
  {"type": "rectangle", "id": "cr", "x": 320, "y": 60, "width": 240, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "ci-route service\nopt-in Build rules, backstop", "fontSize": 16}},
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
| Kyverno leases | renew every 30 s |
| proxmox-csi leases | lease 120 s, renew deadline 90 s, renew every 30 s |
| node heartbeat lease | 80 s; node grace period 100 s, set first |
| External Secrets refresh | dropped (Viktor 2026-12-28: under 1% of etcd writes for 120 stack edits) |

## CI scratch folders (unit 5, live 2026-12-28)

Every Woodpecker workspace claim uses the StorageClass `ci-scratch` (`stacks/openebs-hostpath`, OpenEBS LocalPV Hostpath 4.6.0 in node-deployment mode, unprivileged, analytics off). The provisioner pod on each CI node makes and deletes the folders itself, so local-path starts no helper pods for CI. local-path stays for the Maintenance window's Twin volumes.

| Measure (kube-apiserver audit log) | Before, local-path | After, ci-scratch |
|---|---|---|
| Helper pods in `local-path-storage` per hour | 42 mean, 33 median (12-27 15:00 to 12-28 12:00) | 0 (13:15 to 14:15, 40 workflows) |
| Pods per workspace claim | 2 helpers (102 for 51 claims, 12-28 10:00 to 12:00) | 0 |
| Provisioning event writes per claim | 1 | 3, one per provisioner pod |
