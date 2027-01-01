# Implementation Plan: Cold-start controller

**Branch**: `wizard/restart-hold-native` | **Date**: 2026-12-29 | **Spec**: [spec.md](./spec.md)

## Summary

A small Go controller in its own stack detects a Cold start from Proxmox VM uptimes, holds the user-facing and nice-to-have groups by writing GoKubeDownscaler's annotations and scaling to 0 itself, and releases them from an hourly copy of the dependency graph at the pace the disk allows. GoKubeDownscaler stays the actuator for restore and for the 90 min expiry. The devvm verbs `hold`, `release` and `auto` go away.

## Technical Context

**Language/Version**: Go 1.26, `client-go` (in-cluster config), `prometheus/client_golang` for metrics and for parsing the two text exposition endpoints. HCL for the stack, the Kyverno policy, the provider setting and the alerts.

**Source**: `images/cold-start-controller/` (`go.mod`, `main.go`, one file per area: `detect.go`, `hold.go`, `release.go`, `pace.go`, `graph.go`, `state.go`, `rehearsal.go`, `hub.go`, with `_test.go` beside each), `Dockerfile` (distroless static). Built and tested on GHA (`.github/workflows/build-cold-start-controller.yml`, the `build-pvc-autoresizer.yml` pattern, ADR-0002) to `ghcr.io/viktorbarzin/cold-start-controller:<sha>`.

