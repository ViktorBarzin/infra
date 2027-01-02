# Maintenance window

A **Maintenance window** keeps as much of the homelab running as fits while the Sofia R730 is off. `homelab maintenance check` and `start` work out the moved set from the live cluster: every Deployment that the exclude list does not name and that passes the move rules, workers included. `start` moves each **Moved app** to the **Island** on the Dell Precision in London, as a **Twin** of its live Deployment. Kyverno gives each Twin its namespace's restart-group class (ADR-0066). `homelab maintenance end` moves the data back. Every host that stays in Sofia shows its **Saved pages** through the outage Worker. Before the first real window, `homelab maintenance drill` climbs a ladder of **Drill batches** with the R730 on (see "The Drill").

Terms in bold are in `GLOSSARY.md`, under "Sites and backups". The decisions are ADR-0053 (the Island) and ADR-0055 (the exclude list and Authentik on the Island), which amends it. ADR-0066 replaced ADR-0055's Island tiers with the restart group. The first design, with the reasons for each detail, is `docs/plans/2026-12-21-planned-maintenance-failover-design.md`; where it describes one allow list, ADR-0055 replaces it. The requirements and their IDs are in `specs/005-maintenance-window/spec.md`. The operator steps are in `docs/runbooks/maintenance-window.md`.

```
                 Cloudflare edge
                  |            |
          sof tunnel          com tunnel
                  |            |
   island-connector-sof   island-connector-com      (hostNetwork, existing tokens)
                  \            /
                   island-proxy  127.0.0.1:443       (Caddy: Host and path, forward auth, basic auth)
                  /            \
     moved host               any other host
          |                         |
   Twin, hostPort on        Sofia Traefik 10.0.20.203:443
   the node IP              (502 after power-off; the Worker serves Saved pages)
          |
   island-postgres :5432 and :6432, island-garage :3900, island-redis :6379   (node IP)
   island-proxy on <node IP>:<Service port>, so a Twin reaches a moved sibling by its Service name
```

## Where things are

| What | Where |
|---|---|
| The list | `maintenance-apps.yaml` at the repo root |
| The verbs | `cli/`, files `maintenance_*.go` and `cmd_maintenance_*.go`. `homelab maintenance check` is read; `start`, `end`, `abort`, `purge` and `drill` are write |
| The moved-set walk | `cli/maintenance_set.go`; Database groups in `cli/maintenance_dbgroup.go` |
| The Drill | `cli/maintenance_drill.go` |
| The gate | `scripts/maintenance-gate.py`, called by `scripts/tg` and by `scripts/first-party-deploy.sh` |
| Namespace `island`, restart group `1-critical` | `stacks/opportunistic-nodes/island.tf` |
| Host-namespace exclusion | `stacks/kyverno/modules/kyverno/security-policies.tf`, `deny-host-namespaces` only |
| Twin volume path | `stacks/local-path/main.tf`, `nodePathMap` entry for `dell-worker` |
| Kubelet eviction override | `playbooks/host_vars/dell-worker.yml`, `kubelet_node_overrides`, merged by `playbooks/k8s-node-tuning.yml` |
| The window alert | `stacks/backup-mx/cloud-init.yaml.tftpl`, gatus group `maintenance` |
| Workers KV namespace | `maintenance-marker`, in `stacks/cloudflared/modules/cloudflared/maintenance_kv.tf` |
| Window record | Vault `secret/maintenance` |
| Drill results | Vault `secret/maintenance-drills`, one key per batch |
| The cut | nftables table `inet island-cut` on the Precision, only during `drill outage` |

## The list

`maintenance-apps.yaml` names what stays, never what moves (**list.excludes**). It has five sections.

| Section | Holds |
|---|---|
| `marker` | `vault_path` (`secret/maintenance`), `kv_namespace_title` (`maintenance-marker`), `kv_key` (`active`), `cloudflare_account_id` |
| `precision` | `node` (`dell-worker`), `node_ip`, `ssh`, `ha_url`, `ha_instance`, `plug_entity`, `resolvers`, `sofia_traefik`, `unlisted_probe` (a URL on a host that stays in Sofia), `sofia_networks` (the CIDRs the **Outage simulation** cuts off) |
| `tunnels` | per tunnel: the Sofia cloudflared `namespace`, `deployment`, token `secret` and `key`, the island connector's `metrics_port`, and the `domains` it serves. A host belongs to a tunnel when it is one of the domains or under one |
| `exclude` | entries `{namespace, deployment?, reason}`. Without `deployment` the whole namespace stays. Platform namespaces are entries with reason `platform` |
| `absent` | the **Absent services**. `shared` applies to every app, `namespaces.<ns>` to one namespace. A name is a host, a `<service>.<namespace>` name, `ns:<namespace>` for every Service of a namespace, or an IP address |

The Cloudflare account email is not in the list. The CLI reads `cloudflare_email` from `config.tfvars` at run time. Only the CLI reads the list; the gate does not. Run `homelab maintenance check` to see what moves today. On 2026-12-22, 36 Deployments with public hosts were approved to move, with the headless Deployments of their namespaces (ADR-0055).

