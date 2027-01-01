# Feature Specification: Cold-start controller

**Feature Branch**: `wizard/restart-hold-native`

**Created**: 2026-12-29

**Status**: Approved (grilling session of 2026-12-29, Viktor: "Yes, write spec and build")

**Amended**: 2026-12-30, after the Cold-start test of that morning (Viktor: "Let's do it. Also 47 minutes looks way too slow to recover everything"). The budget caps namespaces in flight instead of releases per tick (**pace.budget**, US2.9), and Terraform declares the hub annotation while the controller reports drift (**priority.hub**, **alert.hub-drift**, **tf.ignore**). ADR-0068, amendment of 2026-12-30.

**Amended**: 2026-12-31, after the second Guest restart test (Viktor: "yes, build the pacing fix for tonight's run"). The budget grows by 1 at most every 30 s, only while the disk is calm, up to 10 (**pace.budget**, US2.7). ADR-0068, amendment of 2026-12-31.

**Amended**: 2027-01-01, after the third Guest restart test (Viktor approved "halve the budget on a spike instead of resetting it"). A busy disk halves the budget at most once per 30 s (**pace.budget**, US2.6). ADR-0068, amendment of 2027-01-01.

**Input**: User description: "make power-cut boots come back in waves. the devvm shouldn't be responsible for coordination. everything should be native k8s primitives. if there is no such solution to solve this, let's implement one". Settled in the grilling session of 2026-12-29 (Q1 to Q34) and in the boot-graph review page (wizard/2026-12-29-boot-graph-review). Decision record: ADR-0068. Supersedes the hold, release and auto parts of spec 007.

Spec 007 holds groups 2 and 3 only when someone runs `homelab restart hold` on the devvm before a planned restart, and `homelab restart auto` on the devvm releases them. A power cut, a crash, a power cycle by the Boot watchdog or a Guest restart gets no hold, and about 460 pods start at once on the HDD mirror (96 min to recover on 2026-12-23). This feature moves detection, hold and release into a controller in the cluster, so every Cold start comes back in order with nothing on the devvm.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - A Cold start holds every held group by itself (Priority: P1)

The host loses power, or a Guest restart stops every VM. When the API server answers again, the Cold-start controller sees that every Kubernetes VM restarted, and holds every namespace in the user-facing and nice-to-have groups.

**Why this priority**: Only planned restarts get a hold today.

**Independent Test**: Unit tests with fake Proxmox and Kubernetes clients; then the Rehearsal and a daytime Guest restart.

**Acceptance Scenarios**:

1. **Given** every Kubernetes VM has a Proxmox uptime under 20 min and the API server started under 20 min ago, **When** the controller starts or runs its check, **Then** it records one Cold start and applies the Hold within 60 s.
2. **Given** one worker rebooted (kured, a drain, a rebuild) and the others did not, **When** the controller checks, **Then** it records no Cold start and changes nothing.
3. **Given** a Cold start was recorded and its Hold applied, **When** the controller restarts, **Then** it applies no second Hold for the same Cold start.
4. **Given** the Proxmox API does not answer, **When** the controller checks, **Then** it applies no Hold, exports that Proxmox is unreadable, and `ColdStartProxmoxUnreadable` fires after 10 min.
5. **Given** a Deployment already at 0 with no `downscaler/original-replicas` (a Sablier-parked app), **When** the Hold is applied, **Then** it stays at 0 with no record, so the Release leaves it parked.

### User Story 2 - The Release follows the dependency graph at the disk's pace (Priority: P1)

**Acceptance Scenarios**:

1. **Given** a Hold and the critical group not yet Ready, **When** the controller runs, **Then** it releases nothing until every Deployment and StatefulSet in the critical group is Ready, or 30 min after the Hold.
2. **Given** the critical group is Ready, **When** the Release runs, **Then** it releases user-facing namespaces first and nice-to-have namespaces after every user-facing namespace is released, not Ready.
3. **Given** two releasable namespaces in one group, **When** the controller picks the next, **Then** it picks the one with more transitive dependents first, then by name.
4. **Given** `immich-memories` depends on `immich` and `immich` is released but not Ready, **When** the controller reaches `immich-memories`, **Then** it waits, and releases it once `immich` is Ready or 30 min after its group's release began.
5. **Given** two namespaces that depend on each other, **When** the first becomes releasable, **Then** both are released together.
6. **Given** the etcd WAL fsync p99 over 30 s is above 500 ms or the host HDD is saturated, **When** the controller sets the next tick's budget, **Then** it halves it, at most once per 30 s, and never releases fewer than 1 namespace a minute.
7. **Given** the disk is not busy and the budget held back a namespace that was free to go, **When** the controller sets the next budget, **Then** it adds 1 if a namespace became Ready that tick, the etcd WAL fsync p99 is under 250 ms, the HDD stall is at most 0.25 s/s and the budget last grew 30 s ago or more, up to 10; otherwise it keeps it.
8. **Given** a namespace's dependencies are still not Ready 30 min after its group's release began, **When** the deadline passes, **Then** the controller releases it, and `ColdStartDeadlineRelease` fires naming it.
9. **Given** a budget of N and N namespaces released and not yet Ready, **When** the controller runs, **Then** it releases nothing more until one of them is Ready or 30 min old, except the floor of 1 namespace a minute.

### User Story 3 - A forgotten Hold ends by itself (Priority: P1)

1. **Given** the controller stops during a Release, **When** 90 min have passed since the Cold start, **Then** GoKubeDownscaler restores every held namespace, with nothing else running.

### User Story 4 - Viktor rehearses without a restart (Priority: P1)

1. **Given** no Hold, **When** Viktor runs `homelab restart rehearse`, **Then** it creates the Rehearsal trigger, the controller applies the Hold and runs the Release exactly as for a Cold start with every VM left running, then deletes the trigger and records the timings.
2. **Given** `homelab restart rehearse --namespace echo`, **When** the controller runs it, **Then** it holds and releases `echo` only.
3. **Given** a maintenance window is open (any Deployment labelled `island-twin=true`), **When** a Rehearsal is asked for, **Then** the controller refuses it, deletes the trigger and records why.

### User Story 5 - Viktor sees the state (Priority: P2)

1. **Given** any state, **When** Viktor runs `homelab restart status`, **Then** it prints the controller's phase (idle, holding, releasing), the Cold start time, the budget, each group's released and Ready counts, and the next namespaces in the queue.

### Edge Cases

