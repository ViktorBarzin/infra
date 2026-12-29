# Feature Specification: Restart waves

**Feature Branch**: `wizard/restart-waves`

**Created**: 2026-12-23

**Status**: Approved (plan approved by Viktor on 2026-12-23: "Let's do it. Test as much as you can overnight.")

**Amended**: 2026-12-27, requirement group.legacy-values removed: every namespace carries a three-group value, so an old value now counts as unknown (check.labels).

**Amended**: 2026-12-29, the devvm hold and release are superseded by spec 014, the Cold-start controller (ADR-0068): the `hold.*` requirements except hold.expiry, every `release.*` requirement including release.auto, hold.auto, quiet.on (started by `hold --auto-release`), quiet.off as run by a release, status.show, cli.dry-run, cli.namespace, cli.presence and runbook.steps. User Stories 2, 3 and 6, and the hold parts of User Story 7, describe the retired verbs. The groups (`group.*`), `check.*`, operator.settings, operator.inert, hold.expiry, tf.ignore and quiet mode run by hand (quiet.manual and the other `quiet.*` pieces) stand.

**Input**: User description: "can we stagger the boot so we fix the storm?" Settled in the grilling session of 2026-12-23 and in `docs/plans/2026-12-23-restart-boot-waves.md`: start pods in waves, not VMs; four groups ("critical infra apps, that are needed for infra, authentik, traefik to work ... then must have apps like mailserver, vaultwarden and similar. then user-facing like tatkovagradina and others that have real user traffic, then nice-to-have like forgejo and other apps"); release in batches that wait for Ready; the state lives in an open-source operator, GoKubeDownscaler; the group is a label on each namespace, set in each stack's Terraform; the tool is `homelab restart`. Decision record: ADR-0058.

On 2026-12-23 about 460 pods started together on one spinning-disk mirror after a host restart, and the cluster took 96 min to recover. This feature holds the apps of groups 2 and 3 at zero through a restart and brings them back one group at a time, so the core gets the disk first.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Viktor checks the groups before a restart (Priority: P1)

Viktor runs `homelab restart check`. It lists each group's namespaces and says what would stop a hold.

**Why this priority**: A namespace with no group would be missed by the hold and start with the host.

**Independent Test**: Run it against the live cluster.

**Acceptance Scenarios**:

1. **Given** the live cluster, **When** Viktor runs `check`, **Then** it prints each group with its namespaces and workload count, and changes nothing.
2. **Given** a namespace with no `restart-group` label, or a value that is not one of the three groups, **When** `check` runs, **Then** it names that namespace and exits non-zero.
3. **Given** `kube-system`, `kube-public`, `kube-node-lease`, `default` or a `p-*` namespace has no label, **When** `check` runs, **Then** it counts that namespace in group 1 and does not fail.
4. **Given** the operator Deployment is missing or not Ready, **When** `check` runs, **Then** it says so and exits non-zero.
5. **Given** a Deployment labelled `island-twin=true`, as each Twin is during a maintenance window, **When** `check` runs, **Then** it says a maintenance window is open, names the first Twin and exits non-zero.

### User Story 2 - Viktor holds groups 2 and 3 before a shutdown (Priority: P1)

Viktor runs `homelab restart hold`. Every workload in groups 2 and 3 goes to zero and keeps a record of its count.

**Independent Test**: Hold `echo` alone with `--namespace echo`.

**Acceptance Scenarios**:

1. **Given** no hold, **When** `hold` runs, **Then** every namespace in groups 2 and 3 gets `downscaler/force-downtime: "until <now + 6 h, RFC 3339 UTC>"`, and `hold` waits until each Deployment and StatefulSet there has 0 replicas and each CronJob is suspended.
2. **Given** a workload that was already at 0, **When** the hold starts, **Then** it stays at 0 and gets no record, so a release leaves it at 0.
3. **Given** `--for 2h`, **When** `hold` runs, **Then** the annotation ends 2 h from now.
4. **Given** a hold is in place, **When** `hold` runs again, **Then** it moves the end time to now plus `--for` and changes nothing else.
5. **Given** a workload is not at 0 after 5 min, **When** `hold` stops waiting, **Then** it names the workload and exits non-zero.
6. **Given** a Deployment labelled `island-twin=true`, **When** `hold` runs, with or without `--namespace`, **Then** it says a maintenance window is open, annotates nothing and exits non-zero.
7. **Given** the operator is not Ready after a boot and namespaces carry a hold, **When** `hold --for 2h` runs, **Then** it moves their end time to 2 h from now, holds no other namespace, says in one line that it does not wait for workloads to stop, and exits zero.
8. **Given** the operator is not Ready and `echo` carries no hold, **When** `hold --namespace echo` runs, **Then** it refuses, annotates nothing and exits non-zero.

