# Cold-start controller

After a **Cold start**, a boot of the cluster after every Kubernetes VM was down, the Cold-start controller holds the apps of restart groups 2 and 3 at 0 and then releases them in dependency order, as fast as the HDD mirror allows. It runs in the cluster, so a power cut, a crash, a Guest restart and a planned restart all get the same treatment, with nothing on the devvm.

All VM disks sit on one HDD RAID-1. On 2026-12-23 about 460 pods started together on it after a restart, and the cluster needed 96 min to recover. Spec 007 held the apps only when someone ran `homelab restart hold` on the devvm before a planned restart.

| Read | For |
|---|---|
| `specs/014-cold-start/spec.md` | the requirements; the IDs below are from it |
| `docs/adr/0068-cold-starts-are-held-and-released-by-an-in-cluster-controller.md` | the decision and the options not taken |
| `docs/architecture/restart-waves.md` | the restart groups and the GoKubeDownscaler settings the controller builds on |
| `docs/runbooks/proxmox-host-restart.md` | a planned restart, a Rehearsal and a Guest restart |

## How a Cold start runs

```
VMs boot ── API server answers
              │
              ├─ detect: every Kubernetes VM up < 20 min and API server started < 20 min ago
              │
              ├─ Hold (≤ 60 s): annotate groups 2 and 3 "until Cold start + 90 min", scale to 0
              │
              ├─ infra gate: every Deployment and StatefulSet of group 1 Ready, or 30 min
              │
              ├─ Release group 2 ──┐  at most `budget` namespaces starting at once, budget set by etcd fsync and host IO stall,
              ├─ Release group 3 ──┘  each namespace after the namespaces it depends on are Ready (or 30 min)
              │
              └─ idle    (if the controller stops: GoKubeDownscaler restores the rest at Cold start + 90 min)
```

## The parts

| Part | Where | Does |
|---|---|---|
| Controller | Deployment `cold-start-controller` in namespace `cold-start-controller` (restart group `1-critical`), one pod on k8s-master | detects, holds, releases, refreshes the graph copy, reports hub annotation drift, runs Rehearsals |
| Source and image | `images/cold-start-controller/` (Go), built and tested by `.github/workflows/build-cold-start-controller.yml` to `ghcr.io/viktorbarzin/cold-start-controller:<git sha>` | the tag is pinned in the stack |
| Stack | `stacks/cold-start-controller` | the namespace, RBAC, Deployment, the Proxmox user, ACL and token, and Secret `cold-start-proxmox` |
| State | ConfigMap `cold-start-state` | phase, the Cold start, the budget, each namespace's release and Ready time, the queue, the last Rehearsal (status.state). The controller writes it; Terraform does not declare it |
| Graph copy | ConfigMap `cold-start-graph` | the edges the Release orders by, refreshed every hour (graph.cache) |
| Rehearsal trigger | ConfigMap `rehearsal` | created by `homelab restart rehearse`, deleted by the controller when the Rehearsal ends (rehearsal.trigger) |
| GoKubeDownscaler 1.4.4 | `stacks/kube-downscaler` | keeps held namespaces at 0, restores each workload from its record when the hold is removed or ends (`docs/architecture/restart-waves.md`) |
| Hub priority | PriorityClass `critical-hub` in `stacks/kyverno`, and the hub annotation on the `kubernetes_namespace` of `stacks/authentik`, `stacks/dbaas` and `stacks/vault` | gives the pods of hub namespaces a class above `critical` (priority.hub) |
| Alerts | `stacks/monitoring/modules/monitoring/alert_rules/cold-start.yaml`, group "Cold-start controller" | see "Metrics and alerts" |
| CLI | `homelab restart status`, `homelab restart rehearse` | reads the state; starts a Rehearsal and follows it |

The pod runs with host networking, `dnsPolicy: ClusterFirstWithHostNet`, the control-plane toleration and priority class `system-cluster-critical` (runtime.placement). It reaches the API server at `10.0.20.100:6443`, so it does not need kube-proxy during a boot. The image tag is pinned, so Kyverno sets `imagePullPolicy: IfNotPresent` and the image stays cached on k8s-master across boots.

## Detection

At its start, and every 30 s for 20 min after it, the controller checks (detect.cold-start):

