# Restart waves

After a planned restart of the Proxmox host, the apps come back in waves. The apps of restart groups 2 and 3 are held at 0 through the restart, so group 1 gets the disk first. Then they come back one group at a time, in batches that wait for Ready.

All VM disks sit on one HDD RAID-1. On 2026-12-23 about 460 pods started together on it after a restart. The mirror ran about 87% busy with 130 ms waits, Vault needed 43 min to get a leader, and the cluster needed 96 min to recover.

| Read | For |
|---|---|
| `specs/007-restart-waves/spec.md` | the requirements; the IDs below are from it |
| `docs/adr/0058-restart-waves-hold-apps-with-an-operator.md` | the decision and the options not taken |
| `docs/runbooks/proxmox-host-restart.md` | the steps of a restart, with `hold` and `release` |
| `docs/plans/2026-12-23-restart-boot-waves.md` | the first design |

## The parts

| Part | Where | Does |
|---|---|---|
| Label `restart-group` | each namespace, set by the Terraform that creates it | names the namespace's group |
| `homelab restart check\|hold\|release\|status\|auto` | `cli/`, documented in `cli/README.md` | decides which namespaces to hold and in which order to release them. It only adds and removes namespace annotations |
| GoKubeDownscaler 1.4.4 | `stacks/kube-downscaler`, `deploy/go-kube-downscaler` in namespace `kube-downscaler` | an open-source operator. Every 30 s it scales the workloads of a held namespace to 0, and back when the hold ends. It keeps each count on the workload |
| Terraform ignore | `ignore_annotations = ["^downscaler/"]` in the `provider "kubernetes"` block that `terragrunt.hcl` generates | an apply during a hold removes neither the hold nor the counts (tf.ignore) |

The state is two annotations. The **hold** is `downscaler/force-downtime: "until <RFC 3339 UTC>"` on a namespace. The **record** is `downscaler/original-replicas` on a workload the operator scaled to 0. `homelab restart` keeps no state of its own, so `release` can run again after a stop.

## The groups

| Group | Label | What | Namespaces on 2026-12-27 |
|---|---|---|---|
| 1 | `1-critical` | what the rest needs: networking, DNS, Traefik, Authentik, Vault, the databases, storage, the operator, and the agent model gateway the agent running `release` needs | kube-system, kube-public, kube-node-lease, default, calico-system, tigera-operator, metallb-system, kyverno, kube-downscaler, traefik, cloudflared, technitium, vault, authentik, external-secrets, sealed-secrets, cnpg-system, dbaas, redis, proxmox-csi, nfs-csi, local-path-storage, metrics-server, crowdsec, sablier, turnstile-gate, headscale, xray, nvidia, agent-pool, reverse-proxy, garage, tang, claude-breakglass, kured, tetragon, pvc-autoresizer, descheduler, and every `p-*` |
| 2 | `2-user-facing` | apps with real users, the apps whose loss hurts within the hour, and what they need to work | tatkovagradina, cloud, immich, nextcloud, coturn, tv, chrome-service, stremio, url, pages-publish, claude-memory, mailserver, vaultwarden, monitoring, ntfy, notify, frigate, beads-server, aiostreams, terminal, t3code, forgejo |
| 3 | `3-nice-to-have` | everything else | every other namespace |

Until 2026-12-27 there were four groups, with `2-must-have` between group 1 and the user-facing apps. Viktor removed it; its namespaces moved to the other three. The group also sets the priority class of every pod in the namespace (ADR-0066, spec 007 group.priority).

The label in each stack is the source of truth; `homelab restart check` prints the live lists. `kube-system`, `kube-public`, `kube-node-lease`, `default` and every `p-*` namespace count as group 1 when they have no label, because Terraform does not create them (group.implicit). A new `tanstack_app` gets `3-nice-to-have` unless its caller sets `restart_group`. `docs/agents/new-app.md` says how to pick. `check` fails on any other namespace with no label or an unknown value.

