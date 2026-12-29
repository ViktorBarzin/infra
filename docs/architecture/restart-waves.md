# Restart waves

After every **Cold start** of the cluster, planned or not, the apps come back in waves. The apps of restart groups 2 and 3 are held at 0 after the boot, so group 1 gets the disk first. Then they come back group by group, in dependency order, at the pace the disk allows. This page covers the restart groups and the operator that keeps the state. Since 2026-12-29 the Cold-start controller decides when to hold and when to release: `docs/architecture/cold-start.md` (spec 014, ADR-0068). Before that, `homelab restart hold` and `release` on the devvm did it, for planned restarts only.

All VM disks sit on one HDD RAID-1. On 2026-12-23 about 460 pods started together on it after a restart. The mirror ran about 87% busy with 130 ms waits, Vault needed 43 min to get a leader, and the cluster needed 96 min to recover.

| Read | For |
|---|---|
| `specs/007-restart-waves/spec.md` | the groups and the operator; the IDs below are from it. Its hold and release requirements are superseded by spec 014 |
| `docs/architecture/cold-start.md` | the Cold-start controller: detection, Hold, Release, Rehearsal |
| `docs/adr/0058-restart-waves-hold-apps-with-an-operator.md` | the decision and the options not taken, amended by ADR-0068 |
| `docs/runbooks/proxmox-host-restart.md` | the steps of a planned restart |
| `docs/plans/2026-12-23-restart-boot-waves.md` | the first design |

## The parts

| Part | Where | Does |
|---|---|---|
| Label `restart-group` | each namespace, set by the Terraform that creates it | names the namespace's group |
| Cold-start controller | `stacks/cold-start-controller`, `docs/architecture/cold-start.md` | detects a Cold start, applies the hold, and releases namespaces in dependency order. It writes the hold annotation, scales to 0 with the operator's record, and removes the annotation to release |
| `homelab restart check\|status\|rehearse\|quiet` | `cli/`, documented in `cli/README.md` | `check` lists the groups and fails on a namespace with no group; `status` prints the controller's state; `rehearse` asks the controller for a Rehearsal |
| GoKubeDownscaler 1.4.4 | `stacks/kube-downscaler`, `deploy/go-kube-downscaler` in namespace `kube-downscaler` | an open-source operator. Every 30 s it keeps the workloads of a held namespace at 0, and scales them back from their records when the hold is removed or ends |
| Terraform ignore | `ignore_annotations = ["^downscaler/"]` in the `provider "kubernetes"` block that `terragrunt.hcl` generates | an apply during a hold removes neither the hold nor the counts (tf.ignore) |

The state is two annotations. The **hold** is `downscaler/force-downtime: "until <RFC 3339 UTC>"` on a namespace. The **record** is `downscaler/original-replicas` on a workload scaled to 0: the count for a Deployment or StatefulSet, the earlier `suspend` value for a CronJob. The controller keeps its progress in ConfigMap `cold-start-state`, but the hold and the counts live on the objects, so the operator restores everything when the hold ends even if the controller is gone.

## The groups

| Group | Label | What | Namespaces on 2026-12-27 |
|---|---|---|---|
| 1 | `1-critical` | what the rest needs: networking, DNS, Traefik, Authentik, Vault, the databases, storage, the operator, the Cold-start controller, and the agent model gateway | kube-system, kube-public, kube-node-lease, default, calico-system, tigera-operator, metallb-system, kyverno, kube-downscaler, cold-start-controller, traefik, cloudflared, technitium, vault, authentik, external-secrets, sealed-secrets, cnpg-system, dbaas, redis, proxmox-csi, nfs-csi, local-path-storage, metrics-server, crowdsec, sablier, turnstile-gate, headscale, xray, nvidia, agent-pool, reverse-proxy, garage, tang, claude-breakglass, tetragon, pvc-autoresizer, descheduler, and every `p-*` |
| 2 | `2-user-facing` | apps with real users, the apps whose loss hurts within the hour, and what they need to work | tatkovagradina, cloud, immich, nextcloud, coturn, tv, chrome-service, stremio, url, pages-publish, claude-memory, mailserver, vaultwarden, monitoring, ntfy, notify, frigate, beads-server, aiostreams, terminal, t3code, forgejo |
| 3 | `3-nice-to-have` | everything else | every other namespace |

Until 2026-12-27 there were four groups, with `2-must-have` between group 1 and the user-facing apps. Viktor removed it; its namespaces moved to the other three. On 2026-12-29 `island` and `kured` moved from group 1 to `3-nice-to-have` (spec 014 group.moves). The group also sets the priority class of every pod in the namespace (ADR-0066, spec 007 group.priority); a critical namespace that 20 or more namespaces depend on gets `critical-hub` (spec 014 priority.hub).

The label in each stack is the source of truth; `homelab restart check` prints the live lists. `kube-system`, `kube-public`, `kube-node-lease` and `default` count as group 1 when they have no label, because Terraform does not create them (group.implicit). Cloud labels its `p-*` namespaces `3-nice-to-have`; they are never held (hold.cloud). A new `tanstack_app` gets `3-nice-to-have` unless its caller sets `restart_group`. `docs/agents/new-app.md` says how to pick. `check` fails on any other namespace with no label or an unknown value.