### User Story 3 - Viktor releases the groups after the boot (Priority: P1)

Viktor runs `homelab restart release`. It waits for the core, then brings back group 2, then 3, in batches.

**Independent Test**: Hold and release `echo`; then the full rehearsal in plan.md.

**Acceptance Scenarios**:

1. **Given** a hold and a healthy group 1, **When** `release` runs, **Then** it removes the annotation from group 2's namespaces batch by batch, then group 3's, and each workload returns to the count it had when the hold started.
2. **Given** group 1 is not healthy, **When** `release` runs, **Then** it waits up to 30 min, printing which checks fail, and releases nothing until they pass. At 30 min it exits non-zero.
3. **Given** `--force`, **When** `release` runs, **Then** it skips the health wait.
4. **Given** a stuck `fstrim` on a node while `release` waits, **When** it checks the nodes, **Then** it kills that process and prints the node, PID and path.
5. **Given** a batch is not Ready after 10 min, **When** `release` stops waiting for it, **Then** it names the workloads that are not Ready and goes on to the next batch.
6. **Given** `release` stopped part way, **When** it runs again, **Then** it skips namespaces that are no longer held and goes on.
7. **Given** no namespace is held, **When** `release` runs, **Then** it prints `Nothing is held.` and exits zero.
8. **Given** removing a hold fails, **When** it still fails after 2 min of tries, **Then** `release` goes on with the next batch, and ends by naming that namespace as still held and exiting non-zero.

### User Story 4 - A forgotten hold ends by itself (Priority: P1)

**Acceptance Scenarios**:

1. **Given** a hold whose end time has passed, **When** the operator next runs, **Then** it restores every held workload at once, with no `release`.

### User Story 5 - Viktor sees the state of a restart (Priority: P2)

**Acceptance Scenarios**:

1. **Given** any state, **When** Viktor runs `homelab restart status`, **Then** it prints each held namespace with its end time and, for each group, how many workloads are Ready out of how many.

### User Story 6 - Viktor tests without a restart (Priority: P2)

**Acceptance Scenarios**:

1. **Given** `--dry-run`, **When** `hold` or `release` runs, **Then** it prints what it would annotate, the health checks and each batch in order, and changes nothing.
2. **Given** `--namespace <ns>` (repeatable), **When** `hold` or `release` runs, **Then** it acts on those namespaces only. A group 1 namespace is refused.

### User Story 7 - A planned restart is quiet, and quiet mode ends by itself (Priority: P1)