Counted against the live cluster on 2026-12-23, with these lists:

| Group | Namespaces | Deployments, StatefulSets and CronJobs |
|---|---|---|
| 1 | 32 | 102 |
| 2 | 10 | 41 |
| 3 | 11 | 41 |
| 4 | 140 | 275 |

## A hold

1. `homelab restart hold` sets the hold on each namespace in groups 2 and 3, never on group 1. It ends 6 h from now, or after `--for`, between 1 min and 24 h (hold.annotate).
2. Within 30 s the operator scales each Deployment and StatefulSet there to 0, suspends each CronJob, and writes the record. A workload already at 0 gets no record and stays at 0.
3. `hold` waits up to 5 min for that, then names any workload that is not at 0 (hold.wait).

While the operator is not Ready, `hold` holds no new namespace. It moves the end time of the namespaces that already carry a hold, ended or not, and skips the wait, because the operator cannot act. With `--auto-release` the marker keeps its boot IDs and takes the new end time (hold.operator-down).

The hold is in the namespace annotations and the records on the workloads, not in the operator. A restart of the operator pod during a hold brings nothing back.

A hold ends in one of three ways:

- **`release`** waits up to 30 min for group 1: the operator, a Vault pod with `vault-active=true`, the dbaas Postgres cluster and its primary, the dbaas MySQL StatefulSet, and the Technitium, Traefik and Authentik server Deployments, all Ready (release.gate). The 30 min starts with `release`, so it also covers the wait for the API server. While it waits, it kills the stuck `fstrim` that held k8s-node2 for 60 min on 2026-12-23 (release.fstrim). Then it removes the hold from group 2, then 3, in batches of at most 40 workloads by namespace name, `uptime-kuma` last (release.order). `forgejo` goes first in its group, because claude-agent and ha-fleet-ops clone from it when they start. Each batch waits up to 5 min for Ready. With the lists above that is about 10 batches. The operator scales each workload with a record back to its count. A hold removal that fails is tried again for 2 min. If it still fails, `release` goes on with the next batch, names the namespace at the end and exits non-zero, and a second run finishes it (release.retry).
- **`homelab restart auto` starts `release` by itself.** After the hold, `hold --auto-release` saves each node's kubelet boot ID and the hold's end time in a marker file on the devvm (hold.auto); a hold without the flag removes it. The devvm timer `homelab-restart-auto` (`playbooks/devvm.yml`) runs `homelab restart auto` a minute after the devvm boots and a minute after each run ends. Once every node in the marker has a new boot ID and is Ready, or 15 min after it first saw a node with a new boot ID, it runs `release`, and a release that ends without an error removes the marker (release.auto). A release that fails runs again on the next tick, until the end time removes the marker. One lock per user keeps a hand-run release and the timer's from running at once. The Precision, with the opportunistic taint, is not waited for.
- **The end time passes.** The operator restores every workload it holds there at once, with no `release` (hold.expiry). A forgotten release still brings every app back.

## The operator settings

Set in `stacks/kube-downscaler/main.tf` (operator.settings):

| Setting | Value | Why |
|---|---|---|
| `--default-uptime=always` | CLI flag | In 1.4.4, removing `force-downtime` with no uptime set restores nothing ("scaling is not set by any scope"). With uptime always on, a removed or expired hold scales the workloads back. A workload with no record is left alone, so with no hold the operator changes nothing (operator.inert) |
| `--grace-period=0s` | CLI flag | the default 15 min would skip a workload created shortly before a hold |
| `--include-resources` | `deployments,statefulsets,cronjobs` | the kinds apps run as. DaemonSets and Jobs are left out |
| Excluded namespaces | `kube-system`, `kube-downscaler`, `^p-` | `kube-system` and the operator's own namespace are group 1. Cloud owns `p-*` namespaces. The chart passes the list as `EXCLUDE_NAMESPACES` |
| Scan interval | 30 s, the chart default | a hold or a release acts within 30 s |
| Resources | 20m CPU and 64Mi requested, 256Mi limit; the startup probe allows 2 min | the API server answers slowly during a boot storm |