Counted against the live cluster on 2026-12-23, with these lists:

| Group | Namespaces | Deployments, StatefulSets and CronJobs |
|---|---|---|
| 1 | 32 | 102 |
| 2 | 10 | 41 |
| 3 | 11 | 41 |
| 4 | 140 | 275 |

## A hold and a release

The Cold-start controller applies the hold after the boot, with the end time 90 min after the Cold start, and scales each workload to 0 with its record. It releases a namespace by removing the hold; the operator then restores each workload with a record within 30 s. `docs/architecture/cold-start.md` has the order and the pace.

A hold ends in one of two ways:

- **The controller releases it**, namespace by namespace.
- **The end time passes.** The operator restores every workload it holds there at once, with nothing else running (hold.expiry). A stopped controller still brings every app back.

A restart of the operator pod during a hold brings nothing back: the hold is in the namespace annotations and the records, not in the operator.

## The operator settings

Set in `stacks/kube-downscaler/main.tf` (operator.settings):

| Setting | Value | Why |
|---|---|---|
| `--default-uptime=always` | CLI flag | In 1.4.4, removing `force-downtime` with no uptime set restores nothing ("scaling is not set by any scope"). With uptime always on, a removed or expired hold scales the workloads back. A workload with no record is left alone, so with no hold the operator changes nothing (operator.inert) |
| `--grace-period=0s` | CLI flag | the default 15 min would skip a workload created shortly before a hold |
| `--include-resources` | `deployments,statefulsets,cronjobs` | the kinds apps run as. DaemonSets and Jobs are left out |
| Excluded namespaces | `kube-system`, `kube-downscaler`, `^p-` | `kube-system` and the operator's own namespace are group 1. Cloud owns `p-*` namespaces. The chart passes the list as `EXCLUDE_NAMESPACES` |
| Scan interval | 30 s, the chart default | a release acts within 30 s |
| Resources | 20m CPU and 64Mi requested, 256Mi limit; the startup probe allows 2 min | the API server answers slowly during a boot storm |

## What is not held

- **Group 1**, including the namespaces of group.implicit.
- **`p-*` namespaces.** Cloud owns them, and Cloud's admission policy refuses an edge Deployment at 0. They start with the host.
- **DaemonSets**, in any group. They are node agents such as Calico, the CSI plugins, Alloy and node-exporter, one pod per node.
- **Jobs**, in any group.
- **A workload whose controller owner is a kind the operator knows**, such as a Deployment, StatefulSet, CronJob, Job, CNPG Cluster, Prometheus, HelmRelease or Argo Rollout. The operator skips it and scales the owner instead. Owners of other kinds, such as the Calico operator's Installation, do not stop it. On 2026-12-23 every workload with a controller owner was in `calico-system`, group 1.

## Known limits

- **Spec 007's batch release, measured with the VMs up on 2026-12-24.** `hold` took 38 s for 160 namespaces. `release` took 59 min in 21 batches; groups 2 and 3 were back after 12 min. In 2 min averages, `sdc` stayed at or under 76 % busy and 56 ms await, and 13 of 206 pods restarted, most while waiting for a database in their own namespace. When a hold ended with no release, the operator restored the same apps at once: 24 min until every pod was Ready, 19 pods restarted, and `sdc` was still 77 % busy at 51 ms await 20 min in. On 2026-12-23 the boot itself reached 87 % busy and 130 ms. The Cold-start controller has no measurement yet; spec 014 outcome.rehearsal is its first.
- **The storm about halves; it does not go away.** About 207 pods still start with the host: group 1, the DaemonSets and `p-*`. About 253 are held and come back in waves.
- **Sablier apps are held like any other.** 1.4.4 has no flag to exclude them by label, only by name. A Sablier app parked at 0 at the hold stays at 0 with no record, so the release leaves it at 0 for Sablier. If a visitor wakes a held Sablier app, the operator sets it back to 0 within 30 s and records the woken count. The release then brings it back awake, and Sablier parks it later.
- **A CronJob held over its schedule runs once at release** when it has no `startingDeadlineSeconds`, because Kubernetes starts the last missed run.
- **An apply during a hold** can set a held workload's replicas back. The operator sets 0 again within 30 s and records the applied count. A plan shows no change from the `downscaler/*` annotations.
- **Monitoring is in group 2**, so Prometheus and Alertmanager are down while held. For a planned restart, the runbook starts quiet mode by hand before the shutdown: an Alertmanager silence, HetrixTools maintenance windows for the 10 uptime monitors, and the rpi-sofia uplink watcher stopped. Each ends by itself at its end time on its own system, and `homelab restart quiet off` lifts all three (spec 007, `quiet.*`). Gatus is not quieted.
- **Maintenance windows.** Each Twin is a Deployment in its app's namespace, so a hold scales the Twins to 0 too. `check` fails with "a maintenance window is open" (check.window), and the controller refuses a Rehearsal (spec 014 rehearsal.window). A Cold start at the end of a window is not refused: see "Known limits" in `docs/architecture/cold-start.md` and `docs/architecture/maintenance-window.md`.
