---
status: done
plan: true
---

# Start the cluster in waves after a host restart

On 2026-12-23 about 450 pods started at once on one spinning-disk mirror, and the recovery took 96 min. This plan holds the apps in groups 2-4 at 0 through a restart, so the core gets the disk first. Then it brings them back one group at a time.

<p class="swatches"><span style="--c:#d0bfff">admins</span> <span style="--c:#b2f2bb">the system</span> <span style="--c:#ffd8a8">outside project</span></p>

```stats
460 | pods today
~207 | start with the host (group 1, DaemonSets)
~253 | held, then released in waves
6 h | a hold ends by itself after this
```

## The parts

The CLI marks namespaces. GoKubeDownscaler, an open-source operator, scales the workloads and keeps their replica counts.

```excalidraw
[
  {"type": "rectangle", "id": "agent", "x": 0, "y": 80, "width": 220, "height": 90, "backgroundColor": "#d0bfff", "label": {"text": "Agent on the devvm\nhomelab restart", "fontSize": 18}},
  {"type": "rectangle", "id": "zone", "x": 300, "y": 0, "width": 700, "height": 420, "strokeStyle": "dashed", "strokeColor": "#868e96", "strokeWidth": 1, "backgroundColor": "transparent"},
  {"type": "text", "x": 314, "y": 10, "text": "Kubernetes cluster", "fontSize": 20, "strokeColor": "#495057"},
  {"type": "rectangle", "id": "ns", "x": 340, "y": 80, "width": 280, "height": 90, "backgroundColor": "#d3f9d8", "label": {"text": "Namespace\nlabel restart-group\nannotation force-downtime", "fontSize": 16}},
  {"type": "rectangle", "id": "op", "x": 700, "y": 80, "width": 260, "height": 90, "backgroundColor": "#ffd8a8", "label": {"text": "GoKubeDownscaler\n(group 1, every 30 s)", "fontSize": 16}},
  {"type": "rectangle", "id": "wl", "x": 700, "y": 280, "width": 260, "height": 100, "backgroundColor": "#d3f9d8", "label": {"text": "Deployments, StatefulSets\nreplicas 0 + annotation\noriginal-replicas", "fontSize": 16}},
  {"type": "rectangle", "id": "tf", "x": 340, "y": 280, "width": 280, "height": 90, "backgroundColor": "#e9ecef", "label": {"text": "Terraform: sets the label,\nignores downscaler/*", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "agent"}, "end": {"id": "ns"}, "strokeColor": "#6741d9", "label": {"text": "add / remove", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "op"}, "end": {"id": "ns"}, "strokeColor": "#495057", "label": {"text": "reads", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "op"}, "end": {"id": "wl"}, "strokeColor": "#495057", "label": {"text": "scale 0 / restore", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "tf"}, "end": {"id": "ns"}, "strokeColor": "#495057"}
]
```

| Group | Label | Namespaces |
|---|---|---|
| 1 critical infra | `1-critical` | kube-system, kube-public, kube-node-lease, default, calico-system, tigera-operator, metallb-system, kyverno, kube-downscaler, traefik, cloudflared, technitium, vault, authentik, external-secrets, sealed-secrets, cnpg-system, dbaas, redis, proxmox-csi, nfs-csi, local-path-storage, metrics-server, crowdsec, sablier, turnstile-gate, headscale, xray, nvidia, agent-pool |
| 2 must-have | `2-must-have` | mailserver, vaultwarden, monitoring, ntfy, notify, tang, frigate, tuya-bridge, reverse-proxy, garage, beads-server |
| 3 user-facing | `3-user-facing` | tatkovagradina, cloud, immich, nextcloud, matrix, coturn, tv, stremio, url, website, pages-publish |
| 4 nice-to-have | `4-nice-to-have` | every other namespace; forgejo comes back first, because claude-agent clones from it, and uptime-kuma last |

## One restart

Hold before the shutdown. Release after the boot, one group at a time.