The `authentik` namespace is excluded. Its server Deployment, `goauthentik-server`, moves anyway, as an **Island service**, first in start order. pgbouncer and the outposts stay. The worker does not move either: `start` stops it in Sofia with the server, and `end` starts it again after the server (**island.authentik-no-worker**).

### The move rules

The walk reads the cluster once: one cluster-wide list each of Deployments, Services, Ingresses, IngressRoutes, Middlewares, PVCs, Secrets, ConfigMaps, ExternalSecrets, CronJobs and namespaces, plus the Precision node. Database sizes come from one Prometheus query, `cnpg_pg_database_size_bytes{cnpg_role="primary"}`. Everything else happens in memory.

A Deployment stays in Sofia, with the reason in `check`'s report, when:

- its namespace is excluded, is a Cloud `p-*` namespace, or the Deployment is excluded by name;
- it is the Sofia connector of a tunnel; `island-connector-<tunnel>` replaces it;
- Sofia holds it at 0 replicas without `sablier.enable=true`, so it is switched off. One that Sablier parks at 0 still moves;
- a Secret or ConfigMap it needs does not exist;
- a host of it uses the Authentik public outpost;
- a volume is NFS, hostPath, iSCSI or another type the Island cannot copy, or a PVC is on an NFS StorageClass or requests more than 1Gi. Exactly 1Gi passes; Vaultwarden's PVC is 1Gi. Volumes only the Loop mounts do not count (**twin.no-loop**), so Vaultwarden's NFS backup volume keeps it movable;
- a container has neither a memory request nor a limit, or a Service targets a port that no container declares;
- a container asks for a GPU or another device resource (a resource name with a domain, such as `nvidia.com/gpu`). The Precision offers none, and GPU work stays in Sofia;
- it uses a Postgres database over 1 GiB, a database that does not exist, or MySQL. If the Prometheus query fails, every Deployment with a database stays;
- a Garage bucket it can write has more than 1 GiB used;
- a value it reads names something outside the **Island** that is not an **Absent service** (see "The scan"). A same-namespace Deployment that stays counts as an Absent service (**move.siblings**), so a namespace can move in part;
- it calls a moved sibling's Service on a port that is not HTTP (**move.sibling-names**).

The relational rules repeat until nothing changes, because a Deployment that stays can make a caller stay.

Hosts come from Ingress rules and from the `Host(...)` matches of Traefik IngressRoutes (**move.hosts**). A host outside every tunnel's domains is noted, and the Island does not serve it. When a moved Deployment shares a host with one that stays, the host still moves, and `island-proxy` answers 503 on the staying Deployment's paths (**move.partial-host**). stremio.viktorbarzin.me is one: the player, which asks for a GPU, stays, so `/` answers 503, and stremio-setup serves `/setup` from its Twin.

### Priority and start order

Neither a Twin nor an Island pod sets a priority class. Kyverno fills each pod's class from its namespace's restart group (ADR-0066), and the CLI clears any class the live Deployment names (**twin.class-from-group**). A Twin runs in its source namespace, so it gets the class its app has in Sofia. Namespace `island` is in group `1-critical`, so the Island pods get the critical class. A Twin of a group 1 app has equal priority and cannot preempt them.

`start` creates every Twin and lets the scheduler place them; a higher group evicts a lower one when the Precision is full (**tier.placement**). Once the R730 is off nothing is scheduled again, so placement is final at `start`. The apps run with the Authentik server first, then by restart group, group 1 first and a namespace with no group last, then by namespace and Deployment (**start.db-order**).

## The Twin

The CLI builds the Twin from the live Deployment with the `k8s.io/api` types. `kubectl` is the transport; the CLI does not use client-go. The Twin keeps the image, env, Secrets, ConfigMaps and init containers. It changes these, the same for every app:

| Change | Detail |
|---|---|
| Name and labels | `<name>-twin`. The app's labels stay, so the app's Service selects the Twin. The selector and labels add `island-twin: "true"`. `sablier.*` labels are dropped |
| Dropped annotations | every `reloader.stakater.com/` key, `dependency.kyverno.io/wait-for`, `deployment.kubernetes.io/revision`, `kubernetes.io/change-cause`. Server fields go too |
| Placement | `nodeSelector` `kubernetes.io/hostname=dell-worker`. Tolerates the node's taints, `unreachable` and `not-ready` with no time limit. Affinity and spread constraints are removed |
| Shape | 1 replica, strategy Recreate, no priority class of its own. Memory requests equal limits on every container |
| Names | `dnsPolicy: None` with the public resolvers and `ndots: 1`. `hostAliases` point the Island names and the moved siblings' Service names at the node IP |
| Ports | each Service target port gets a hostPort, from 18100 up, apps in name order, then by target port. The ports are kept in the window record |
| Loop | the `loop` container, the `loop-install` init container and the volumes only they mount are left out (**twin.no-loop**, ADR-0069). The Sofia pod stops at window start, so its Loop stops with it and starts again at `end`, like a suspended CronJob |
| Volumes | each PVC is a `local-path` copy |
| Secrets | each Secret reference becomes `<name>-twin`, a copy taken at `start`. ConfigMaps stay the originals |
| NetworkPolicy | admits the node IP, namespace `traefik` and the Twins of the same namespace on each hostPort's container port, for pods with `island-twin: "true"` |

