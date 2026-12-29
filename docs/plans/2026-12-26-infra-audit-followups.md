---
status: executing
plan: true
---

# Infra fixes from the December audit: DNS, Postgres, storage, backups and recovery

The 2026-12-24 audit found a DNS single point of failure and a Postgres near its connection limit. Backups store the same data many times, and nobody has tested the recovery chain. This plan fixes them in four phases, each one checked live before the next starts.

<p class="swatches"><span style="--c:#b2f2bb">changed by this plan</span> <span style="--c:#d0bfff">recovery drill</span> <span style="--c:#e9ecef">existing</span> <span class="deny">no route</span></p>

```stats
2.5 GiB | scheduling room back
≥ 60 | free Postgres slots at the 7-day peak (target)
230 → ~40 GB | per copy of the ClickHouse backup, once the old chains expire (2027-01-30)
16.4 → 9.0 GiB | transcript table on disk (measured)
```

## Four phases

Each phase ends with a live check. Two blind challengers reviewed this plan; their fixes are in the table.

```excalidraw
[
  {"type": "rectangle", "id": "p1", "x": 0, "y": 0, "width": 230, "height": 210, "backgroundColor": "#b2f2bb", "label": {"text": "1. Small fixes\n\nCoreDNS on 3 nodes\nCrowdSec, Wrongmove pools\nrequests and collectors\nforecast alerts\nretirements", "fontSize": 16}},
  {"type": "rectangle", "id": "p2", "x": 270, "y": 0, "width": 230, "height": 210, "backgroundColor": "#b2f2bb", "label": {"text": "2. ClickHouse and DNS\n\nnightly snapshots,\nhard links\nraw netsec backed up\nlines: weekly partitions\nimages stored once\nTechnitium keeps 14 days", "fontSize": 16}},
  {"type": "rectangle", "id": "p3", "x": 540, "y": 0, "width": 230, "height": 210, "backgroundColor": "#d0bfff", "label": {"text": "3. Recovery\n\netcd snapshots\nage-encrypted\nisolated recovery drill\nrunbook fixes", "fontSize": 16}},
  {"type": "rectangle", "id": "p4", "x": 810, "y": 0, "width": 230, "height": 210, "backgroundColor": "#b2f2bb", "label": {"text": "4. Postgres connections\n\nTCP keepalives\nidle timeouts in\napp-kit and TV\n7 days of data\npooler only if needed", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "p1"}, "end": {"id": "p2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "p2"}, "end": {"id": "p3"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "p3"}, "end": {"id": "p4"}, "strokeColor": "#495057"}
]
```

| Phase | Change | Where | Check |
|---|---|---|---|
| 1 | Required CoreDNS anti-affinity; the patch fails loudly and is re-applied after each upgrade | `stacks/technitium/.../coredns.tf`, `k8s-version-upgrade` postflight | 3 CoreDNS pods on 3 nodes |
| 1 | CrowdSec `max_open_conns` cap; Wrongmove role limit covers 3 web pods plus a rollout | `stacks/crowdsec`, `stacks/dbaas/.../app_databases.tf` | backends per user |
| 1 | `sysctl-inotify` init 16Mi/10m; 9 monitoring sidecars request 128Mi | `stacks/monitoring` | `kubectl describe node` |
| 1 | kube-state-metrics: collectors whose output is all dropped are off; dead OpenWrt target gone | `stacks/monitoring` | samples per scrape |
| 1 | Docs call the Synology copy an **On-site copy** | `docs/` prose only | grep |
| 2 | ClickHouse backup adds `langfuse` and raw `netsec`; each night is a `clickhouse-backup` snapshot whose unchanged parts are hard links to the night before, so a quiet night takes about 40 s; each snapshot stands alone; 35 days kept (ADR-0063 amendment) | `stacks/claude-sessions/files/snapshot.sh` | restore a snapshot; delete the older one and restore the newer |
| 2 | `claude.lines` rebuilt once with ingest stopped: weekly partitions, each image stored once by hash, a view gives the verbatim line (ADR-0063) | `stacks/claude-sessions`, `cli/`, restore runbook | hash of every row matches; one pre-rebuild full kept until it does |
| 2 | Technitium Postgres log keeps 14 days, after the rows ClickHouse missed are backfilled (ADR-0062) | `stacks/technitium`, `dns.md`, netsec runbook | per-day counts match; oldest `dns_logs` row |
| 3 | etcd snapshots encrypted with `age` 1.4 to the `terraform_state` recipient; plaintext only in an emptyDir; retention covers `.age`; log line unchanged | `stacks/infra-maintenance`, `restore-etcd.md` | snapshot decrypts and restores in the drill |
| 3 | Recovery drill script and runbook: refuses to run while live Vault or Postgres answers; offline provider cache; records its token source | `scripts/`, `docs/runbooks/` | every Tier-1 `state list` passes |
| 4 | Postgres TCP keepalives; idle timeout in `@viktorbarzin/pg` and TV | `stacks/dbaas`, app-kit, tv | free slots at the 7-day peak |