- **Proxmox.** It reads `GET /api2/json/cluster/resources?type=vm` on `https://192.168.1.127:8006` with its own token `cold-start@pve!controller`, role `PVEAuditor` on `/vms` (detect.proxmox). The Kubernetes VMs are the Nodes without the opportunistic taint, matched to the Proxmox VM of the same name. Each must be running with an `uptime` under 20 min. A Node with no VM, or a VM that is not running, means no Cold start, and the controller logs it.
- **The API server.** `status.startTime` of pod `kube-system/kube-apiserver-k8s-master` must be under 20 min ago. The container's `startedAt` is used only when `startTime` is empty: it changes on each container restart, and those are frequent in a boot storm.

Proxmox `uptime` counts from the start of the VM's QEMU process. A reboot inside the guest, as kured does, keeps it, so one node's reboot never looks like a Cold start (detect.partial). A Guest restart, a host restart and a power cut reset it.

The controller records each Cold start in `cold-start-state`, keyed by the API server start time, and never applies a second Hold for a recorded key (detect.once). When Proxmox does not answer, it applies no Hold and exports `cold_start_proxmox_up 0`.

## The Hold

For each namespace labelled `restart-group` `2-user-facing` or `3-nice-to-have` (hold.targets), the controller (hold.apply):

1. sets `downscaler/force-downtime: "until <Cold start + 90 min, RFC 3339 UTC>"` on the namespace;
2. then, with one patch per workload, scales each Deployment and StatefulSet above 0 to 0 and writes `downscaler/original-replicas: "<count>"`, and suspends each unsuspended CronJob and writes `downscaler/original-replicas: "false"`, the operator's own record formats.

The annotation goes first. A record on a workload in a namespace that is not held would make the operator scale it straight back up. A workload already at 0 with no record, such as a Sablier app that is parked, is left alone, so the Release leaves it parked. Critical and unlabelled namespaces are never held (group.implicit). Cloud's `p-*` namespaces carry `restart-group=3-nice-to-have`, but the controller skips them by name (hold.cloud): GoKubeDownscaler runs with `excludedNamespaces` `^p-`, so it would never restore a held Project, and Cloud's admission policy refuses an edge or oauth2-proxy Deployment at 0. DaemonSets are never held.

Pods of groups 2 and 3 that started before the Hold stop when it lands. A planned restart therefore needs no command before the shutdown.

## The Release

- **Infra gate.** The Release starts when every Deployment and StatefulSet of group 1 is Ready, or 30 min after the Hold (release.infra-gate).
- **Groups.** Every group 2 namespace is released before any group 3 namespace. Group 3 starts when group 2 is released, not when it is Ready (release.groups).
- **Queue.** The controller finds the dependency cycles in the graph and treats each as one unit (release.cycles). A group 3 namespace that a group 2 namespace depends on, directly or through others, joins the group 2 queue (release.pull-forward). Within a group, the unit with the most transitive dependents goes first, then by name (release.order).
- **Dependencies.** A namespace is released when every namespace it depends on is Ready, or 30 min after its group's release began (release.deps). A namespace is Ready when each of its Deployments and StatefulSets has as many Ready replicas as it asks for. A release on the 30 min deadline fires `ColdStartDeadlineRelease`, naming the namespace (alert.deadline).
- **Removal.** Releasing a namespace removes its `downscaler/force-downtime` annotation and nothing else. GoKubeDownscaler restores each workload from its record within one 30 s scan (release.remove).

## Pace

Every 10 s the controller reads two signals (pace.signal):

| Signal | Source | Busy when |
|---|---|---|
| etcd WAL fsync p99 over the last 30 s | `etcd_disk_wal_fsync_duration_seconds_bucket` at `http://127.0.0.1:2381/metrics` on k8s-master | above 500 ms |
| IO stall of the Proxmox host | `node_pressure_io_stalled_seconds_total` (IO pressure "full") at `http://192.168.1.127:9100/metrics?collect[]=pressure`, the change over 30 s divided by 30 | above 0.5 s/s |

The controller asks the host's node_exporter for its pressure collector only: the full answer is about 1 MB and 270 ms of the host's CPU per read, the filtered one 11 KB and 2 ms. A read that fails, or an answer without the signal's metric, makes that signal unknown; the controller logs a warning when a source starts failing and when it reads again, and the signal's gauge reads NaN meanwhile.