The Island names are the three forms (`<svc>.<ns>`, `.svc`, `.svc.cluster.local`) of `pg-cluster-rw.dbaas`, `postgresql.dbaas`, `pgbouncer.authentik`, `garage.garage` and every Service in namespace `redis`. A sibling name is the bare name and the three forms of each Service in the namespace that selects a moved Deployment.

### The scan

The generator reads env literals, `envFrom` sources and the values of referenced Secrets and ConfigMaps (**twin.scan**). It flags a name or address that would stop working once the R730 is off:

1. a name ending in `.cluster.local` or `.svc`, or containing `.svc.`;
2. a two-label name `<x>.<ns>` where `<x>` is a Service in namespace `<ns>`;
3. `viktorbarzin.me` or a name under it;
4. a name under `viktorbarzin.lan`;
5. a host that an Ingress or IngressRoute of the cluster serves;
6. an address in `10.0.0.0/8`, `192.168.1.0/24`, `2001:470:5a7f::/48` or `fd62:f088:7d06::/48`. London's `192.168.8.0/24` passes;
7. for env literals and ConfigMap values only, a name under a public suffix that the public resolvers resolve into those ranges.

The Island names and the app's **Absent services** pass. A value that is one email address is skipped, and so is the domain of `user@host` or `Name <user@host>`. A dotted word followed by `(`, such as `self.send(`, is a JavaScript call, not a name. Secret values are never sent to DNS, so no fragment of a secret reaches a public resolver.

### Data the Twin finds

- **Databases** (**move.db-detect**). A `postgres://`, `postgresql://` or `postgresql+<driver>://` URL whose host is an Island Postgres name gives the owner role and the database. So does a `<P>HOST` value that names the shared Postgres, read with the values of the same prefix: `<P>NAME`, `<P>DATABASE`, `<P>DB` or `<P>DBNAME`, `<P>USER` or `<P>USERNAME`, and `<P>PASSWORD` or `<P>PASS`. `AUTHENTIK_POSTGRESQL__*` and `DATABASE_HOST` are such groups. The role password comes from the URL, then the same-prefix password value, then `<P>PASSWORD_FILE` through its volume, and last from the role's vault-database Secret (its one key, or the key `password`). A password in plain text, and any name of `mysql.dbaas`, keep the Deployment in Sofia.
- **Buckets.** A Secret value shaped like a Garage key ID, with its secret as the one other Garage-shaped value in the same Secret, is looked up with `garage key info`. The buckets where the key can write are the app's buckets. The Island imports the same key, so the Twin's Secret copy works unchanged.

### Database groups and Stopped writers

Several Deployments can use one database: chess-coach, chess-coach-engine and chess-coach-jobs all use `chess_coach`. If only one of them stopped before the copy, the others would keep writing and the copy would miss their writes. So the walk forms **Database groups** once it has settled (**db.group**):

1. It runs the database finder on every Deployment, the ones that stay included, excluded namespaces too.
2. Every Deployment that uses a database a moved Deployment uses joins that database's group. Groups that share a Deployment merge. The match is by database name, so a group can span namespaces.
3. A member that stays is a **Stopped writer** (**move.stopped-writer**): it stays in Sofia, but it is stopped for the window. basket-worker (database `basket`), wealth-worker (`wealth`) and the Authentik worker (`authentik`) are Stopped writers.
4. The group's owner is its first Moved app in start order.

```
 start (owner first)                          end (reverse order: members first)
 owner scale-down: Stopped writers and        member twin-down
   members to 0, then the owner               owner twin-down
 owner copy-db: each database once            owner restore-db: each database, once every Twin is down
 member copy-db: finds them copied            member cleanup-app: its Sofia Deployment stays at 0
                                              owner cleanup-app: owner, members and Stopped writers back
```
The owner's `sablier-off`, `suspend-cronjobs` and `scale-down` act for every member. `scale-down` records each Deployment's replicas once, in the window record, then stops the others before the owner. At `end`, members come before the owner, so the owner's `restore-db` runs after every member's `twin-down`. A member's `cleanup-app` leaves its Sofia Deployment at 0, and the owner's `cleanup-app` starts them all after the swap. An `abort` of an owner before `copy-db` starts the whole group again.

A Deployment that stays, in a namespace with a moved database, whose databases the finder cannot read, is a window blocker: it might write a moved database from Sofia. `suspend-cronjobs` covers the CronJobs that mount a member's PVC. An unsuspended CronJob that writes a moved database, without mounting a member's PVC, is a window blocker instead: the Deployments of the group are the only writers the window stops.

