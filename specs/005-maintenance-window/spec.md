# Feature Specification: Maintenance window

**Feature Branch**: `wizard/planned-maintenance`

**Created**: 2026-12-21

**Status**: Approved

**Input**: User description: "I want a generic solution that can move the apps without per-app handling ... on-demand machine. By default off, and when planned maintenance windows happen then I can turn on the Dell machine, and then failover." Settled in the grilling session of 2026-12-19 to 2026-12-21 and in `docs/plans/2026-12-21-planned-maintenance-failover-design.md`, sections 1 to 7 and 9. Decision record: ADR-0053.

Terms in bold are defined in `GLOSSARY.md`, under "Sites and backups".

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Viktor checks the list before any window (Priority: P1)

Viktor runs `homelab maintenance check`. It reads the live cluster, builds each **Twin** without creating it, and says what would block a window.

**Why this priority**: It is the only part that runs before the Precision is back in the cluster, and it catches a bad list entry before a real window.

**Independent Test**: Run it against the live cluster with today's list.

**Acceptance Scenarios**:

1. **Given** the two **Listed apps**, **When** Viktor runs `check`, **Then** it prints each **Twin**'s Deployment, its data copies and its Secret copies, and changes nothing.
2. **Given** an app reads a name that resolves to Sofia and the entry does not allow it, **When** `check` runs, **Then** it names the variable and the value's host and exits non-zero.
3. **Given** an entry's PVC is over 1 GiB or its host has forward auth, **When** `check` runs, **Then** it refuses that entry.
4. **Given** the plug entity, `dell-worker` or a marker store is missing, **When** `check` runs, **Then** it reports each one as a blocker for `start`.

### User Story 2 - Viktor opens a window with one command (Priority: P1)

Viktor runs `homelab maintenance start`. The Precision wakes, each **Listed app** moves to the **Island**, and the command ends with "R730 safe to shut down".

**Independent Test**: The drill in design section 9.

**Acceptance Scenarios**:

1. **Given** Sofia is fully up, **When** `start` runs, **Then** it sets the marker, wakes the Precision, builds the **Island**, moves each app, joins the tunnels, stops the Sofia connectors and passes the local and public checks, in that order.
2. **Given** any step fails, **When** `start` stops, **Then** it names the step and the app and leaves every earlier step in place for `abort`.
3. **Given** `start` was run before and stopped, **When** it runs again, **Then** it skips the steps already done.

### User Story 3 - Viktor closes the window with one command (Priority: P1)

The R730 is back. Viktor runs `homelab maintenance end`. Each app's data comes back to Sofia and the Precision switches off.

**Acceptance Scenarios**:

1. **Given** the R730 is up and the marker is set, **When** `end` runs, **Then** Sofia connectors come back first, then each app's data is restored, checked and swapped in, then the marker clears and the Precision switches off.
2. **Given** a restore, row-count compare or volume check fails, **When** `end` reaches it, **Then** it drops the restore database, scales the **Twin** back up, keeps the **Island** data and stops.
3. **Given** `abort` runs after an app's copy step, **When** it handles that app, **Then** it runs `end` for it.

### User Story 4 - Nothing deploys over a moved app (Priority: P1)

**Acceptance Scenarios**:

1. **Given** the marker is set, **When** anyone runs `scripts/tg` on a listed app's stack or on `cloudflared`, **Then** it refuses.
2. **Given** the marker cannot be read, **When** the same happens, **Then** it refuses too.
3. **Given** the marker is set, **When** `first-party-deploy` targets a listed app, **Then** it refuses.

### Edge Cases

- The plug is not chosen yet. `start` refuses until the config names it.
- `dell-worker` is not in the cluster. `start` refuses in its preflight, before it sets the marker, with that message. A node that is in the cluster but not Ready does not block `start`, because the wake step brings it up.
- Vault rotates DB passwords on its return. **Twins** use Secret copies taken at `start`.
- A CronJob that mounts an app's PVC is suspended for the window and resumed by `end`.
- A PVC of exactly 1 GiB passes **list.rules**. "Under 1 GiB" means at most 1 GiB, and Vaultwarden's PVC is exactly 1Gi.
- A Garage bucket counts as small at 1 GiB used or less. The bucket quota does not count.
- A Vault token that is missing or expired makes the marker unreadable, so the gate refuses the listed stacks (**marker.fail-closed**).
- The shop also deploys from its own repo. That pipeline is not gated during a window; the runbook lists it as an accepted limit.
- `maintenance-apps.yaml` cannot be parsed. The gate cannot tell listed from unlisted, so it refuses `cloudflared` and every stack or namespace the raw text names, and passes the rest with a warning. One style mistake in the list does not block every stack.
- The Workers KV namespace does not exist yet, because `cloudflared` creates it and the gate guards that stack. When Vault reads clear, the gate counts the missing namespace as clear: `start` sets Vault before KV, so no window can be open then. `check` still reports the missing namespace as a blocker for `start`.
- The Precision is in the cluster but not Ready, as it is between windows. `check` prints a note, not a blocker.

## Requirements *(mandatory)*