## Postgres connections

Idle connections fill most slots, so they go first. A pooler is built only if a week of data says so.

```excalidraw
[
  {"type": "rectangle", "id": "s1", "x": 0, "y": 0, "width": 240, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "TCP keepalives\nclose dead sessions", "fontSize": 16}},
  {"type": "rectangle", "id": "s2", "x": 300, "y": 0, "width": 240, "height": 90, "backgroundColor": "#b2f2bb", "label": {"text": "idle timeout in\napp-kit and TV pools", "fontSize": 16}},
  {"type": "rectangle", "id": "s3", "x": 600, "y": 0, "width": 240, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "7 days of\nbackend counts", "fontSize": 16}},
  {"type": "rectangle", "id": "ok", "x": 900, "y": -70, "width": 240, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "≥ 60 free: done", "fontSize": 16}},
  {"type": "rectangle", "id": "pool", "x": 900, "y": 80, "width": 240, "height": 110, "backgroundColor": "#e9ecef", "label": {"text": "< 60 free: new plan\nfor a pooler with the\nchallenger fixes", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "s1"}, "end": {"id": "s2"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s2"}, "end": {"id": "s3"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "s3"}, "end": {"id": "ok"}, "strokeColor": "#2f9e44"},
  {"type": "arrow", "start": {"id": "s3"}, "end": {"id": "pool"}, "strokeColor": "#495057"}
]
```

## Backups and the recovery drill

Every copy now dedupes. The drill restores Vault and the state database on a VM that cannot reach production.

```excalidraw
[
  {"type": "rectangle", "id": "ch", "x": 0, "y": 0, "width": 260, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "ClickHouse\nclaude, langfuse, netsec", "fontSize": 16}},
  {"type": "rectangle", "id": "etcd", "x": 0, "y": 110, "width": 260, "height": 70, "backgroundColor": "#b2f2bb", "label": {"text": "etcd snapshot, age", "fontSize": 16}},
  {"type": "rectangle", "id": "vault", "x": 0, "y": 210, "width": 260, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "Vault raft snapshot", "fontSize": 16}},
  {"type": "rectangle", "id": "pgd", "x": 0, "y": 310, "width": 260, "height": 70, "backgroundColor": "#e9ecef", "label": {"text": "Postgres dumps, age", "fontSize": 16}},
  {"type": "rectangle", "id": "nfs", "x": 400, "y": 120, "width": 220, "height": 120, "backgroundColor": "#e9ecef", "label": {"text": "NFS share\n/srv/nfs", "fontSize": 18}},
  {"type": "rectangle", "id": "sda", "x": 720, "y": 40, "width": 220, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "sda disk", "fontSize": 18}},
  {"type": "rectangle", "id": "syn", "x": 1040, "y": 40, "width": 220, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "Synology\nOn-site copy", "fontSize": 18}},
  {"type": "rectangle", "id": "drill", "x": 720, "y": 260, "width": 220, "height": 100, "backgroundColor": "#d0bfff", "label": {"text": "Drill VM\nvmbr1 tag 99", "fontSize": 18}},
  {"type": "rectangle", "id": "live", "x": 1040, "y": 270, "width": 220, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "live Vault\nand Postgres", "fontSize": 18}},
  {"type": "arrow", "start": {"id": "ch"}, "end": {"id": "nfs"}, "strokeColor": "#495057", "label": {"text": "snapshots + hard links", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "etcd"}, "end": {"id": "nfs"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "vault"}, "end": {"id": "nfs"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "pgd"}, "end": {"id": "nfs"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "nfs"}, "end": {"id": "sda"}, "strokeColor": "#495057", "label": {"text": "rsync -H", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "sda"}, "end": {"id": "syn"}, "strokeColor": "#495057", "label": {"text": "rsync -H", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "nfs"}, "end": {"id": "drill"}, "strokeColor": "#6741d9", "label": {"text": "snapshot + dump", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "drill"}, "end": {"id": "live"}, "strokeColor": "#e03131", "strokeStyle": "dashed", "endArrowhead": "bar", "label": {"text": "no route", "fontSize": 14}}
]
```