## The verbs

| Verb | Steps, in order |
|---|---|
| `check` | reads only. Prints the moved set with restart groups and memory, each Twin with its inline env values printed as `(not printed)`, and each Deployment or namespace that stays with its reason. A moved app that shares a host with a Deployment that stays gets a note naming the paths `island-proxy` closes. Lists window blockers and exits non-zero on any. A Precision that is not Ready, or an open window, is a note, not a blocker |
| `start` | on a new window, the quiet gate, a preflight with `check`'s blockers and a database round-trip check; `marker`, `wake`, `tether-pause`, `island-base`, `island-services`; per app, in start order, `secret-copies`, `suspend-cronjobs`, `sablier-off`, `scale-down`, `copy-db`, `copy-pvc`, `copy-buckets`, `twin`; then `placement`, `island-edge`, `local-gate`, `sofia-connectors-off`, `public-gate` |
| `end` | `connectors-back`; per app, in reverse start order, `twin-down`, `restore-db`, `restore-pvc`, `restore-buckets`, `cleanup-app`; then `island-down`, `marker-clear`, `tether-resume`, `precision-off` |
| `abort` | `connectors-back`; in reverse start order, `undo-app` for an app that has not finished `copy-db` and `end`'s app steps for the rest; then `end`'s window-wide steps |
| `purge` | refuses while a window is open; drops every `<db>_prewindow_*` database in Sofia and deletes `/var/lib/state/island` over SSH |
| `drill trial\|app <ns>...\|nice-to-have\|outage` | opens one **Drill batch**; see "The Drill" |

The write verbs hold the presence claim `infra:maintenance-window`. `end`, `abort` and a resumed `start` use the moved set and list saved in the window record, not the file. `end` restores each database with `pg_restore -j 4` from a dump file into `<db>_restore`, with no transaction around the whole restore (**end.restore-parallel**): nothing else uses that database, and a failed restore or compare drops it. One transaction took 5 min 44 s for Authentik in the first Drill. The frame of settings, ACL, extensions and grant-only roles goes in first, as at `copy-db` (**db.round-trip**). The runbook explains each step and its failures.

Authentik is first in start order, so its database copies first, and sign-in is down only while that copy runs. `end` brings it back last, so sign-in stays on its Twin while the other apps restore.

## The Island

All Island pods are bare Pods in namespace `island` on `dell-worker`, with host networking. They set no priority class; Kyverno gives them the critical class of namespace `island`. A controller could not replace a pod without the API; the kubelet still restarts their containers. `start` creates them and `end` deletes them. Terraform owns only the namespace (**island.services**).

| Part | What it is |
|---|---|
| `island-postgres` | The live CNPG image, without the operator. Runs `initdb` on first start. Listens on the node IP and loopback, port 5432. Data under `/var/lib/state/island/postgres`. `pg_hba` allows TCP logins with scram only from the cluster's Calico IPv4 pod pools and loopback; the CLI uses the local socket. A second container forwards node IP port 6432 to 5432, so `pgbouncer.authentik:6432` works with no value rewritten |
| `island-garage` | The live Garage image, standalone. Port 3900, data under `/var/lib/state/island/garage` |
| `island-redis` | The live Redis image on the node IP, port 6379. It starts empty, with no persistence, and no data is copied either way (**island.redis-empty**). It loads Sofia's ACL users, so an app that logs in as its own user still can |
| `island-proxy` | Caddy, digest-pinned, bound to `127.0.0.1:443` with `tls internal` for `traefik.traefik.svc.cluster.local`. Moved hosts go to their Twins' hostPorts. Other hosts go to Sofia Traefik with a 3 s dial timeout. Answers `/.well-known/maintenance-window` on every moved host with 200 and `maintenance window open since <time>`. It also listens on the node IP on each moved Service port over plain HTTP and routes by Host to the hostPort, so a Twin reaches a moved sibling by its Service name. Those listeners remove client `X-Authentik-*` headers and answer 403 to any caller outside the Calico IPv4 pod pools and the node IP, so a LAN client cannot reach a forward-auth Twin past its guard. They admit the whole pool, not the node's blocks, because Calico gives the Precision another block once about 60 pods run there; during a window the only other pods are London's. `start` stops at `island-services` when there is no enabled IPv4 pod pool |
| Authentik server Twin | `goauthentik-server`, 1 replica, in namespace `authentik`, first in start order. It serves `authentik.viktorbarzin.me` and the embedded outpost. There is no worker and no outpost controller on the Island. The Sofia worker is a Stopped writer of database `authentik`, at 0 for the window (**island.authentik-no-worker**) |
| `island-connector-<tunnel>` | The live cloudflared image with the existing tunnel token, one per tunnel that serves a moved host. `hostAliases` maps `traefik.traefik.svc.cluster.local` to `127.0.0.1` |