## What is not held

- **Group 1**, including the namespaces of group.implicit.
- **`p-*` namespaces.** Cloud owns them, and Cloud's admission policy refuses an edge Deployment at 0. They start with the host.
- **DaemonSets**, in any group. They are node agents such as Calico, the CSI plugins, Alloy and node-exporter, one pod per node.
- **Jobs**, in any group.
- **A workload whose controller owner is a kind the operator knows**, such as a Deployment, StatefulSet, CronJob, Job, CNPG Cluster, Prometheus, HelmRelease or Argo Rollout. The operator skips it and scales the owner instead. Owners of other kinds, such as the Calico operator's Installation, do not stop it. On 2026-12-23 every workload with a controller owner was in `calico-system`, group 1.

## Known limits

- **Measured with the VMs up, 2026-12-24.** `hold` took 38 s for 160 namespaces. `release` took 59 min in 21 batches; groups 2 and 3 were back after 12 min. In 2 min averages, `sdc` stayed at or under 76 % busy and 56 ms await, and 13 of 206 pods restarted, most while waiting for a database in their own namespace. When a hold ended with no release, the operator restored the same apps at once: 24 min until every pod was Ready, 19 pods restarted, and `sdc` was still 77 % busy at 51 ms await 20 min in. On 2026-12-23 the boot itself reached 87 % busy and 130 ms.
- **Slow starters set the pace of group 3.** paperless-ngx takes about 10 min to be Ready, longer than the 5 min batch wait, so its batch names it as late and the next batch starts.
- **The storm about halves; it does not go away.** About 207 pods still start with the host: group 1, the DaemonSets and `p-*`. About 253 are held and come back in waves.
- **Sablier apps are held like any other.** 1.4.4 has no flag to exclude them by label, only by name. A Sablier app parked at 0 at the hold stays at 0 with no record, so `release` leaves it at 0 for Sablier. If a visitor wakes a held Sablier app, the operator sets it back to 0 within 30 s and records the woken count. `release` then brings it back awake, and Sablier parks it later.
- **A CronJob held over its schedule runs once at release** when it has no `startingDeadlineSeconds`, because Kubernetes starts the last missed run.
- **An apply during a hold** can set a held workload's replicas back. The operator sets 0 again within 30 s and records the applied count. A plan shows no change from the `downscaler/*` annotations.
- **Monitoring is in group 2**, so Prometheus and Alertmanager are down while held. `hold --auto-release` starts quiet mode before it annotates anything: an Alertmanager silence, HetrixTools maintenance windows for the 10 uptime monitors, and the rpi-sofia uplink watcher stopped. Each ends by itself at the hold's end time on its own system, and a release that leaves nothing held lifts all three (spec 007, `quiet.*`; `homelab restart quiet on|off|status`). Gatus is not quieted. The 6 h end time is the safety net for a forgotten release.
- **tv in group 2 uses servarr in group 3.** It works fully once group 3 is back. chrome-service moved to tv's group on 2026-12-27 (infra#317): while it waited for the last group, every tv lookup that needed a Chrome worker failed with a refused connection, 40 to 75 errors an hour for 15 to 20 min per release. In tv's group it sorts before `tv`, so its batch is never later than tv's.
- **A hold that ends while the host is off** holds nothing once the operator runs after the boot, so every app starts at once. For long hardware work, set `--for` to the work plus 6 h. If the boot runs late, run `hold --auto-release --for <time>` before the operator is Ready: it moves the end time of the held namespaces (hold.operator-down).
- **Not during a maintenance window.** Each Twin is a Deployment in its app's namespace, so a hold would scale the Twins to 0 too. While any Deployment carries `island-twin=true`, `hold` refuses and annotates nothing (hold.window), and `check` fails with "a maintenance window is open" (check.window). A restart during a window skips `hold` and `release`. See `docs/architecture/maintenance-window.md`.