## Transcript storage

The ingester still sends each line whole. ClickHouse splits images out on insert, and readers get the verbatim line from a view.

```excalidraw
[
  {"type": "rectangle", "id": "ing", "x": 0, "y": 90, "width": 220, "height": 80, "backgroundColor": "#e9ecef", "label": {"text": "homelab ingester\n(devvm)", "fontSize": 16}},
  {"type": "rectangle", "id": "split", "x": 300, "y": 90, "width": 220, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "insert split", "fontSize": 18}},
  {"type": "rectangle", "id": "lines", "x": 600, "y": 0, "width": 240, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "claude.lines\nweekly partitions", "fontSize": 16}},
  {"type": "rectangle", "id": "img", "x": 600, "y": 180, "width": 240, "height": 80, "backgroundColor": "#d3f9d8", "label": {"text": "claude.images\none row per hash", "fontSize": 16}},
  {"type": "rectangle", "id": "view", "x": 920, "y": 90, "width": 220, "height": 80, "backgroundColor": "#b2f2bb", "label": {"text": "verbatim view", "fontSize": 18}},
  {"type": "rectangle", "id": "read", "x": 1200, "y": 90, "width": 200, "height": 80, "backgroundColor": "#a5d8ff", "label": {"text": "viewer, CLI,\nrestore", "fontSize": 18}},
  {"type": "arrow", "start": {"id": "ing"}, "end": {"id": "split"}, "strokeColor": "#495057", "label": {"text": "whole line", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "split"}, "end": {"id": "lines"}, "strokeColor": "#495057", "label": {"text": "line + hash refs", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "split"}, "end": {"id": "img"}, "strokeColor": "#495057", "label": {"text": "new images", "fontSize": 14}},
  {"type": "arrow", "start": {"id": "view"}, "end": {"id": "lines"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "view"}, "end": {"id": "img"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "read"}, "end": {"id": "view"}, "strokeColor": "#1971c2"}
]
```

## Alerts and deletions

| Alert | Fires when |
|---|---|
| CoreDNS on one node | CoreDNS runs on fewer than 2 nodes for 10 minutes |
| Storage forecast | SAS pool, HDD pool, NFS share or sda: the 7-day or 28-day trend reaches full within 30 days |

| Deleted | Where | Size per copy |
|---|---|---|
| Dashy and NetBox stacks, with their data | cluster, NFS, sda, Synology | small |
| Legacy `realestate-crawler` namespace, its secrets and `/srv/nfs/real-estate-crawler`; Wrongmove stays | cluster, NFS, sda, Synology | 29.7 GB |
| Old `/srv/nfs/mysql` (last written 2026-02-28) | NFS, sda, Synology | 26.8 GB |
| Old `/srv/nfs/postgresql` (last written 2026-03-28) | NFS, sda, Synology | 5.5 GB |
| Duplicate Technitium dashboard in `stacks/monitoring` | Grafana | none |

Dolt Workbench moves behind Sablier. Plaintext etcd snapshots age out with normal retention. HDD write volume stays with the 2026-12-12 disk-wear study.