Viktor or an agent runs `homelab restart hold --auto-release` before a planned restart. Before it holds anything, quiet mode starts: an Alertmanager silence, a HetrixTools maintenance window for every uptime monitor, and the rpi-sofia uplink watcher stopped. Each ends by itself at the hold's end time, and a release that leaves nothing held ends all three early. On 2026-12-26 HetrixTools posted 34 messages to Slack #downtime-alerts during the restarts, and the watcher's hand-set 7 h resume fired while the host was still hung and emailed emo (infra#330).

**Why this priority**: The devvm is down too in a hung boot, so nothing on it can end quiet mode; each piece must end on its own system.

**Independent Test**: `homelab restart quiet on --for 10m`, then `quiet status`, then `quiet off`, with no hold.

**Acceptance Scenarios**:

1. **Given** no hold, **When** `hold --auto-release` runs with no `--namespace` and nothing refuses it, **Then** before it annotates a namespace it creates a silence with matcher `alertname=~".+"` that ends at the hold's end time, one HetrixTools scheduled maintenance window without notifications per uptime monitor from the next whole minute at least 15 s ahead to the end time rounded up to the minute, and a transient timer `homelab-quiet-resume.timer` on rpi-sofia that starts `home-uplink-watch.timer` at the end time, and stops `home-uplink-watch.timer`.
2. **Given** a hold that is refused, a hold with `--namespace`, or a hold without `--auto-release`, **When** it runs, **Then** it starts no quiet mode.
3. **Given** one piece fails, such as Alertmanager not answering, **When** `hold --auto-release` runs, **Then** it prints a warning that names that piece as not quiet, sets up the other two, and holds as before.
4. **Given** quiet mode is on, **When** a full `release` ends with no namespace held, or `quiet off` runs, **Then** it expires the recorded silence, deletes the recorded HetrixTools windows and takes their monitors out of maintenance, stops `homelab-quiet-resume.timer` and starts `home-uplink-watch.timer`, and removes the record.
5. **Given** lifting one piece fails, **When** `release` or `quiet off` runs, **Then** it still lifts the other two, keeps the failed piece in the record, names it and exits non-zero.
6. **Given** quiet mode is on and nothing lifts it, **When** the end time passes, **Then** the silence, the HetrixTools windows and the Pi resume timer end or fire with nothing on the devvm running.
7. **Given** quiet mode is on, **When** `hold --auto-release` runs again, **Then** it sets up all three until the new end time, then lifts the pieces of the old record that it replaced.
8. **Given** `quiet on --for 10m`, **When** it runs, **Then** it starts quiet mode until 10 min from now and annotates, scales and arms nothing.
9. **Given** HetrixTools answers 401, 403 or 429, **When** quiet mode calls it, **Then** it makes no further HetrixTools call in that run and names the status. After any failed window it schedules no more windows in that run.
10. **Given** `hold --auto-release --dry-run`, **When** it runs, **Then** it says it would start quiet mode until the end time and calls none of the three.

### Edge Cases

- A Cloud `p-*` namespace is never held. Cloud owns it, and Cloud's admission policy refuses an edge Deployment at 0. It starts with the host.
- A Sablier app parked at 0 at the hold stays at 0 and gets no record. If a visitor wakes a held Sablier app, the operator sets it back to 0 within 30 s and records the woken count, so `release` brings it back awake and Sablier parks it later.
- A Terraform or Helm apply during a hold can set a held workload's replicas back. The operator sets 0 again within 30 s and records the applied count. Terraform ignores `downscaler/*` annotations, so a plan during a hold shows no change from them.
- A CronJob held over its schedule runs once at release when it has no `startingDeadlineSeconds`, because Kubernetes starts the last missed run.
- DaemonSets and Jobs are never held.
- Alertmanager is in group 2, so the hold stops it: quiet mode creates the silence before the first annotation. Alertmanager keeps silences on its PVC, so the silence lasts through the restart. A hold run again while Alertmanager is held cannot move the silence's end time; it warns, and the old silence still ends at the old end time.
- Gatus on mx2 keeps posting "homelab unreachable" and its recovery to #alerts. Quiet mode leaves it alone; it is the view from outside.
- A HetrixTools window has minute precision, so it starts up to 75 s after quiet mode and ends up to 59 s after the hold.
- Deleting a HetrixTools window that has started leaves its monitor in maintenance; only the window's own end or a PUT ends it. On 2026-12-26 all 10 monitors stayed `maint_dnd` after their windows were deleted, so `quiet.off` ends each monitor's maintenance too. A window's own end did return all 10 to `active`, also after a second `quiet on` had replaced a started window.
- The Pi resume timer is transient. If the Pi reboots during quiet mode, the watcher starts at boot, because `home-uplink-watch.timer` is enabled.
- The operator skips a workload whose controller owner is a kind it knows (a Deployment, StatefulSet, CronJob, Job, CNPG Cluster, Prometheus, HelmRelease, Argo Rollout and a few more). Owners of other kinds, such as the Calico operator's Installation, do not stop it. On 2026-12-23 every workload with a controller owner was in `calico-system`, group 1.
- tv in group 2 uses servarr in group 3, which comes back with group 3. chrome-service, whose Chrome workers tv leases, is in group 2 with tv (infra#317).
- The operator is in group 1. If it crashes while the API server is not up, kubelet restarts it.
- Monitoring is in group 2, so Prometheus and Alertmanager are down while held. The 6 h end time is the safety net for a forgotten release.
- During a maintenance window each Twin is a Deployment in its app's namespace, so the operator would scale it to 0 with the rest. `hold` refuses while any Twin exists, and a restart during a window skips `hold` and `release`.

## Requirements *(mandatory)*

### Functional Requirements

- **group.label**: Every namespace MUST carry the label `restart-group` with one of `1-critical`, `2-user-facing` or `3-nice-to-have`, set by the Terraform that creates the namespace. Until 2026-12-27 there were four groups, with `2-must-have` between group 1 and the user-facing apps; Viktor removed it and its namespaces moved to the other three.
- **group.priority**: A namespace's group MUST also set the priority class of its pods: `critical`, `user-facing` or `nice-to-have`, each with a `-gpu` twin for a pod that requests a GPU (docs/plans/2026-12-27-priority-follows-restart-group.md, ADR-0066). The `woodpecker` namespace gets `ci`, and `p-*` namespaces get `guest`.
- **group.implicit**: `kube-system`, `kube-public`, `kube-node-lease`, `default` and every `p-*` namespace MUST count as group 1 when they have no label.
- **group.agent-gateway**: The `agent-pool` namespace MUST be in `1-critical`. Every Claude Code session on the devvm and in the cluster reaches its model through it, the one that runs `release` included, so holding it stops that session. The rehearsal of 2026-12-24 held it and its session lost its model from 03:11 to 06:06 UTC, until the hold expired.
- **group.new-namespace**: The `tanstack_app` module MUST set the label, `3-nice-to-have` unless the caller picks another group, and `docs/agents/new-app.md` MUST say how to pick it.
- **check.read-only**: `homelab restart check` MUST change nothing.
- **check.labels**: `check` MUST name each namespace with no label or an unknown value, outside **group.implicit**, and exit non-zero.
- **check.operator**: `check` MUST exit non-zero when the operator Deployment is missing or not Ready.
- **check.window**: `check` MUST exit non-zero while any Deployment carries the label `island-twin=true`, which a maintenance window puts on each Twin. It MUST say that a maintenance window is open, with the number of Twins and the first one.
- **hold.annotate**: Unless **hold.window** refuses, and except as **hold.operator-down** limits it, `hold` MUST set `downscaler/force-downtime: "until <RFC 3339 UTC>"` on each namespace in groups 2 and 3, never on group 1. The end time MUST be now plus `--for`, 6 h by default, between 1 min and 24 h. *Superseded 2026-12-29 by spec 014 (ADR-0068).* The Cold-start controller applies the Hold after the boot (014 hold.targets, hold.apply).
- **hold.window**: `hold` MUST refuse, annotate nothing and exit non-zero while any Deployment carries `island-twin=true`, with or without `--namespace`. *Superseded 2026-12-29 by spec 014 (ADR-0068).* Spec 014 refuses only a Rehearsal during a maintenance window (rehearsal.window).
- **hold.wait**: Except under **hold.operator-down**, `hold` MUST wait up to 5 min until each Deployment and StatefulSet in the held namespaces has 0 replicas and each CronJob is suspended, then name any that are not and exit non-zero. *Superseded 2026-12-29 by spec 014 (ADR-0068).*
- **hold.operator-down**: While the operator Deployment is missing or not Ready, `hold` MUST NOT annotate a namespace that carries no `downscaler/force-downtime`, and MUST name each such target as refused. When nothing else refuses the hold (**check.labels**, **cli.namespace**, **hold.window**) and at least one target carries the annotation, `hold` MUST move the end time of those targets to now plus `--for`, whether or not it has passed, MUST NOT wait for their workloads to stop, MUST say so in one line, and MUST exit non-zero when it refused a target. With no target that carries the annotation, it MUST refuse, annotate nothing and exit non-zero. After a host restart the operator comes up after the boot, and it starts every app of an ended hold at once: this lets `hold` move the end time first. A marker it leaves under **hold.auto** keeps its boot IDs, because `release` waits for the operator, so the restart in the marker has not been released. *Superseded 2026-12-29 by spec 014 (ADR-0068).* The Hold now starts after the boot, so there is no end time to move.
- **hold.auto**: With `--auto-release`, after a hold that was not refused, `hold` MUST save, in a marker file on the machine that runs it, the hold time, the hold's end time and the kubelet boot ID of each node without the opportunistic taint. While the marker's restart is under way (an end time ahead, not every node booted again, and less than 15 min since the first one was back), a second `hold --auto-release` MUST keep its boot IDs and move only the end time, and so MUST one under **hold.operator-down**; otherwise it MUST save a new marker, so a hold run again after a finished restart is not released by `auto`. A hold without `--auto-release` MUST remove the marker. Marker writes, and the reads they act on, MUST happen under the lock of **release.auto**. *Superseded 2026-12-29 by spec 014 (ADR-0068).* The marker is removed (014 cli.retire).
- **release.gate**: `release` MUST wait, up to 30 min, until these pass: the operator Deployment Ready, a Vault pod with `vault-active=true` Ready, the dbaas CNPG cluster healthy with its primary Ready, the dbaas MySQL StatefulSet Ready, and the Technitium, Traefik and Authentik server Deployments Ready. The 30 min MUST count from when `release` starts: while the API server does not answer, `release` MUST read again, and the gate gets the time that is left. `--force` MUST skip the checks, not the wait for the API server. On timeout it MUST exit non-zero, release nothing and name the failing checks, or the read error when the API server never answered. *Superseded 2026-12-29 by spec 014 (ADR-0068).* The controller waits for every Deployment and StatefulSet of group 1, or 30 min (014 release.infra-gate).
- **release.fstrim**: Before the gate's first check and on each retry, `release` MUST look on each node for an `fstrim` process running over 1 min whose last argument is an absolute path that `mountpoint` reports is not a mount point (exit 32), kill it with `sudo kill -9`, and print the node, PID and path. *Superseded 2026-12-29 by spec 014 (ADR-0068).* Nothing kills the trim now; the CSI node plugin's `edge` build skips it, and `ProxmoxCsiUnstageStuck` catches it.
- **release.order**: `release` MUST release group 2, then 3, except as **release.retry** allows. Within a group it MUST sort namespaces by name, with `forgejo` first because claude-agent and ha-fleet-ops clone from it when they start, and pack them into batches of at most 40 workloads (Deployments, StatefulSets and CronJobs). A namespace with more than 40 is a batch alone. `uptime-kuma` MUST be the last batch. *Superseded 2026-12-29 by spec 014 (ADR-0068).* Order is by dependency graph and disk pace (014 release.order, release.deps, pace.budget).
- **release.retry**: When removing a hold fails, `release` MUST try again for up to 2 min. If it still fails, `release` MUST go on with the next batch and leave that namespace held, so a later group can come back while a namespace of an earlier group is still held. A read that fails after the gate MUST also be tried again for up to 2 min. *Superseded 2026-12-29 by spec 014 (ADR-0068).*
- **release.wait**: After each batch, `release` MUST wait up to 5 min until each Deployment and StatefulSet in it has as many Ready replicas as it asks for, then name those that are not and go on. *Superseded 2026-12-29 by spec 014 (ADR-0068).*
- **release.resumable**: `release` MUST skip namespaces that carry no `downscaler/force-downtime`, so it can run again after a stop. *Superseded 2026-12-29 by spec 014 (ADR-0068).* The controller resumes from its state ConfigMap (014 detect.once, status.state).
- **release.summary**: `release` MUST end with the workloads that are not Ready and the namespaces still held, and exit non-zero when there are any. When the last read fails, it MUST still print the summary, with Ready as each batch's wait left it. *Superseded 2026-12-29 by spec 014 (ADR-0068).*
- **release.auto**: `homelab restart auto` MUST do nothing without the marker, and MUST remove a marker whose end time has passed. Otherwise it MUST run `release` once every node in the marker reports a new boot ID and is Ready, or 15 min after it first saw a node with a new boot ID, and remove the marker when `release` ends without an error. A full `release` that ends without an error MUST also remove the marker. `hold` and `release` MUST take one lock per user, and `auto` MUST wait while another holds it. A devvm timer MUST run `homelab restart auto` a minute after the devvm boots and a minute after each run ends, so a host restart needs no person or agent to release. *Superseded 2026-12-29 by spec 014 (ADR-0068).* The devvm timer `homelab-restart-auto` is removed (014 cli.retire).
- **quiet.on**: A `hold --auto-release` with no `--namespace` and no `--dry-run` MUST start quiet mode until the hold's end time after its refusal checks pass and before it writes the first annotation, in both a new hold and one under **hold.operator-down**. No other hold starts it. *Superseded 2026-12-29 by spec 014 (ADR-0068).* No hold starts quiet mode; the runbook runs `quiet on` before a planned restart (014 runbook.steps).
- **quiet.silence**: Quiet mode MUST create an Alertmanager silence with the matcher `alertname=~".+"` whose endsAt is the end time.
- **quiet.hetrix**: Quiet mode MUST schedule one HetrixTools maintenance window without notifications for each uptime monitor that the v3 Uptime Monitors call lists, from the first whole UTC minute at least 15 s ahead to the end time rounded up to the next minute, in timezone `UTC`. HetrixTools answers 400 "starting time cannot be in the past" to the current minute (seen 2026-12-26). After the first window that fails, it MUST schedule no more in that run and name every monitor left out.
- **quiet.uplink**: Quiet mode MUST first set the transient timer `homelab-quiet-resume.timer` on rpi-sofia (`pi@192.168.1.10`) to run `systemctl start home-uplink-watch.timer` at the end time, and only then stop `home-uplink-watch.timer`. When the resume timer cannot be set, it MUST leave the watcher running.
- **quiet.expiry**: Each piece MUST end by itself at the end time on its own system: the silence's endsAt, the HetrixTools window's end and the Pi's resume timer.
- **quiet.best-effort**: A piece that fails MUST NOT stop the hold. The hold MUST print a warning that names each piece that is not quiet. `quiet on` MUST exit non-zero when any piece failed. Since 2026-12-29 (spec 014) only `quiet on` starts quiet mode, so the hold part no longer applies.
- **quiet.record**: Quiet mode MUST record the end time, the silence ID, each HetrixTools window ID with its monitor, and the Pi resume unit in `restart-quiet.json`, in the directory of the **hold.auto** marker, mode 600, and save it after each piece. A record whose end time has passed counts as no record. Since 2026-12-29 (spec 014) the marker is gone; the record stays in the same directory, `~/.local/state/homelab`.
- **quiet.again**: When quiet mode starts while a record is live, it MUST set up each piece until the new end time and then lift the recorded piece it replaced. A recorded piece that it could not replace or lift MUST stay in the record.
- **quiet.off**: A full `release` (no `--namespace`, no `--dry-run`), run by hand or by `auto`, that ends with no namespace held, and `quiet off`, MUST lift each recorded piece: expire the silence, delete each HetrixTools window and then take its monitor out of maintenance with v3 PUT Uptime Monitor Maintenance (`enabled: false`), stop `homelab-quiet-resume.timer` and start `home-uplink-watch.timer`. It MUST try all three when one fails, remove each lifted piece from the record, delete the record when none is left, and exit non-zero naming each piece it could not lift. A HetrixTools 404 counts as lifted. A record past its end time is deleted with no call. A release that leaves a namespace held MUST keep quiet mode and say so. Since 2026-12-29 (spec 014) no release lifts quiet mode: only `quiet off` and each piece's own end time do. The release part is superseded.
- **quiet.manual**: `homelab restart quiet on --for D` (1 min to 24 h, default 6 h) MUST start quiet mode until now plus D, and `quiet off` MUST lift it. Neither MUST annotate, scale, or write the **hold.auto** marker.
- **quiet.status**: `homelab restart quiet status` MUST print the record and the live state of each recorded piece: the silence's state and endsAt, the recorded HetrixTools windows from one Schedule Maintenance list call, and both Pi timers. It MUST change nothing.
- **quiet.hetrix-budget**: The HetrixTools client MUST make no further call in a run after a 401, 403 or 429, and MUST wait for the rate-limit reset when the last answer left no call in the user limit, rather than send a call that would get 429.
- **quiet.gatus**: Quiet mode MUST NOT quiet Gatus.
- **status.show**: `status` MUST print each held namespace with its end time, and each group's Ready and total workload counts. *Superseded 2026-12-29 by spec 014 (ADR-0068).* `status` prints the controller's state (014 status.state, User Story 5).
- **cli.dry-run**: `hold` and `release` MUST accept `--dry-run`, print what they would do and change nothing. *Superseded 2026-12-29 by spec 014 (ADR-0068).*
- **cli.namespace**: `hold` and `release` MUST accept `--namespace` (repeatable) to act on those namespaces only, and MUST refuse a group 1 namespace. *Superseded 2026-12-29 by spec 014 (ADR-0068).* `homelab restart rehearse --namespace` takes its place for tests (014 cli.rehearse).
- **cli.presence**: `hold` and `release` MUST hold the presence claim `infra:restart-waves` for their run, unless `--dry-run`. The claim MUST last 30 min for `hold` and 6 h for `release`, and the verb MUST take the claim again every 5 min while it runs, so the claim holds through a long release. presence keeps its claims in beads-server, a group 2 namespace, so a claim taken while it is held writes nothing until it is back. beads-server is in group 2 so that presence works again from the first release batches. *Superseded 2026-12-29 by spec 014 (ADR-0068).*
- **operator.settings**: Stack `stacks/kube-downscaler` MUST run GoKubeDownscaler 1.4.4 from its Helm chart in namespace `kube-downscaler`, with `--default-uptime=always`, `--grace-period=0s`, included resources `deployments`, `statefulsets` and `cronjobs`, and excluded namespaces `kube-system`, `kube-downscaler` and `^p-`.
- **operator.inert**: Without a `downscaler/force-downtime` annotation, the operator MUST change no workload that has no `downscaler/original-replicas` record.
- **hold.expiry**: When a hold's end time passes, the operator MUST restore every workload it holds there. Since 2026-12-29 (spec 014) the end time is 90 min after the Cold start (014 hold.apply, hold.expiry).
- **tf.ignore**: The Terraform Kubernetes provider MUST ignore annotations matching `^downscaler/` on every stack.
- **runbook.steps**: `docs/runbooks/proxmox-host-restart.md` MUST run `check` in the pre-flight, start quiet mode through `hold --auto-release` (**quiet.on**), run `release` after the boot, and record when Vault had a leader. (Until 2026-12-26 it also pointed the NAS watcher's public target at a group 1 host; spec 008 retired the watcher, report.retire-watcher.) It MUST say that during a maintenance window `check` fails on **check.window** and the restart skips `hold` and `release`. *Superseded 2026-12-29 by spec 014 (ADR-0068).* The runbook starts quiet mode by hand, runs no hold or release, and watches `homelab restart status` (014 runbook.steps).

### Key Entities

- **Restart group**: the `restart-group` label value of a namespace.
- **Hold**: the `downscaler/force-downtime` annotation on a namespace, with its end time.
- **Record**: the `downscaler/original-replicas` annotation the operator writes on a workload it scales to 0.
- **Quiet mode**: the silence, the HetrixTools windows and the stopped uplink watcher that a planned restart sets up, each with the hold's end time, recorded in `restart-quiet.json`.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.check-clean**: `homelab restart check` on the live cluster finds no namespace without a group.
- **outcome.echo**: On `echo`, a hold takes it to 0 within 60 s, a release brings it back Ready, and a 2 min hold ends by itself within 60 s of its end time.
- **outcome.rehearsal**: A full hold and release of groups 2 and 3, with the host up, returns every workload to its count, and the summary lists every workload that was not Ready.
- **outcome.quiet**: `quiet on --for 10m` creates a silence ending in 10 min, 10 HetrixTools windows, and a stopped watcher with a resume timer at the end time; `quiet off` lifts all three.
- **outcome.inert**: With the operator running and no hold, no workload changes replicas over 10 min.

## Assumptions

- The R730 HDD mirror stays the only disk for VM volumes (Viktor declined moving volumes to SSD over write wear).
- Nodes accept `ssh wizard@<node InternalIP>` with passwordless `sudo`, as the runbook uses.
- About 207 pods (group 1, DaemonSets, `p-*`) still start with the host. The storm shrinks by about half; it does not go away.