The budget is how many namespaces may be **in flight**: released, not yet Ready, and released under 30 min ago. Each tick first records which released namespaces became Ready, then releases into the free slots, `budget - in flight`. A namespace waiting on a dependency takes no slot. A dependency cycle larger than the free slots still goes alone as the first release of a tick, so in flight can exceed the budget for a while. When no slot is free and nothing was released for a minute, 1 namespace goes anyway: while any namespace is releasable, at least 1 goes every minute (pace.budget). A namespace that never becomes Ready gives its slot back 30 min after its release.

The budget starts at 1 when the Release starts. After a busy tick it halves, at most once per 30 s: the fsync p99 covers the last 30 s, so one spike shows on three ticks in a row, and halving on each took the budget from 9 to 1 per spike on 2027-01-01. A busy tick within 30 s of the last halving keeps the budget. After a warm tick, etcd WAL fsync p99 at or over 250 ms or an HDD stall over 0.25 s/s, it keeps its value. After any other tick on which the cap held back a namespace that was free to go and a namespace became Ready, it grows by 1, at most once every 30 s and up to 10; otherwise it keeps its value. Growth is additive because a start loads the disk 1 to 3 min after its release: growth by the namespaces Ready each tick took the budget from 2 to 29 in two minutes on 2026-12-31 and stalled etcd for 11 min (ADR-0068, amendment of 2026-12-31). An unknown signal does not stop growth, since readiness slows when the disk does. Growing only when the cap held something back is congestion window validation (RFC 7661): without it the budget would climb while namespaces wait on a hub, then release them all at once when the hub becomes Ready. Past the Hold's end the cap no longer applies (see "When something fails").

## The graph copy

The service graph (ADR-0065) is served by `goldmane-edge-aggregator`, a group 3 namespace, so it is held during a Cold start. Every hour the controller reads `GET /v1/graph` from `goldmane-edge-aggregator.goldmane-edge-aggregator.svc.cluster.local:8080` and keeps the edges of kind `declared` or `live` whose two ends are live namespaces. Edge ends are namespace names; other nodes, such as `nfs:192.168.1.127`, and self-edges are dropped. It adds one edge for each `dependency.kyverno.io/wait-for` entry `<service>.<namespace>:<port>` on a Deployment, StatefulSet or CronJob pod template (graph.wait-for). It writes the result to ConfigMap `cold-start-graph` with its time (graph.cache).

With no copy, the Release orders by group, then name, with no dependency waits, and `cold_start_graph_age_seconds` is absent, so `ColdStartGraphStale` fires (graph.missing).

## Hub priority

A **hub** is a namespace labelled `1-critical` with 20 or more transitive dependents in the graph copy. Its pods get class `critical-hub`, 1,100,000, above `critical-gpu` (priority.hub, ADR-0066 amendment). The hubs are vault, authentik and dbaas. Each hub's stack declares `cold-start.viktorbarzin.me/hub: "true"` on its `kubernetes_namespace` through `local.restart_groups.critical_hub` (the generated `tiers.tf`), so the annotation exists from the first apply and Terraform restores it if it is removed. The Terraform Kubernetes provider ignores only `^downscaler/` annotations (tf.ignore).

Every graph refresh, the controller computes the hubs from the copy and compares them with the annotations: a namespace counts as annotated only when the value is `"true"`, the same test the Kyverno priority policy makes. It writes no annotation. For each namespace where the two differ it exports `cold_start_hub_drift{namespace,want} 1`, and `ColdStartHubDrift` fires after 2 h, saying whether that stack's `kubernetes_namespace` must add or remove the annotation (alert.hub-drift). With no graph copy it exports no drift series, and `ColdStartGraphStale` fires instead.

## Rehearsal

A **Rehearsal** is a Hold and a Release on request, with every VM left running. `homelab restart rehearse [--namespace NS]...` creates ConfigMap `rehearsal` in `cold-start-controller` with key `namespaces`; empty means every target (rehearsal.trigger). The controller then runs the Hold and the Release as for a Cold start, with the end time 90 min after it accepted the trigger. When the Rehearsal ends, it deletes the trigger and records the result and timings in `cold-start-state`. The CLI follows the state and prints the result; the Rehearsal goes on if the CLI stops.

While any Deployment carries `island-twin=true`, a maintenance window is open: the controller refuses the Rehearsal, deletes the trigger and records why (rehearsal.window).