The images are copied from the live CNPG Cluster `pg-cluster-v18`, `garage/garage`, the pod behind `redis/redis-master` and `cloudflared/cloudflared`, so they never drift from Sofia. The Caddyfile, `garage.toml` and `pg_hba.conf` are text templates in `.go` files. The devvm rebuild hash covers only `*.go`, `*.js`, `go.mod`, `go.sum` and `ios_assets`.

### What island-proxy does per host

| Sofia route | On the Island |
|---|---|
| anonymous | proxied to the Twin |
| Authentik forward auth | the client's `X-Authentik-*` headers are removed, `/outpost.goauthentik.io/*` goes to the Authentik Twin, then `forward_auth` with `uri /outpost.goauthentik.io/auth/caddy` and the documented `copy_headers` (**island.forward-auth**) |
| basic auth | `basic_auth` with the users of the Middleware's Secret. Caddy checks only bcrypt, so `start` stops at `island-services` on another hash |
| several Deployments on one host | one `handle` per Ingress path, longest first (**island.path-routing**). An IngressRoute `Path(...)` is an exact match |
| a staying Deployment's path on a moved host | `respond 503`, ahead of the moved paths that would catch it (**move.partial-host**) |
| IP allow list, alone or beside forward auth or basic auth | a window blocker: `check` reports it and `start` refuses. `island-proxy` reproduces no allow list |
| the bot guards: AI bot block, Turnstile gate and its Anubis, x402 | dropped. The site is served without them for the window |
| any other forwardAuth Middleware | a window blocker, named by its Middleware |
| rate limits, headers, CrowdSec | dropped. The runbook lists them |

The Island uses the existing `sof` and `com` tunnels. It needs no new tunnel and no DNS change. Cloudflare sends each request to the closest connector, so `start` scales the Sofia connectors to 0 before the R730 goes off.

### The Precision

- Off by default. The HA London plug named in `precision.plug_entity` wakes it through BIOS WakeOnAc. `end` shuts it down over SSH, then switches the plug off, unless a T3 turn runs on it: the Precision is also a T3 Linked environment (ADR-0071, `docs/architecture/t3-precision.md`), and `homelab precision on|off` switch it outside windows.
- 48 GB of RAM. The 36 approved Deployments reserve about 24.9 GiB with Authentik. `check` prints the moved set's total.
- `start` stops the Tether, so the State volume stays open while Tang in Sofia is off. `end` starts it again.
- Twin volume copies live under `/var/lib/state/local-path`, on the State volume.
- The kubelet's `evictionHard` on `dell-worker` is near zero, so node-pressure eviction does not remove a Twin. `docs/runbooks/physical-node.md` has the values.
- Node commands go over `ssh -o BatchMode=yes wizard@192.168.8.20 sudo -n`, the documented access path. A privileged pod would need a Kyverno exception.

## The marker and the gates

The marker is in two stores, so a gate can read it whichever half of the homelab is up.

| Store | Set | Clear |
|---|---|---|
| Vault `secret/maintenance` | `active=true`, `started_at`, `state` | `end` writes `active=false`. It does not delete the path |
| Workers KV, namespace `maintenance-marker`, key `active` | value `true` | the key is deleted |

`state` is JSON: the list as `start` read it, the moved set with hostPorts and Database groups, the Twins left Pending, each app's last step, the recorded replicas, the Deployments an owner stopped for its group with their replicas, the suspended CronJobs, the Sofia connector replicas and, during a Drill, `drill: {batch, namespaces}`. A stopped Deployment or CronJob is keyed `<ns>/<name>`; a bare name means the app's own namespace, so a record written before Database groups still reads. `end` and `abort` use that copy, not the file. A Drill batch other than `outage` sets only the Vault marker.

`scripts/maintenance-gate.py` is standard-library Python. While a window may be open it refuses every stack and every deploy (**gate.window-wide**). It reads no list.

During a Drill batch it reads `state.drill` from the window record (**gate.drill-scoped**). During `trial` it passes every stack and every deploy, whatever the namespaces hold: a Twin trial changes nothing in Sofia. During `app` and `nice-to-have` it refuses only what touches a moved namespace: a stack whose `.tf` or `.hcl` files hold the namespace as a quoted string, and a deploy into it. Matching the files rather than the stack name covers a namespace created by a stack of another name, such as `website` in `stacks/blog`; a stack that only mentions the name is refused too. During `outage`, or with no `drill` key, it is window-wide. A record it cannot parse while the marker is set refuses everything.