**Stack**: `stacks/cold-start-controller/` (namespace `cold-start-controller`, `restart-group = 1-critical`; ServiceAccount, ClusterRole, Deployment, ConfigMaps, Proxmox token, Secret, PrometheusRule or the monitoring stack's rules file, whichever the repo uses for alerts).

**Testing**: `go test ./...` with fake Kubernetes (`client-go/kubernetes/fake`), a fake Proxmox client and fake metric readers behind small interfaces. Each acceptance scenario's test names its ID. Live: outcome.echo, then outcome.rehearsal.

## Design decisions

| Topic | Decision | Requirement |
|---|---|---|
| Proxmox access | `bpg/proxmox` provider in the stack (as `stacks/devvm`) creates user `cold-start@pve`, ACL `/vms` role `PVEAuditor`, and token `controller` with privilege separation off; the token goes straight into a Kubernetes Secret. Encrypted state holds it. The controller calls `GET /api2/json/nodes/<node>/qemu?full=1` on `https://192.168.1.127:8006` and reads `uptime` for the VMs whose names are the Kubernetes node names | detect.proxmox |
| API server start | `status.startTime` of pod `kube-apiserver-k8s-master` in `kube-system`, falling back to the container's `state.running.startedAt` | detect.cold-start |
| Which VMs | Every Kubernetes Node without the opportunistic taint, matched to the Proxmox VM of the same name. A Node with no VM fails the check closed (no Hold) and is logged | detect.partial |
| State | ConfigMap `cold-start-state`: `coldStartKey` (API server start time), `phase`, `holdAt`, `budget`, and per namespace `releasedAt`/`readyAt` as JSON. Every step is idempotent and resumes from it after a restart | detect.once, status.state |
| Hold write | Annotate namespace first, then scale. `downscaler/original-replicas` holds the replica count as a string for Deployments and StatefulSets; for CronJobs read the v1.4.4 source for the exact value it writes and restores (the build checks this against the operator in the cluster on `echo`) | hold.apply |
| Graph | `GET http://<service-graph svc>/v1/graph` in-cluster; map `src`/`dst` stack names to namespaces through `stack_namespaces`; keep kinds `declared` and `live` only. Wait-for edges from every Deployment, StatefulSet and CronJob pod template annotation. Stored in ConfigMap `cold-start-graph` with `generatedAt` | graph.* |
| Queue | Tarjan SCCs on the namespace graph; each SCC is one release unit. Pull-forward: every held namespace reachable from a user-facing one joins the user-facing queue. Sort by transitive dependent count (descending), then name | release.order, release.cycles, release.pull-forward |
| Pace | Tick 10 s. etcd: `histogram_quantile(0.99)` over the delta of `etcd_disk_wal_fsync_duration_seconds_bucket` between scrapes 30 s apart from `http://127.0.0.1:2381/metrics`. HDD stall: `node_pressure_io_full_seconds_total` delta over 30 s above 0.5 s/s from `http://192.168.1.127:9100/metrics`. In flight: released, `readyAt` empty, released under 30 min ago, counted from the state. A tick releases `budget - in flight` units, or 1 when no slot is free and nothing went for a minute. After a tick that is not busy and on which the cap held a releasable unit back (RFC 7661), the budget grows by 1 when a namespace became Ready that tick, at most once per 30 s and up to 10, unless the tick was warm (fsync p99 at or over 250 ms, or an HDD stall over 0.25 s/s); it halves after a busy one, at most once per 30 s | pace.* |
| Readiness | A namespace is Ready when each Deployment and StatefulSet has `readyReplicas >= spec.replicas` | release.deps |
| Hub priority | Each hub's stack declares the annotation on its `kubernetes_namespace` from `local.restart_groups.critical_hub.ns_annotations` (authentik, dbaas, vault). At every graph refresh the controller computes the hubs and exports `cold_start_hub_drift{namespace,want}` where they differ; it writes no annotation. `stacks/kyverno` holds PriorityClass `critical-hub` (1,100,000, PreemptLowerPriority). `ignore_annotations` in the generated provider block keeps `^downscaler/` only (amendment of 2026-12-30) | priority.hub, tf.ignore, alert.hub-drift |
| Placement | `nodeSelector` `kubernetes.io/hostname: k8s-master`, control-plane toleration, `hostNetwork: true`, `dnsPolicy: ClusterFirstWithHostNet`, `system-cluster-critical`, requests 20m/64Mi, limit 128Mi, the KYVERNO lifecycle markers | runtime.placement |
| Metrics | `:9464/metrics`, scraped by annotation: `cold_start_phase`, `cold_start_budget`, `cold_start_in_flight`, `cold_start_hub_drift{namespace,want}`, `cold_start_proxmox_up`, `cold_start_graph_age_seconds`, `cold_start_deadline_releases_total{namespace}`, `cold_start_released`/`cold_start_ready{group}`, `cold_start_controller_up` via `up` | alert.*, status.state |
| CLI | Remove `restart_hold*.go`, `restart_release*.go`, `restart_auto*.go` and their tests, the marker, and the devvm timer in `playbooks/devvm.yml`; keep `quiet` with its own record. Add `restart_rehearse.go` (create ConfigMap, follow `cold-start-state`). `status` reads `cold-start-state` | cli.* |
| Groups | `restart-group` of `kured` to `3-nice-to-have`; `island` stays `1-critical` (spec 005 island.services) | group.moves |
| Docs | ADR-0068 (supersedes ADR-0058's devvm orchestration, amends ADR-0066 with `critical-hub`); spec 007 amended (hold, release, auto, cli.presence, quiet.on/off triggered by release now point to 014); `docs/architecture/restart-waves.md`; `docs/runbooks/proxmox-host-restart.md`; `cli/README.md`; `docs/agents/homelab-cli.md`; `.claude/reference/service-catalog.md` row | runbook.steps |

## Build order and checks

| Step | Change | Check |
|---|---|---|
| 1 | Controller source with tests | `go test ./...` green |
| 2 | GHA workflow, image on ghcr | workflow green |
| 3 | Stack, Proxmox token, Kyverno hub class, provider setting, alerts, group moves | plan shows only these; apply; pod Ready on k8s-master; state idle; no workload changes for 10 min |
| 4 | CLI changes | `go test ./...`; built binary `restart status` live |
| 5 | outcome.echo, then outcome.rehearsal | timings in state, screenshots of the pace in Grafana |
| 6 | Docs, ADR, spec 007 amendment | render |

## Constitution Check

| Principle | How this plan meets it |
|---|---|
| Declared state only | The stack, token, policy and alerts are Terraform. Hold annotations are runtime state the provider ignores by design (ADR-0058, ADR-0068); the hub annotation is declared in each hub's stack. |
| Public repo | The Proxmox token lives in encrypted state and a Kubernetes Secret, never in the repo. |