A Rehearsal tests the Hold, the queue and the pace. It does not test detection, the VM boot or group 1 on cold nodes; a Guest restart does.

## State, metrics and alerts

`homelab restart status` prints the phase (`idle`, `holding`, `releasing`), the Cold start time, the budget, each group's released and Ready counts and the head of the queue, from `cold-start-state` (status.state).

The controller serves metrics on `:9464/metrics` on k8s-master's address, scraped by annotation as job `kubernetes-pods`:

| Metric | Meaning |
|---|---|
| `cold_start_phase{phase}` | 1 for the current phase |
| `cold_start_budget` | namespaces that may be starting at once; 0 means one a minute |
| `cold_start_in_flight` | namespaces released and not yet Ready, each for at most 30 min after its release |
| `cold_start_hub_drift{namespace,want}` | 1 where the hub annotation differs from the graph; `want` is what it should be |
| `cold_start_proxmox_up` | 1 after the last Proxmox read succeeded, 0 after it failed; absent before the first read |
| `cold_start_graph_age_seconds` | age of the graph copy; absent with no copy |
| `cold_start_etcd_wal_fsync_p99_seconds`, `cold_start_host_io_stalled_ratio` | the pace signals |
| `cold_start_released{group}`, `cold_start_ready{group}` | namespaces released and Ready |
| `cold_start_deadline_release_timestamp_seconds{namespace}` | time of the last release of that namespace on the 30 min deadline or at the Hold's end |

| Alert | Fires when |
|---|---|
| `ColdStartControllerDown` | the controller's scrape has not been up for 5 min (alert.down) |
| `ColdStartProxmoxUnreadable` | `cold_start_proxmox_up` is 0 for 10 min (alert.proxmox) |
| `ColdStartGraphStale` | the graph copy is older than 6 h, or missing while the controller is up (alert.graph) |
| `ColdStartDeadlineRelease` | a namespace was released on its 30 min deadline, or at the Hold's end, in the last 2 h; names it (alert.deadline) |
| `ColdStartHubDrift` | a namespace's hub annotation has differed from the graph for 2 h; names it and whether to add or remove the annotation in its stack (alert.hub-drift) |

Monitoring is in group 2, so Prometheus and Alertmanager are held at a Cold start. No alert fires until the controller releases them.

## When something fails

- **The controller stops during a Hold.** GoKubeDownscaler restores every held namespace at the end time, 90 min after the Cold start, with nothing else running (hold.expiry). When it starts again, it resumes from `cold-start-state`.
- **Proxmox does not answer.** No Hold. The cluster starts as it did before spec 007, everything at once, and `ColdStartProxmoxUnreadable` fires after 10 min.
- **The Release runs past 90 min.** The end time passes and the operator restores the namespaces still held, all at once. The controller then removes their expired annotations and counts each as a deadline release, so `ColdStartDeadlineRelease` names them and a Rehearsal records a result other than `released`. A Hold that never went on completely stops at its end time too: the controller scales nothing more and goes to the Release.
- **The API server container restarts during the boot.** The Cold start key is the pod's `status.startTime`, which a container restart does not change, so there is no second Hold.

## Known limits

- **A Cold start at the end of a maintenance window holds the Twins.** During a window the R730 is off, and each Twin is a Deployment labelled `island-twin=true` in its app's namespace. When the R730 boots, every Kubernetes VM has a fresh uptime, so the controller records a Cold start and scales the serving Twins of groups 2 and 3 to 0 with the rest. Spec 014 refuses only a Rehearsal during a window (rehearsal.window).
- **The NAS Boot report can post "apps released" before the Hold.** It posts when every boot node is Ready and no namespace carries `downscaler/force-downtime` (spec 008). The Hold lands up to about 60 s after the API server answers; if the nodes are Ready before that, the milestone posts early and does not post again.
- **Pull-forward uses only declared and live edges.** On 2026-12-29 tv's use of servarr was an observed edge only, so servarr is not pulled into group 2. tv works fully once servarr is released with group 3.
- **An apply during a Hold** can set a held workload's replicas back. The operator sets 0 again within 30 s and records the applied count (spec 007).
- **A CronJob held over its schedule runs once at release** when it has no `startingDeadlineSeconds`.
- **`p-*` namespaces, group 1 and DaemonSets start with the host.** The Hold covers only the Deployments, StatefulSets and CronJobs of groups 2 and 3.