- `scripts/tg` calls it as `stack <name>` for `plan`, `apply`, `destroy`, `refresh`, `import` and `state`, on every stack. `init`, `validate` and `fmt` pass. This covers the `default.yml` apply, drift detection and every local run.
- `scripts/first-party-deploy.sh` calls it as `deploy <ns>/<deploy>...` before any `kubectl` call. The Woodpecker pipeline `.woodpecker/first-party-deploy.yml` has one `deploy` step in `infra-ci`. It always logs in to Vault, so a sealed Vault blocks every first-party deploy.
- It reads only the Vault marker and makes no Cloudflare call. It exits 3 when the marker is set or cannot be read. Vault runs on the R730, so while the R730 is off the read fails and the gate stays shut. `start` sets Vault first and `end` clears it last. The KV marker is for the outage Worker.
- A missing, expired or revoked token refuses with `run vault login -method=oidc` in the reason. A valid token without read on `secret/maintenance` refuses with `permission denied`, and the reason says this tells nothing about a window. The gate tells the two apart with `vault token lookup`. `ha-fleet-ops` (and so emo's policy) has read on `secret/maintenance` for this. `scripts/tg` then prints `was refused by the maintenance gate; its reason is above`.
- Vault `active` set to `"true"` is open; `"false"`, no key or no secret is closed. Any other value is unreadable.
- `stacks/cloudflared` also writes the KV namespace ID to Vault `secret/generated/cloudflared/maintenance-kv`. The CLI does not use it; it finds the namespace by title.

The shop also deploys from its own repo, `viktor/tatkovagradina`, and other apps deploy from their own repos too. Those pipelines are not gated. The runbook lists this as an accepted limit.

The outage Worker reads the same KV key through its `MAINTENANCE` binding. With no Saved page, it turns a cluster 502-504 (one that carries Traefik's `X-Homelab-Origin` header, in practice a 503) into the site's outage page only while the key is set. Outside a window that answer passes through. A 502-504 without the header gets the outage page at any time (`serve.edge-5xx-unreachable`). That rule is `serve.5xx-passthrough` in `specs/004-saved-pages/spec.md`.

## The alert

Sofia Prometheus is off during a window, so `ops.window-alert` runs on mx2's gatus, outside Sofia. The endpoint in group `maintenance` probes `https://test-failover.viktorbarzin.me/.well-known/maintenance-window` every 15 minutes. The outage Worker answers that path from the marker in Workers KV: 404 when no window is open, 200 while one is, 503 when KV cannot be read. Only 404 is healthy. With a failure threshold of 48, Slack gets an alert after 12 h. The probe reads the marker, so a `start` that stopped early is seen too. No secret and no Prometheus is needed.

## The Drill

A **Drill** runs the window with the R730 on, in **Drill batches**, to find faults a few apps at a time. The first Drill, on 2027-01-01, ran `start` for the whole moved set and stopped at chess-coach's `copy-db`. Database groups and Stopped writers came from it, and so did the ladder: small batches, and no change a user of a **Protected app** can see. A Protected app is a namespace in restart group `1-critical` or `2-user-facing`.

```
 drill trial ----> drill app <ns>... ----> drill nice-to-have ----> drill outage
 Twin trials        named namespaces        group 3 namespaces        full start + the cut
 Vault marker       Vault marker            Vault marker              Vault and KV marker
 closes itself      closed by end           closed by end             closes itself
 each rung runs only after the last run of the rung before it passed (drill.ladder)
```

`homelab maintenance drill` is in `cli/maintenance_drill.go` (**drill.verb**). `abort` closes any batch.

### Drill state in Vault

The window record gains `drill: {batch, namespaces}`. `batch` is `trial`, `app`, `nice-to-have` or `outage`; `namespaces` are the namespaces the batch moves. Only `outage` sets the Workers KV marker, so in every other batch the outage Worker and the mx2 alert behave as outside a window (**drill.no-edge**).

Each batch writes its result to Vault `secret/maintenance-drills`, one key per batch: the time, `pass` or `fail`, the failed probes and, for `trial`, the apps it did not try (`skipped`: those that sat it out and those whose trial Twin stayed Pending). The batch's last line names the skipped apps too. The record is written before the closing note is cleared, so when the Vault write fails, the next `end` or `abort` finishes from the note and writes it again. `drill` reads the key of the rung below before it changes anything, and refuses unless it is a pass.

### Batches

| Batch | Steps |
|---|---|
| `trial` | `marker` (Vault only), `wake`, `tether-pause`, `island-base`, `island-services`; per app `trial-copy` and `trial-twin`; `local-gate`; `trial-teardown`; `island-down`, `marker-clear`, `tether-resume`, `precision-off` |
| `app <ns>...`, `nice-to-have` | `start`'s window and app steps for the batch's namespaces, then `placement` and `local-gate`. No `island-edge`, `sofia-connectors-off` or `public-gate`: Sofia Traefik reaches each Twin through its Service, as during any `start`. `end` closes the batch |
| `outage` | the quiet gate, the full `start`, the cut, probes while it holds, then `end` once the cut is gone |

`drill app` refuses a Protected app by name before any change, and `nice-to-have` moves only namespaces in group `3-nice-to-have` (**drill.protected**). A Database group never pulls a Protected app into a batch: `drill app` refuses such a namespace, and `nice-to-have` leaves its apps out and names them.

### The Twin trial

A **Twin trial** checks that a Twin starts and answers, with Sofia untouched (**drill.trial**). `trial-copy` copies the app's database, volumes and buckets while the Sofia app runs and writes; the copy is thrown away, so a torn copy only weakens the trial. Nothing in Sofia is scaled, suspended, relabelled or restored.

| Part | Trial Twin | Twin of a window |
|---|---|---|
| Labels | `island-trial: <app>` in place of the app's labels, so no Sofia Service selects it | the app's labels plus `island-twin: "true"`, so the app's Service selects it |
| NetworkPolicy | ingress only from the node IP; egress only to the node IP and to DNS on the public resolvers | Ingress only: the node IP, namespace `traefik` and the Twins of the namespace |
| Reached by | `island-proxy`, by hostPort | `island-proxy` by hostPort, and Sofia Traefik through the Service |
| Requests | its limits, but cpu 10m and memory 32Mi, or less when the container asks for less, and `0` ephemeral storage when it has a limit | memory request pinned to the limit |

Because a trial Twin reaches nothing outside the Island, an app that calls an outside API as it starts can fail its trial and still work in a window.

A trial Twin runs in the app's namespace beside the running Sofia app, so its requests count against Kyverno's per-namespace ResourceQuota `tier-quota` (requests.cpu, requests.memory, limits.memory, pods). A window scales the Sofia app to 0 first; a trial does not. So a trial Twin, and each copy helper of a trial (database copy job, volume sender and receiver, rclone), keeps its limits and requests as little as the namespace LimitRange `tier-defaults` allows, which sets no minimum. The trial then does not exhaust requests.cpu or requests.memory, so the quota does not refuse the trial Twin, or a replacement Sofia pod, on those. The trial Twin's limits still count in full against limits.memory and pods. So before the trials the CLI keeps room in each quota for one more pod of the namespace's largest Sofia Deployment, a Sablier-parked one at 0 included, since a visit wakes it, and for the trial's copy helpers. An app whose trial Twin does not fit in what is left sits the trial out, and its skip line names the quota key. The quota then never refuses a Sofia pod because of the trial. The trial checks that the app starts and answers with its data; whether the moved set fits the Precision is `check`'s memory sum.

### Probes

Each batch judges itself by the status class of `/` (2xx to 5xx), fetched over public HTTPS from the devvm (**drill.pass**): every moved host before the batch opens, which is the baseline; each app's hosts after its `twin` step, every 5 s until the class matches the baseline, for 60 s at most; every Protected app host every 30 s while a `drill` verb or `end` runs; every moved host and every Protected app host after `end`. Nothing probes between the return of `drill app` or `drill nice-to-have` and the start of `end`. A batch passes when its steps and `end` exit 0 and no probe drifts. In `outage`, a host served from the Island or by a **Saved page** is not drift. The HTTP client and the clock are injected, so the tests run with neither.

### Degraded hosts

Some Moved apps work only in part without a Sofia service that Viktor accepted they lose, and the list names that service under `absent.namespaces.<ns>`. cinemeta-proxy's nginx resolves names through kube-dns at `10.96.0.10`, which forwards to CoreDNS in Sofia, so on the Island it answers 502. A host whose serving Moved apps all read such a namespace Absent service may answer 5xx at `local-gate`, `public-gate`, the switch probe and `outage-hold` (**gate.absent-degraded**). The CLI prints `<host>/ answered <code>: degraded: needs <names>`, and a Drill batch records `<host>: needs <names>` in its `degraded` list, beside `skipped`, instead of a failure. A shared Absent service does not count, because every app loses it. No answer, or a 5xx from any other host, still fails. The probe after `end` stays strict, because Sofia runs the service again. Trial Twins get no outside egress to hide this.

### The cut

`drill outage` simulates the R730 going away while it is still on (**drill.outage**). After `start`, the CLI creates an nftables table `inet island-cut` on the Precision. It accepts loopback, keeps the Precision's own Calico blocks and its IPv6 node network `2001:470:5a7f:8::/64`, and drops traffic to every range in `precision.sofia_networks`. The keep rules come first because Sofia's IPv6 ranges contain the Precision's node address and its IPv6 Calico block.

The Calico blocks come from `blockaffinities.crd.projectcalico.org` for `dell-worker` with state `confirmed`, read just before the cut. A block holds 64 addresses, and the Twins can fill one, so Calico may claim a second block during `start`. The node's `spec.podCIDRs` is kube-controller-manager's allocation, which Calico IPAM does not use.

A `systemd-run --on-active=30min` timer on the Precision deletes the table, so the cut ends even if the CLI dies. While it holds, the devvm and the kube API are on the far side of it: SSH to the Precision fails and `dell-worker` is NotReady. The CLI probes only over public HTTPS and calls nothing on the Precision until SSH works again and `nft list table inet island-cut` fails; then it runs `end`. A reboot during the cut would leave the State volume locked, because Tang is in Sofia.

### The quiet gate

`start` and `drill outage` refuse while another user of the devvm is active (**start.quiet-gate**). The users are those in `/etc/ttyd-user-map`, minus the operator. For each, the CLI runs as that user with `sudo -n -u`: a `find -mmin -30` for session files under `~/.claude/projects` and `~/.pi/agent/sessions` (depth 2) and `~/.codex/sessions` (depth 4), no deeper, because the devvm scan guard forbids a full walk of `~/.claude/projects`, then, for each file found, the newest `"timestamp"` read from its end with `tac`; and `tmux list-sessions` with `session_activity`. A message or tmux activity in the last 30 minutes makes the user active, so a running agent counts. A file's mtime alone does not: an open but idle Claude session appends lines without a timestamp (title, mode, permission mode) about hourly, and on 2027-01-02 that kept the gate of the overnight drill trial reading emo as active from 03:00 to 05:00 UTC while nobody worked. The refusal names the users; `--despite-users` overrides it. A missing map or a failed read refuses, because the CLI cannot tell who is online.

## State and resumability

Every step of `start`, `end` and `abort` has three parts: a read of live state that says whether its result is already there, the change, and a check of the change. A step already done is skipped. After each step the window record in Vault is updated. A failed step stops the run and names the step and the app.

- A stamp file `/var/lib/state/island/WINDOW` holds `started_at` in RFC 3339. `island-base` wipes the Island data only when the stamp is from another window, so a re-run of `start` never wipes live Island data.
- `placement` waits up to 5 minutes for every Twin to be Available or Pending. A Pending Twin is not a failure: `start` prints it and saves it in the window record, and the gates skip its hosts. The gates also skip a host whose `/` belongs to a Deployment that stays, where `island-proxy` answers 503.
- Twin volume copies are `local-path`, reclaim Delete. `end` deletes them only after the copy back passes its checks.
- `marker-clear` writes a closing note (Vault key `closing` at the marker's path) before it clears the marker. A later `end` or `abort` that finds the note and no marker runs only `tether-resume` and `precision-off`, then clears the note. The gate reads only the marker, so the note holds no stack.
- The swap keeps the old Sofia database as `<db>_prewindow_<YYYYMMDD>t<HHMMSS>`. Island Postgres and Garage data stay until the next `start` or `purge`.
- Copies run in the app's namespace, so the existing Garage and app NetworkPolicies admit them. For a volume, the CLI empties the receiver pod's volume, streams `tar` from the sender pod through `kubectl exec`, and compares the sha256 lists of both sides. On the way back it also runs `PRAGMA integrity_check` on each SQLite file. Emptying the receiver first makes the copy a mirror with deletion.

### Writes outside Terraform

The verbs create transient objects with `kubectl apply --server-side --field-manager=homelab-maintenance`, and use `kubectl scale`, `kubectl patch --type=merge` and `kubectl delete`. ADR-0053 approved this exception to the Terraform-only rule. It covers only the objects a window creates, scales or suspends, and `end` returns each one to its declared state. Every Stopped writer is one, the Authentik worker among them: `start` scales it to 0 and `end` scales it back. A Twin trial and its NetworkPolicy are such objects too. The cut is not a cluster object: it is an nftables table on the Precision that its own timer deletes after 30 minutes. That includes the `sablier.enable` label, which `start` sets to `false` on a Sofia Deployment so Sablier does not wake it while its Twin holds the data. Every object `start` creates carries `app.kubernetes.io/managed-by=homelab-maintenance` and `maintenance.viktorbarzin.me/app=<ns>.<deploy>`.

## Outside calls

Each outside call gets one attempt. A 401, 403 or 429 from Cloudflare stops the run with no retry (constitution V).

| Service | Calls |
|---|---|
| Cloudflare API | The first marker read of a run makes 2 calls: list the KV namespaces to find `maintenance-marker`, then read the key. The CLI keeps the namespace ID for the run, so each later read is 1 call. The gate makes none. `start` writes the key once and `end` deletes it once. Auth is the global key in `secret/platform#cloudflare_api_key`, the one the Cloudflare provider uses |
| HA London | `check` and the `start` preflight read the plug state once. `wake` makes 1 call to switch it on, then waits on the node, not on HA. `precision-off` makes 1 call to switch it off, then reads the state until it is off, for up to 60 s, because HA reports the new state a few seconds late (**wake.plug**) |
| Prometheus | `check` and the `start` preflight make 1 query for database sizes, through `prometheus-query.viktorbarzin.lan` |
| Public DNS | the scan resolves env literals and ConfigMap values through `precision.resolvers`, once per name per run. Never Secret values |
| Public HTTP | `public-gate`: one request per moved host that the gates do not skip, Authentik's health path, and `precision.unlisted_probe`, resolved through the public resolvers to reach Cloudflare's edge. A Drill batch's probes: one request per moved host before it opens and after `end`, up to 12 per app after its switch, and one per Protected app host every 30 s while a `drill` verb or `end` runs |

## Accepted limits

The design and ADR-0055 list them. The ones an operator meets are in the runbook, "During the window".