```excalidraw
[
  {"type": "rectangle", "id": "q", "x": 0, "y": 0, "width": 180, "height": 100, "backgroundColor": "#d0bfff", "label": {"text": "1. silence\nalerts", "fontSize": 16}},
  {"type": "rectangle", "id": "h", "x": 220, "y": 0, "width": 180, "height": 100, "backgroundColor": "#d0bfff", "label": {"text": "2. hold\ngroups 2-4", "fontSize": 16}},
  {"type": "rectangle", "id": "o", "x": 440, "y": 0, "width": 180, "height": 100, "backgroundColor": "#e9ecef", "label": {"text": "3. shutdown,\nwork, boot", "fontSize": 16}},
  {"type": "rectangle", "id": "g1", "x": 660, "y": 0, "width": 160, "height": 100, "backgroundColor": "#b2f2bb", "label": {"text": "4. group 1\nhealthy", "fontSize": 16}},
  {"type": "rectangle", "id": "r", "x": 860, "y": 0, "width": 180, "height": 100, "backgroundColor": "#b2f2bb", "label": {"text": "5. release\n2, 3, then 4\nin batches", "fontSize": 16}},
  {"type": "arrow", "start": {"id": "q"}, "end": {"id": "h"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "h"}, "end": {"id": "o"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "o"}, "end": {"id": "g1"}, "strokeColor": "#495057"},
  {"type": "arrow", "start": {"id": "g1"}, "end": {"id": "r"}, "strokeColor": "#495057"}
]
```

| Command | Does | Done when |
|---|---|---|
| `homelab restart check` | Lists each group. Fails on a namespace with no label, or an operator that is not Ready | nothing missing |
| `homelab restart hold [--for 6h]` | Sets `downscaler/force-downtime: until <now + 6 h>` on every namespace in groups 2-4 | every workload there is at 0 |
| `homelab restart release [--force]` | Waits for group 1 health, then removes the annotation from group 2, then group 3, then group 4 in batches of namespaces with at most 20 workloads | each batch Ready, or 10 min |
| `homelab restart status` | Shows held namespaces, the hold's end time and each group's Ready count | - |

`release` checks group 1 by name: the operator Ready, a Vault leader, the dbaas Postgres primary and MySQL Ready, and Technitium, Traefik and Authentik Ready. It waits at most 30 min; `--force` skips the wait. While it waits, it looks for the stuck `fstrim` on each node, and kills it as the runbook says.

> [!NOTE]
> The annotations are the only state. `release` can run again after a stop. If nobody runs it, the hold ends at its time, and the operator brings back every group at once.

## Rules

| Case | What happens |
|---|---|
| Operator settings | Uptime always on through the CLI flag `--default-uptime=always`, grace period 0, `--include-resources=deployments,statefulsets,cronjobs`. Sablier apps are not excluded: 1.4.4 has no `--exclude-deployments-selector`, only name patterns. They are held like any other; one parked at 0 is skipped and stays at 0 |
| Workload kinds | Deployments and StatefulSets go to 0. CronJobs are suspended; at release, a CronJob with no `startingDeadlineSeconds` runs once. DaemonSets are never held. |
| Terraform during a hold | The provider ignores `^downscaler/` annotations. An apply can reset replicas; the operator sets 0 again within 30 s and keeps the recorded count. |
| Cloud `p-*` namespaces | Not held. Cloud owns them, and its admission policy refuses an edge Deployment at 0. They start with group 1. |
| Group 3 apps with group 4 helpers | tv uses chrome-service and servarr. They come back with group 4. |
| New namespace | `tanstack_app` and `docs/agents/new-app.md` set the label. `check` fails on a namespace without one. |

## Build

| Step | Change | Check |
|---|---|---|
| 1 | New stack `stacks/kube-downscaler`: Helm chart v1.4.4 with the operator settings above | runs, and scales nothing in a namespace with no annotation |
| 2 | `ignore_annotations = ["^downscaler/"]` in the provider block of `terragrunt.hcl` | a plan after a test annotation shows no change |
| 3 | Label sweep: `restart-group` on every `kubernetes_namespace`, the `tanstack_app` module and the Vault user namespaces | plans show only the label |
| 4 | CLI verbs in `cli/`, using the maintenance scale and wait helpers, with tests against a fake cluster | tests pass |
| 5 | Live test on `echo`: hold, release, and a hold that ends by itself | replicas return to 1 each time |
| 6 | Runbook: `check` in pre-flight, the silence before `hold` (4 h), `release` in the done checks, the NAS watcher's public target moved to Authentik, and a "Vault leader" column in the timings | - |

## Result

Landed 2026-12-24. A rehearsal with the host up:

| | In waves | All at once, after a hold ended with no release |
|---|---|---|
| Every app Ready | 59 min in 21 batches; groups 2 and 3 after 12 min | 24 min |
| Pods restarted | 13 of 206 | 19 |
| `sdc` busy, 2 min average | 76 % at most | 77 % at 20 min |

| Change from the rehearsal | Why |
|---|---|
| agent-pool to group 1 | every agent, the one running `release` too, reaches its model through it |
| beads-server to group 2 | presence works early in a release |
| forgejo first in group 4 | claude-agent clones from it at start |

Next rehearsal: the runbook's "Rehearse without a restart".