### Functional Requirements

- **list.file**: `maintenance-apps.yaml` MUST name each **Listed app** by namespace and Deployment, with its public hosts, a hostPort and the names it may lose. Each entry MUST also name its Terraform stack and the tunnel that serves its hosts.
- **list.rules**: An entry MUST be refused if its state is outside the shared Postgres, PVCs under 1 GiB and Garage buckets, or if a host has Authentik forward auth.
- **check.read-only**: `homelab maintenance check` MUST change nothing, and MUST exit non-zero on any blocker.
- **twin.generated**: A **Twin** MUST be generated from the live Deployment with the same image, env, Secrets, ConfigMaps and init containers, and only the changes in design section 4.
- **twin.labels**: A **Twin** MUST keep the app's labels and add `island-twin: "true"`, and MUST drop Reloader and Kyverno `wait-for` annotations.
- **twin.placement**: A **Twin** MUST select `dell-worker`, tolerate its taint and tolerate `unreachable` and `not-ready` with no time limit.
- **twin.names**: A **Twin** MUST use `dnsPolicy: None` with public resolvers and `hostAliases` pointing the shared Postgres and Garage names at the node IP. No env or Secret value is rewritten.
- **twin.secret-copies**: Each Secret a **Twin** uses MUST be a copy taken at `start`.
- **twin.scan**: The generator MUST refuse env, `envFrom`, Secret or ConfigMap values that name `cluster.local`, `.svc`, `viktorbarzin.me` or a Sofia address, unless the entry allows them.
- **twin.netpol**: A generated NetworkPolicy MUST admit the node IP and the `traefik` namespace on the app port.
- **island.parts**: The **Island** MUST be `island-postgres`, `island-garage`, `island-proxy` and one `island-connector-<tunnel>` per tunnel that serves a listed host, in namespace `island`, as in design section 3.
- **marker.set**: `start` MUST set the marker in Vault `secret/maintenance#active` and in Workers KV before it changes anything else. `end` MUST clear both last.
- **marker.fail-closed**: `scripts/tg` and `first-party-deploy` MUST refuse listed apps' stacks, images and the `cloudflared` stack when either marker is set or unreadable.
- **start.order**: `start` MUST run design section 5's steps in order, check each and stop on failure.
- **start.resumable**: `start`, `end` and `abort` MUST skip steps whose result is already in place.
- **end.order**: `end` MUST run design section 7's steps in order.
- **end.restore-checked**: `end` MUST restore into `<db>_restore` in one transaction, compare per-table row counts, and swap with connections blocked.
- **end.failure-keeps-twin**: On a failed check, `end` MUST drop the restore database, scale the **Twin** back up, keep the **Island** data and stop.
- **end.volumes-mirrored**: `end` MUST mirror PVCs back with deletion and check SQLite files with `PRAGMA integrity_check` and checksums.
- **abort.undo**: `abort` MUST undo an app's steps before its copy, and run `end` for it after.
- **purge.explicit**: **Island** data MUST stay on the Precision until the next `start` or `homelab maintenance purge`.
- **wake.plug**: `start` MUST switch on the HA London plug named in config. `end` MUST shut the Precision down, then switch it off.
- **ops.window-alert**: An alert MUST fire when a **Maintenance window** stays open for over 12 hours.

### Key Entities

- **Listed app**: namespace, Deployment, hosts, hostPort, allowed losses.
- **Twin**: the generated Deployment, its Secret copies, its PVC copies and its NetworkPolicy.
- **Maintenance window**: marker state, start time, the step each app has reached.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.check-live**: `homelab maintenance check` against the live cluster builds both **Twins** and reports only the Precision as a blocker.
- **outcome.drill**: The drill in design section 9 passes before the first real window.
- **outcome.minute-down**: Each listed app is down for at most about a minute at `start` and at `end`.

## Assumptions

- The Precision has to be set up once in London (plug, power button, Ubuntu boot entry). Until then `start` refuses before it sets the marker, because the plug is not named or `dell-worker` is not in the cluster.
- The drill and the first real window wait for that visit.
- The Vault marker is the path `secret/maintenance` with keys `active` (`"true"` or `"false"`), `started_at` (RFC 3339) and `state` (JSON: the list as `start` read it, each app's last step, recorded replicas, suspended CronJobs and Sofia connector replicas). `end` writes `active=false` and keeps the path.
- The Workers KV marker is the key `active` in the namespace titled `maintenance-marker`, which `stacks/cloudflared` creates. The value is `true` while a window is open, and the key is absent otherwise. The outage Worker of spec 004 reads the same key.
- **marker.fail-closed** covers every Terraform verb that reads state: `scripts/tg` refuses `plan`, `apply`, `destroy`, `refresh`, `import` and `state` on a listed stack and on `cloudflared`. `init`, `validate` and `fmt` pass.
- The Cloudflare account email is not in `maintenance-apps.yaml`. The CLI and the gate read `cloudflare_email` from `config.tfvars` at run time.
- **ops.window-alert** runs on mx2's gatus, outside Sofia, because Sofia Prometheus is off during a window.
