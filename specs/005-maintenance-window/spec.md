# Feature Specification: Maintenance window

**Feature Branch**: `wizard/maintenance-default-move`

**Created**: 2026-12-21. **Amended**: 2026-12-22 (default move, Island tiers, Authentik and Redis on the Island); 2026-12-27 (Island tiers removed: a **Twin** takes its namespace's restart-group class, ADR-0066; twin.class-from-group replaces tier.classes)

**Status**: Approved (amendment of 2026-12-22, approved by Viktor the same day)

**Input**: User description: "I want a generic solution that can move the apps without per-app handling ... on-demand machine. By default off, and when planned maintenance windows happen then I can turn on the Dell machine, and then failover." Settled in the grilling session of 2026-12-19 to 2026-12-21 and in `docs/plans/2026-12-21-planned-maintenance-failover-design.md`, sections 1 to 7 and 9. Amended in the grilling session of 2026-12-22: "we should move as much as we can ... the goal is to have the infra working as much as possible in degraded mode", "instead of an allow list, to have a block list so that by default we move everything and only exclude certain apps", and "we should have a prioritized list so the scheduler can try to move things". Decision records: ADR-0053, ADR-0055, ADR-0066.

Terms in bold are defined in `GLOSSARY.md`, under "Sites and backups".

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Viktor checks what would move before any window (Priority: P1)

Viktor runs `homelab maintenance check`. It reads the live cluster, works out which Deployments move, builds each **Twin** without creating it, and says what would block a window.

**Why this priority**: It is the only part that runs before the Precision is back in the cluster, and it shows the moved set before a real window.

**Independent Test**: Run it against the live cluster with today's list.

**Acceptance Scenarios**:

1. **Given** the live cluster, **When** Viktor runs `check`, **Then** it prints each **Moved app** with its namespace's restart group, each **Twin**'s Deployment, data copies and Secret copies, and changes nothing.
2. **Given** a Deployment reads a name that resolves to Sofia and that name is not an **Absent service**, **When** `check` runs, **Then** it lists that Deployment as staying, names the variable and the value's host, and still exits zero when nothing blocks the window.
3. **Given** a Deployment has a PVC over 1 GiB, an NFS volume, a Postgres database over 1 GiB or a MySQL database, **When** `check` runs, **Then** it lists that Deployment as staying with the reason.
4. **Given** the plug entity, `dell-worker` or a marker store is missing, **When** `check` runs, **Then** it reports each one as a blocker for `start` and exits non-zero.
5. **Given** a namespace on the exclude list, **When** `check` runs, **Then** it lists the namespace as staying with the reason from the list.

### User Story 2 - Viktor opens a window with one command (Priority: P1)

Viktor runs `homelab maintenance start`. The Precision wakes, the **Island services** start, each **Moved app** moves to the **Island** in restart-group order, and the command ends with "R730 safe to shut down".

**Independent Test**: The drill in design section 9.

**Acceptance Scenarios**:

1. **Given** Sofia is fully up, **When** `start` runs, **Then** it sets the marker, wakes the Precision, starts the **Island services**, copies data and starts **Twins** in restart-group order, joins the tunnels, stops the Sofia connectors and passes the local and public checks, in that order.
2. **Given** the Precision has no room for every **Twin**, **When** `start` creates them, **Then** the scheduler places higher restart groups first, evicts lower groups to make room, and `start` reports each **Twin** left Pending.
3. **Given** any step fails, **When** `start` stops, **Then** it names the step and the app and leaves every earlier step in place for `abort`.
4. **Given** `start` was run before and stopped, **When** it runs again, **Then** it skips the steps already done.

### User Story 3 - Viktor closes the window with one command (Priority: P1)

The R730 is back. Viktor runs `homelab maintenance end`. Each app's data comes back to Sofia and the Precision switches off.

**Acceptance Scenarios**:

1. **Given** the R730 is up and the marker is set, **When** `end` runs, **Then** Sofia connectors come back first, then each app's data is restored, checked and swapped in, then the marker clears and the Precision switches off.
2. **Given** a restore, row-count compare or volume check fails, **When** `end` reaches it, **Then** it drops the restore database, scales the **Twin** back up, keeps the **Island** data and stops.
3. **Given** `abort` runs after an app's copy step, **When** it handles that app, **Then** it runs `end` for it.

### User Story 4 - Nothing deploys during a window (Priority: P1)

**Acceptance Scenarios**:

1. **Given** the marker is set, **When** anyone runs a state verb of `scripts/tg` on any stack, **Then** it refuses.
2. **Given** the marker cannot be read, **When** the same happens, **Then** it refuses too.
3. **Given** the marker is set, **When** `first-party-deploy` targets any app, **Then** it refuses.

### User Story 5 - People sign in on the Island (Priority: P1)

**Acceptance Scenarios**:

1. **Given** a window is open, **When** a person opens an app that signs in through Authentik OIDC, **Then** sign-in works against the Authentik **Twin**.
2. **Given** a window is open, **When** a person opens a host behind Authentik forward auth, **Then** `island-proxy` asks the Authentik **Twin** before it passes the request on, and an anonymous request gets the sign-in page.
3. **Given** a request carries its own `X-Authentik-*` headers, **When** it reaches `island-proxy`, **Then** those headers are removed before the forward-auth call.

### Edge Cases

- The plug is not chosen yet. `start` refuses until the config names it.
- `dell-worker` is not in the cluster. `start` refuses in its preflight, before it sets the marker, with that message. A node that is in the cluster but not Ready does not block `start`, because the wake step brings it up.
- Vault rotates DB passwords on its return. **Twins** use Secret copies taken at `start`.
- CronJobs do not move. A CronJob that mounts a moved PVC is suspended for the window and resumed by `end`. The others run in Sofia as usual once the R730 is back. A **Loop** does not move either (**twin.no-loop**): it stops with the Sofia pod and starts again when `end` scales the Sofia Deployment back.
- A PVC or a Postgres database of exactly 1 GiB passes **move.rules**. Vaultwarden's PVC is exactly 1Gi.
- A Garage bucket counts as small at 1 GiB used or less. The bucket quota does not count.
- A Vault token that is missing, expired or revoked makes the marker unreadable, so the gate refuses every stack and says to log in again (**gate.window-wide**). A valid token without read on `secret/maintenance` is refused with a reason that names the grant, not a window. Most stacks cannot plan without a Vault token anyway.
- The shop also deploys from its own repo. That pipeline is not gated during a window; the runbook lists it as an accepted limit.
- `maintenance-apps.yaml` cannot be parsed. `check` and `start` stop with the parse error. The gate does not read the list.
- The Workers KV namespace does not exist yet, because `cloudflared` creates it. The gate does not read KV, so the `cloudflared` apply that creates it passes. `check` reports the missing namespace as a blocker for `start`.
- The Precision is in the cluster but not Ready, as it is between windows. `check` prints a note, not a blocker.
- A new app appears in the cluster. It moves in the next window if it passes **move.rules**; nobody edits the list.
- A **Twin** is Pending at the end of `start`. Its hosts get **Saved pages**, because `island-proxy` cannot reach it. Its database copy is on the **Island**, so it starts if room frees up while the R730 is still on.
- Once the R730 is off, nothing is scheduled. A **Twin** evicted then stays down until `end`.
- The Authentik **Twin** has no worker. The Sofia worker stops with the server at `start`, so it writes nothing that `end`'s swap would lose. Its background tasks queue in its database and the Sofia worker runs them after `end`. Password-reset and invitation mail fails during a window.
- Five callers reach Authentik by its in-cluster name: notify-adapter, Cloud's oauth2-proxy and three Cloud project proxies. They lose it from the Authentik move until the R730 powers off, and from boot until `end`.

## Requirements *(mandatory)*

### Functional Requirements

- **list.excludes**: `maintenance-apps.yaml` MUST hold an exclude list, where each entry names a namespace or one Deployment and gives a reason, the shared **Absent services**, and per-namespace extra **Absent services**. It MUST NOT name the apps that move.
- **move.default**: Every Deployment in a namespace that is not a platform namespace, not a Cloud `p-*` namespace and not excluded MUST move when it passes **move.rules**, whether or not it has a public host.
- **move.rules**: A Deployment MUST stay in Sofia if it mounts NFS, a PVC over 1 GiB or a Garage bucket over 1 GiB used, uses a Postgres database over 1 GiB, uses MySQL or another database the **Island** does not run, or reads a name outside the **Island** that is not an **Absent service**. It MUST also stay when no working **Twin** can be built from it: a Secret or ConfigMap it needs is missing, a container has no memory request or limit, a Service targets a port no container declares, a database password is in plain text, or a host uses the Authentik public outpost. A Deployment that Sofia holds at 0 replicas without Sablier is switched off and MUST stay. Sharing a host with a Deployment that stays does not keep a Deployment in Sofia (**move.partial-host**).
- **move.partial-host**: When a moved Deployment shares a host with a Deployment that stays, the host MUST move, and `island-proxy` MUST answer 503 on the Ingress paths of the staying Deployment.
- **move.siblings**: A Deployment that stays MUST count as an **Absent service** for the Deployments of its own namespace.
- **move.sibling-names**: A **Twin** MUST reach a moved sibling over HTTP by that sibling's in-cluster Service name. A Deployment that calls a moved sibling over another protocol MUST stay.
- **move.hosts**: A Deployment's hosts MUST come from both Ingresses and Traefik IngressRoutes.
- **move.db-detect**: The database finder MUST recognise `postgres://`, `postgresql://` and `postgresql+<driver>://` URLs, and databases given as separate host, name and user values. A second host value with no name or user of its own, such as Authentik's `AUTHENTIK_POSTGRESQL__DIRECT__HOST`, is another endpoint of the one database its container names.
- **twin.class-from-group**: Each **Twin** MUST carry no priority class, priority value or preemption policy of its own. Kyverno gives it the class of its namespace's restart group (ADR-0066). This replaces tier.classes, removed on 2026-12-27 with the Island tiers.
- **tier.placement**: `start` MUST create every **Twin** and let the scheduler place them by PriorityClass, and MUST report each **Twin** still Pending when it finishes.
- **start.db-order**: `start` MUST copy every moved database with the Authentik server's first, then by its namespace's restart group, group 1 first and a namespace with no group last.
- **check.read-only**: `homelab maintenance check` MUST change nothing, MUST print no Secret value and no inline env value, and MUST exit non-zero on any blocker.
- **check.reports-set**: `check` MUST print the moved set with each Deployment's restart group and memory, and each staying Deployment or namespace with its reason.
- **twin.generated**: A **Twin** MUST be generated from the live Deployment with the same image, env, Secrets, ConfigMaps and init containers, and only the changes in design section 4.
- **twin.labels**: A **Twin** MUST keep the app's labels and add `island-twin: "true"`, and MUST drop Reloader and Kyverno `wait-for` annotations.
- **twin.placement**: A **Twin** MUST select `dell-worker`, tolerate its taint and tolerate `unreachable` and `not-ready` with no time limit.
- **twin.names**: A **Twin** MUST use `dnsPolicy: None` with public resolvers and `hostAliases` pointing the shared Postgres, Garage, Redis and Authentik database names, and its moved siblings' Service names, at the node IP. No env or Secret value is rewritten.
- **twin.secret-copies**: Each Secret a **Twin** uses MUST be a copy taken at `start`.
- **twin.no-loop**: A **Twin** MUST leave out the app's **Loop** (ADR-0069): the `loop` container, the `loop-install` init container and every volume only they mount. **move.rules** MUST read the Deployment without them, so a volume only the Loop mounts, such as an NFS backup target, keeps no app in Sofia. The Sofia pod stops at window start and its Loop with it.
- **twin.scan**: The generator MUST find env, `envFrom`, Secret or ConfigMap values that name `cluster.local`, `.svc`, `viktorbarzin.me` or a Sofia address. It MUST NOT count an email address or a JavaScript member expression as a name.
- **twin.netpol-island**: A generated NetworkPolicy MUST admit the node IP, the `traefik` namespace and the **Twins** of the same namespace on the app port.
- **island.services**: The **Island services** MUST be `island-postgres`, `island-garage`, `island-redis`, `island-proxy`, the Authentik server **Twin** and one `island-connector-<tunnel>` per tunnel that serves a moved host. The pods in namespace `island` set no priority class; the namespace is in restart group `1-critical`, so Kyverno gives them the critical class and no **Twin** outranks them.
- **island.redis-empty**: `island-redis` MUST start empty. No Redis data is copied in or back.
- **island.forward-auth**: `island-proxy` MUST apply Authentik forward auth to every moved host that has it in Sofia, and MUST remove client `X-Authentik-*` headers first. It MUST apply a moved host's Sofia basic auth with the same users. The bot guards, which are the AI bot block, the Turnstile gate with its shared Anubis and the x402 crawler wall, are dropped on the Island, as are rate limits and header Middlewares. A moved route behind any other Traefik guard, such as an IP allow list or another forwardAuth Middleware that is not Authentik, MUST block the window in `check`.
- **island.path-routing**: `island-proxy` MUST route a host served by several Deployments by path, as its Ingress does.
- **island.authentik-no-worker**: The **Island** MUST NOT run an Authentik worker or outpost controller. `start` MUST stop the Sofia worker before it copies Authentik's database, and `end` and `abort` MUST start it again after the server.
- **marker.set**: `start` MUST set the marker in Vault `secret/maintenance#active` and in Workers KV before it changes anything else. `end` MUST clear both last.
- **gate.window-wide**: While the Vault marker is set or unreadable, `scripts/tg` MUST refuse its state verbs on every stack, and `first-party-deploy` MUST refuse every deploy.
- **start.order**: `start` MUST run design section 5's steps in order, check each and stop on failure.
- **start.resumable**: `start`, `end` and `abort` MUST skip steps whose result is already in place.
- **end.order**: `end` MUST run design section 7's steps in order.
- **end.restore-checked**: `end` MUST restore into `<db>_restore` in one transaction, compare per-table row counts, and swap with connections blocked. Each copy and restore MUST carry what the owner's dump leaves out: the database's settings, its roles' settings in it, its ACL, its extensions and the roles that only hold grants. `check` and `start` MUST refuse a database with anything else the round trip would lose.
- **end.failure-keeps-twin**: On a failed check, `end` MUST drop the restore database, scale the **Twin** back up, keep the **Island** data and stop.
- **end.volumes-mirrored**: `end` MUST mirror PVCs back with deletion and check SQLite files with `PRAGMA integrity_check` and checksums.
- **abort.undo**: `abort` MUST undo an app's steps before its copy, and run `end` for it after.
- **purge.explicit**: **Island** data MUST stay on the Precision until the next `start` or `homelab maintenance purge`.
- **wake.plug**: `start` MUST switch on the HA London plug named in config. `end` MUST shut the Precision down, then switch it off.
- **ops.window-alert**: An alert MUST fire when a **Maintenance window** stays open for over 12 hours.

### Key Entities

- **Maintenance list**: exclude entries with reasons, shared and per-namespace **Absent services**, marker, Precision and tunnel settings.
- **Moved app**: a namespace's moved Deployments, their hosts, their namespace's restart group.
- **Twin**: the generated Deployment, its Secret copies, its PVC copies, and its NetworkPolicy.
- **Maintenance window**: marker state, start time, the moved set as `start` computed it, the step each app has reached.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.check-set**: `homelab maintenance check` against the live cluster moves at least the 36 Deployments approved on 2026-12-22, with the headless Deployments of their namespaces, and reports only the Precision as a blocker. Two of the 36 stay while they do not run in Sofia: netbox has no database on the shared Postgres, and openclaw's openlobster is held at 0 replicas without Sablier.
- **outcome.drill**: The drill in design section 9 passes before the first real window.
- **outcome.minute-down**: Each **Moved app** other than Authentik is down for at most about a minute at `start` and at `end`.
- **outcome.signin-down**: Sign-in is down only while `start` and `end` copy Authentik's database. The drill measures both copies.

## Assumptions

- The Precision has to be set up once in London (plug, power button, Ubuntu boot entry). Until then `start` refuses before it sets the marker, because the plug is not named or `dell-worker` is not in the cluster.
- The drill and the first real window wait for that visit.
- Scope is planned maintenance. An unplanned outage gets **Saved pages** and nothing more.
- Platform namespaces never move: kube-system, calico, tigera, monitoring, kyverno, cnpg, dbaas, metallb, traefik, cert-manager, vault, external-secrets, proxmox and nfs CSI, crowdsec, sealed-secrets, reloader, cloudflared, local-path, nvidia, technitium, woodpecker, redis, mysql, tetragon, trivy-system and the other cluster operators. Authentik moves as an **Island service**, not as a **Moved app**.
- The exclude list starts with the apps whose job needs Sofia (kubernetes-dashboard, k8s-portal, reverse-proxy, proxy, chrome-service, android-emulator, claude-breakglass, dashy, servarr, headscale, rybbit, beads-server, mailserver, uptime-kuma, phpipam), helpers (echo, turnstile-gate, turnstile-lab, homepage), cloud, glitchtip, wrongmove, notify, recruiter-responder, nextcloud-todos, paperless-mcp, immich-rate, url, tv, vpn-portal, claude-memory, browser-bridge and webhook-handler, and the namespaces reached only on the LAN or through a MetalLB address: anisette, tor-proxy, xray, shadowsocks, rustdesk, ecovacs-video-proxy, immich, grampsweb, and wifi's `wifi-proxy` Deployment.
- The shared **Absent services** start as mail, glitchtip, rybbit, prometheus, loki, Forgejo links and claude-agent. A Sofia service that a namespace alone needs, such as nextcloud for datenight, goes in that namespace's extra **Absent services**.
- The Precision has 48 GB of RAM. The 36 approved Deployments reserve about 24.9 GiB with Authentik.
- The Vault marker is the path `secret/maintenance` with keys `active` (`"true"` or `"false"`), `started_at` (RFC 3339) and `state` (JSON: the moved set as `start` computed it, each app's last step, recorded replicas, suspended CronJobs and Sofia connector replicas). `end` writes `active=false` and keeps the path.
- The Workers KV marker is the key `active` in the namespace titled `maintenance-marker`, which `stacks/cloudflared` creates. The value is `true` while a window is open, and the key is absent otherwise. The outage Worker of spec 004 reads the same key.
- **gate.window-wide** covers every Terraform verb that reads state: `scripts/tg` refuses `plan`, `apply`, `destroy`, `refresh`, `import` and `state`. `init`, `validate` and `fmt` pass.
- The Cloudflare account email is not in `maintenance-apps.yaml`. The CLI reads `cloudflare_email` from `config.tfvars` at run time.
- **ops.window-alert** runs on mx2's gatus, outside Sofia, because Sofia Prometheus is off during a window.