- A namespace with no `restart-group` label counts as critical and is never held, as in spec 007 (**group.implicit**).
- Cloud labels every `p-*` namespace `restart-group=3-nice-to-have` (infra#374), and the controller still never holds one (**hold.cloud**): GoKubeDownscaler excludes `^p-`, so it would never restore a held Project, and Cloud's admission policy refuses an edge or oauth2-proxy Deployment at 0.
- The service-graph app is nice-to-have, so it is held at a Cold start: the controller orders the Release from its own hourly copy (**graph.cache**).
- A planned restart needs no command before the shutdown: the Hold happens after the boot. Pods that start before the Hold are stopped by it.
- The controller is in the critical group and runs on k8s-master, so it comes up with the control plane.
- The NAS Boot report's "apps released" milestone reads the `downscaler/force-downtime` annotations and works unchanged.
- A Terraform apply during a Hold can set a held workload's replicas back: GoKubeDownscaler sets 0 again (spec 007 edge case).

## Requirements *(mandatory)*

### Functional Requirements

- **detect.cold-start**: The controller MUST record a Cold start when every Kubernetes VM (k8s-master and each worker VM in Proxmox) reports a Proxmox uptime under 20 min and the API server's start time is under 20 min ago. It MUST check at its start and every 30 s for 20 min after its start.
- **detect.partial**: A boot of some Kubernetes VMs but not all MUST NOT count as a Cold start.
- **detect.once**: The controller MUST record each Cold start, keyed by the API server's start time, in its state ConfigMap, and MUST NOT apply a second Hold for a recorded one.
- **detect.proxmox**: The controller MUST read Proxmox with its own read-only API token (role PVEAuditor). When Proxmox does not answer, it MUST apply no Hold and export `cold_start_proxmox_up 0`.
- **hold.targets**: The Hold MUST cover every namespace labelled `restart-group` `2-user-facing` or `3-nice-to-have`, and never a critical or unlabelled namespace.
- **hold.cloud**: The Hold MUST NOT cover a Cloud `p-*` namespace, whatever its `restart-group` label.
- **hold.apply**: For each target the controller MUST set `downscaler/force-downtime: "until <Cold start + 90 min, RFC 3339 UTC>"`, then scale each Deployment and StatefulSet above 0 replicas to 0 and suspend each unsuspended CronJob, writing `downscaler/original-replicas` in GoKubeDownscaler's own format, so the operator keeps them down and restores them. A workload already at 0 with no record MUST stay untouched.
- **hold.expiry**: A Hold MUST end by itself 90 min after the Cold start through GoKubeDownscaler, with the controller stopped.
- **release.infra-gate**: The Release MUST start when every Deployment and StatefulSet in the critical group is Ready, or 30 min after the Hold.
- **release.groups**: The controller MUST release every user-facing namespace before any nice-to-have namespace, and MUST NOT wait for user-facing namespaces to be Ready before it starts the nice-to-have group. Nice-to-have namespaces take the slots the budget leaves free (**pace.budget**).
- **release.order**: Within a group, the queue MUST order namespaces by transitive dependents in the graph, most first, then by name.
- **release.deps**: A namespace MUST be released only when every namespace it depends on by a Declared, Live or Wait-for edge is Ready, or 30 min after its group's release began. A namespace is Ready when each of its Deployments and StatefulSets has as many Ready replicas as it asks for.
- **release.pull-forward**: A nice-to-have namespace that a user-facing namespace depends on, directly or through others, MUST be released with the user-facing group (tv needs servarr).
- **release.cycles**: Namespaces in one dependency cycle MUST be released together.
- **release.remove**: Releasing a namespace MUST remove its `downscaler/force-downtime` annotation only; GoKubeDownscaler restores the workloads.
- **pace.signal**: Every 10 s the controller MUST read the etcd WAL fsync p99 over the last 30 s from etcd's metrics on k8s-master and the HDD IO stall of the Proxmox host from its node_exporter.
- **pace.budget**: The budget is how many namespaces may be in flight: released, not yet Ready, for at most 30 min after the release. It MUST start at 1, halve after a busy tick (fsync p99 at or over 500 ms, or an HDD stall) at most once per 30 s and keep its value after a busy tick within 30 s of the last halving, keep its value after a warm tick (fsync p99 at or over 250 ms, or an HDD stall over 0.25 s/s), and after any other tick on which it held back a namespace that was free to go and a namespace became Ready grow by 1, at most once per 30 s and up to 10; otherwise it MUST keep its value. An unknown signal does not stop growth, because growth needs readiness. The controller MUST release only while fewer than the budget are in flight, and MUST release at least 1 namespace a minute while any is releasable.
- **graph.cache**: Every hour the controller MUST copy the service-graph edges (`declared` and `live` kinds) and the Wait-for edges into ConfigMap `cold-start-graph`, and MUST order every Release from that copy.
- **graph.wait-for**: Each `dependency.kyverno.io/wait-for` entry `<service>.<namespace>:<port>` on a pod template MUST count as an edge to `<namespace>`.
- **graph.missing**: With no copy, the controller MUST order by group then by name, apply no dependency waits, and export `cold_start_graph_age_seconds` as absent so `ColdStartGraphStale` fires.
- **rehearsal.trigger**: ConfigMap `rehearsal` in namespace `cold-start-controller` MUST start a Rehearsal: a Hold and a Release as for a Cold start, over the namespaces in its `namespaces` key, or every target when the key is empty. The controller MUST delete the trigger when the Rehearsal ends and record its result in its state ConfigMap.
- **rehearsal.window**: The controller MUST refuse a Rehearsal while any Deployment carries `island-twin=true`.
- **priority.hub**: A critical namespace with at least 20 transitive dependents in the graph MUST carry the annotation `cold-start.viktorbarzin.me/hub: "true"`, declared in Terraform on the owning stack's `kubernetes_namespace`, and its pods MUST get priority class `critical-hub`, value 1,100,000, above `critical-gpu`. No other namespace carries it. The controller MUST compute which namespaces qualify at every graph refresh and MUST NOT write the annotation.
- **tf.ignore**: The Terraform Kubernetes provider MUST ignore annotations matching `^downscaler/` only, so Terraform owns the hub annotation.
- **runtime.placement**: The controller MUST run as one replica on k8s-master with host networking and priority class `system-cluster-critical`, in namespace `cold-start-controller` with `restart-group = 1-critical`.
- **status.state**: The controller MUST keep its phase, the Cold start time, the budget, and each namespace's release time and Ready time in ConfigMap `cold-start-state`, and export them as Prometheus metrics, with the count of namespaces in flight (`cold_start_in_flight`).
- **alert.deadline**: `ColdStartDeadlineRelease` MUST fire when the controller releases a namespace on a 30 min deadline, or because the Hold's end has passed, naming it. A Rehearsal with such a release MUST record a result other than `released`.
- **alert.down**: `ColdStartControllerDown` MUST fire when the controller has not been up for 5 min.
- **alert.proxmox**: `ColdStartProxmoxUnreadable` MUST fire after Proxmox is unreadable for 10 min.
- **alert.graph**: `ColdStartGraphStale` MUST fire when the graph copy is older than 6 h or missing.
- **alert.hub-drift**: The controller MUST export `cold_start_hub_drift{namespace,want}` for each namespace whose hub annotation differs from **priority.hub**, and `ColdStartHubDrift` MUST fire after 2 h of drift, naming the namespace and whether its stack's `kubernetes_namespace` must add or remove the annotation.
- **cli.retire**: `homelab restart hold`, `release` and `auto`, the `hold.auto` marker and the devvm timer that runs `auto` MUST be removed. `check`, `status` and `quiet` stay.
- **cli.rehearse**: `homelab restart rehearse [--namespace NS]...` MUST create the Rehearsal trigger and follow the controller's state until the Rehearsal ends.
- **group.moves**: `kured` MUST be in `3-nice-to-have`. `island` stays in `1-critical`: it has pods only during a maintenance window, so it costs nothing at a Cold start, and spec 005 **island.services** needs its pods to keep the critical priority class (Viktor, 2026-12-29).
- **runbook.steps**: `docs/runbooks/proxmox-host-restart.md` MUST start quiet mode with `homelab restart quiet on` before a planned restart, run no hold or release, and watch `homelab restart status` after the boot.

### Key Entities

- **Cold start**: one boot after every Kubernetes VM was down, keyed by the API server's start time.
- **Hold**: the `downscaler/force-downtime` annotation on a namespace, ending 90 min after the Cold start.
- **Graph copy**: ConfigMap `cold-start-graph`, the edges the Release orders by.
- **Budget**: how many namespaces may be starting at once: released and not yet Ready.
- **Rehearsal trigger**: ConfigMap `rehearsal` in `cold-start-controller`.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.unit**: Every acceptance scenario has a Go test that names its ID, green on GHA.
- **outcome.echo**: `homelab restart rehearse --namespace echo` holds `echo` within 60 s and releases it back Ready.
- **outcome.rehearsal**: A full Rehearsal with the host up releases user-facing before nice-to-have, never lets etcd fsync p99 stay above 500 ms for more than a minute while the budget is above 1, and returns every workload to its count.
- **outcome.guest-restart**: A daytime Guest restart, planned with Viktor, ends with every workload back and no action on the devvm.

## Assumptions

- The R730 HDD mirror stays the disk for VM volumes.
- GoKubeDownscaler 1.4.4 stays the actuator (spec 007 **operator.settings**).
- The service-graph aggregator keeps serving `/v1/graph` with `edges[].src`, `dst`, `kinds` and `stack_namespaces` (ADR-0065).
