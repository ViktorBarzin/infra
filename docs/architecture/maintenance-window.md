# Maintenance window

A **Maintenance window** keeps a short list of public apps running read-write while the Sofia R730 is off. `homelab maintenance start` moves each **Listed app** to the **Island** on the Dell Precision in London, as a **Twin** of its live Deployment. `homelab maintenance end` moves the data back. Every other site shows its **Saved pages** through the outage Worker.

Terms in bold are in `GLOSSARY.md`, under "Sites and backups". The decision is ADR-0053. The approved design, with the reasons for each detail, is `docs/plans/2026-12-21-planned-maintenance-failover-design.md`. The requirements and their IDs are in `specs/005-maintenance-window/spec.md`. The operator steps are in `docs/runbooks/maintenance-window.md`.

```
                 Cloudflare edge
                  |            |
          sof tunnel          com tunnel
                  |            |
   island-connector-sof   island-connector-com      (hostNetwork, existing tokens)
                  \            /
                   island-proxy  127.0.0.1:443       (Caddy, routes by Host)
                  /            \
     listed host               any other host
          |                         |
   Twin, hostPort on        Sofia Traefik 10.0.20.203:443
   the node IP              (502 after power-off; the Worker serves Saved pages)
          |
   island-postgres :5432, island-garage :3900        (hostNetwork, node IP)
```

## Where things are

| What | Where |
|---|---|
| The list | `maintenance-apps.yaml` at the repo root |
| The verbs | `cli/`, files `maintenance_*.go` and `cmd_maintenance_*.go`. `homelab maintenance check` is read; `start`, `end`, `abort` and `purge` are write |
| The gate | `scripts/maintenance-gate.py`, called by `scripts/tg` and by `.woodpecker/first-party-deploy.yml` |
| Namespace `island`, PriorityClass `maintenance-island` | `stacks/opportunistic-nodes/island.tf` |
| Host-namespace exclusion | `stacks/kyverno/modules/kyverno/security-policies.tf`, `deny-host-namespaces` only |
| Twin volume path | `stacks/local-path/main.tf`, `nodePathMap` entry for `dell-worker` |
| Kubelet eviction override | `playbooks/host_vars/dell-worker.yml`, `kubelet_node_overrides`, merged by `playbooks/k8s-node-tuning.yml` |
| The window alert | `stacks/backup-mx/cloud-init.yaml.tftpl`, gatus group `maintenance` |
| Workers KV namespace | `maintenance-marker`, in `stacks/cloudflared/modules/cloudflared/maintenance_kv.tf` |
| Window record | Vault `secret/maintenance` |

## The list

`maintenance-apps.yaml` has four sections.

| Section | Holds |
|---|---|
| `marker` | `vault_path` (`secret/maintenance`), `kv_namespace_title` (`maintenance-marker`), `kv_key` (`active`), `cloudflare_account_id` |
| `precision` | `node` (`dell-worker`), `node_ip`, `ssh`, `ha_url`, `ha_instance`, `plug_entity`, `resolvers`, `sofia_traefik`, `unlisted_probe` |
| `tunnels` | per tunnel: the Sofia cloudflared `namespace`, `deployment`, token `secret` and `key`, and the island connector's `metrics_port` |
| `apps` | per Listed app: `namespace`, `deployment`, `stack`, `tunnel`, `hosts`, `host_port`, `allow` |

The Cloudflare account email is not in the list. The CLI and the gate read `cloudflare_email` from `config.tfvars` at run time.

`marker` and `apps` are block style, one key per line. The gate reads them with a line reader, because `claude-agent-service` runs `scripts/tg` and has no PyYAML. A test checks the line reader against PyYAML on the real file.

Today's entries:

| App | Stack | Tunnel | Hosts | hostPort | Allowed losses |
|---|---|---|---|---|---|
| `vaultwarden/vaultwarden` | `vaultwarden` | `sof` | `vaultwarden.viktorbarzin.me` | 18081 | `mail.viktorbarzin.me` |
| `tatkovagradina/tatkovagradina` | `tatkovagradina` | `com` | `tatkovagradina.com`, `www.tatkovagradina.com` | 18082 | Authentik, Listmonk admin and in-cluster, Rybbit, GlitchTip |

### Rules for an entry

`check` refuses an entry when:

- a PVC requests more than 1 GiB. Exactly 1 GiB passes; Vaultwarden's PVC is 1Gi;
- a Garage bucket of the app has more than 1 GiB used;
- a volume is not a PVC, Secret, ConfigMap, emptyDir, downwardAPI or projected volume. NFS, hostPath and iSCSI are named in the message;
- a PVC's StorageClass name contains `nfs`;
- a container has neither a memory request nor a limit;
- no container declares the port the app's Service targets;
- the database password Secret is missing or has more than one key;
- an ingress of an entry host uses an Authentik forward-auth middleware;
- an entry host has no ingress to the Deployment's Service.

## The Twin

The CLI builds the Twin from the live Deployment with the `k8s.io/api` types. `kubectl` is the transport; the CLI does not use client-go. The Twin keeps the image, env, Secrets, ConfigMaps and init containers. It changes these, the same for every app:

| Change | Detail |
|---|---|
| Name and labels | `<name>-twin`. The app's labels stay, so the app's Service selects the Twin. The selector and labels add `island-twin: "true"` |
| Dropped annotations | every `reloader.stakater.com/` key, `dependency.kyverno.io/wait-for`, `deployment.kubernetes.io/revision`, `kubernetes.io/change-cause`. Server fields go too |
| Placement | `nodeSelector` `kubernetes.io/hostname=dell-worker`. Tolerates the Opportunistic worker taint, `unreachable` and `not-ready` with no time limit. Affinity and spread constraints are removed |
| Shape | 1 replica, strategy Recreate, PriorityClass `maintenance-island`. Memory requests equal limits on every container |
| Names | `dnsPolicy: None` with the public resolvers and `ndots: 1`. `hostAliases` point the shared Postgres and Garage names at the node IP |
| Volumes | each PVC is a `local-path` copy. The app port gets the entry's `hostPort` |
| Secrets | each Secret reference becomes `<name>-twin`, a copy taken at `start`. ConfigMaps stay the originals |
| NetworkPolicy | admits the node IP and namespace `traefik` on the app port, for pods with `island-twin: "true"` |

The `hostAliases` names are `pg-cluster-rw.dbaas.svc.cluster.local`, `pg-cluster-rw.dbaas`, `postgresql.dbaas.svc.cluster.local`, `postgresql.dbaas`, `garage.garage.svc.cluster.local` and `garage.garage`.

### The scan

The generator reads env literals, `envFrom` sources and the values of referenced Secrets and ConfigMaps. It flags a host or address that would reach Sofia:

1. a name ending in `.cluster.local` or `.svc`, or containing `.svc.`;
2. a two-label name `<x>.<ns>` where `<ns>` is a live namespace;
3. `viktorbarzin.me` or a name under it;
4. a name under `viktorbarzin.lan`;
5. an address in `10.0.0.0/8`, `192.168.1.0/24`, `2001:470:5a7f::/48` or `fd62:f088:7d06::/48`. London's `192.168.8.0/24` passes;
6. for env literals and ConfigMap values only, a name that the public resolvers resolve into those ranges.

The entry's own hosts, the data names above and its `allow` list pass. A value that is one email address is skipped. Secret values are never sent to DNS, so no fragment of a secret reaches a public resolver.

### Data the Twin finds

- **Databases.** A `postgres://` or `postgresql://` URL whose host is a data name gives the owner role and the database. The password is the one key of the Secret that an ExternalSecret syncs from `static-creds/pg-<role>`.
- **Buckets.** A Secret value shaped like a Garage key ID (`GK` and 24 hex digits) is looked up with `garage key info`. The buckets where the key can write are the app's buckets. The Island imports the same key, so the Twin's Secret copy works unchanged.

## The verbs

| Verb | Steps, in order |
|---|---|
| `check` | reads only. Lists blockers and exits non-zero on any. A Precision that is not Ready, or an open window, is a note, not a blocker |
| `start` | on a new window, a preflight with `check`'s blockers; `marker`, `wake`, `tether-pause`, `island-base`; per app `secret-copies`, `suspend-cronjobs`, `scale-down`, `copy-db`, `copy-pvc`, `copy-buckets`, `twin`; then `island-edge`, `local-gate`, `sofia-connectors-off`, `public-gate` |
| `end` | `connectors-back`; per app `twin-down`, `restore-db`, `restore-pvc`, `restore-buckets`, `cleanup-app`; then `island-down`, `marker-clear`, `tether-resume`, `precision-off` |
| `abort` | `connectors-back`; in reverse list order, `undo-app` for an app that has not finished `copy-db` and `end`'s app steps for the rest; then `end`'s window-wide steps |
| `purge` | refuses while a window is open; deletes `/var/lib/state/island` over SSH and drops `<db>_prewindow_*` |

The write verbs hold the presence claim `infra:maintenance-window`. `end`, `abort` and a resumed `start` use the list saved in the window record. The runbook explains each step and its failures.

## The Island

All Island pods run in namespace `island` on `dell-worker`, with PriorityClass `maintenance-island` and host networking. `start` creates them and `end` deletes them. Terraform owns only the namespace and the PriorityClass.

| Part | What it is |
|---|---|
| `island-postgres` | The live CNPG image, without the operator. Runs `initdb` on first start. Listens on the node IP and loopback, port 5432. Data under `/var/lib/state/island/postgres`. `pg_hba` allows TCP logins with scram only from the Precision's Calico blocks and loopback; the CLI uses the local socket |
| `island-garage` | The live Garage image, standalone. Port 3900, data under `/var/lib/state/island/garage` |
| `island-proxy` | Caddy, digest-pinned, bound to `127.0.0.1:443` with `tls internal` for `traefik.traefik.svc.cluster.local`. Listed hosts go to their Twin's hostPort. Other hosts go to Sofia Traefik with a 3 s dial timeout. Answers `/.well-known/maintenance-window` on every listed host with 200 and `maintenance window open since <time>` |
| `island-connector-<tunnel>` | The live cloudflared image with the existing tunnel token. `hostAliases` maps `traefik.traefik.svc.cluster.local` to `127.0.0.1` |

The images are copied from the live CNPG Cluster `pg-cluster-v18`, `garage/garage` and `cloudflared/cloudflared`, so they never drift from Sofia. The Caddyfile, `garage.toml` and `pg_hba.conf` are text templates in `.go` files. The devvm rebuild hash covers only `*.go`, `*.js`, `go.mod`, `go.sum` and `ios_assets`.

The Island uses the existing `sof` and `com` tunnels. It needs no new tunnel and no DNS change. Cloudflare sends each request to the closest connector, so `start` scales the Sofia connectors to 0 before the R730 goes off.

### The Precision

- Off by default. The HA London plug named in `precision.plug_entity` wakes it through BIOS WakeOnAc. `end` shuts it down over SSH, then switches the plug off.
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

`state` is JSON: the list as `start` read it, each app's last step, the recorded replicas, the suspended CronJobs and the Sofia connector replicas. `end` and `abort` use that copy of the list, not the file.

`scripts/maintenance-gate.py` is standard-library Python.

- `scripts/tg` calls it as `stack <name>` for `plan`, `apply`, `destroy`, `refresh`, `import` and `state`. It refuses the listed apps' stacks and `cloudflared`. `init`, `validate` and `fmt` pass.
- `.woodpecker/first-party-deploy.yml` runs a `maintenance-gate` step first. It lists the targets with `TARGETS_ONLY=1 sh scripts/first-party-deploy.sh` and asks `maintenance-gate.py listed deploy` which of them are listed. That reads only the file. With no listed target the step passes with no git-crypt unlock, no Vault login and no outside call. Otherwise it unlocks git-crypt, logs in to Vault and calls the gate as `deploy <ns>/<deploy>...`.
- An unlisted target exits 0 at once and makes no outside call.
- A listed target exits 3 when either store says the window is open, or when either store cannot be read. The gate fails closed. It reads Vault first, so a set or unreadable Vault marker refuses without a Cloudflare call.
- Vault `active` set to `"true"` is open; `"false"`, no key or no secret is closed. KV status 200 with body `true` is open, 404 is closed, anything else is unreadable.
- The Cloudflare key is `secret/platform#cloudflare_api_key`, read with the vault CLI. The email is `cloudflare_email` from `config.tfvars`, so a git-crypt-locked checkout cannot read the KV marker and refuses listed targets.
- A list file that cannot be parsed refuses `cloudflared` and every stack or namespace that its raw text names after `stack:` or `namespace:`. Other targets pass with a warning, so one style mistake does not block every stack. A missing file refuses only `cloudflared`.
- Bootstrap: the KV namespace exists only after `cloudflared` is applied, and the gate guards that stack. When Vault reads clear and a full listing has no `maintenance-marker` namespace, the KV marker counts as clear. `start` sets Vault before KV, so a window cannot be open in that state.
- `stacks/cloudflared` also writes the namespace ID to Vault `secret/generated/cloudflared/maintenance-kv`. The gate and the CLI do not use it; they find the namespace by title.

The shop also deploys from its own repo, `viktor/tatkovagradina`. That pipeline is not gated. The runbook lists this as an accepted limit.

The outage Worker reads the same KV key through its `MAINTENANCE` binding. With no Saved page, it turns an origin 502-504 into the site's outage page only while the key is set. Outside a window the 502-504 passes through. That rule is `serve.5xx-passthrough` in `specs/004-saved-pages/spec.md`.

## The alert

Sofia Prometheus is off during a window, so `ops.window-alert` runs on mx2's gatus, outside Sofia. The endpoint in group `maintenance` probes `https://test-failover.viktorbarzin.me/.well-known/maintenance-window` every 15 minutes. The outage Worker answers that path from the marker in Workers KV: 404 when no window is open, 200 while one is, 503 when KV cannot be read. Only 404 is healthy. With a failure threshold of 48, Slack gets an alert after 12 h. The probe reads the marker, so a `start` that stopped early is seen too. No secret and no Prometheus is needed.

## State and resumability

Every step of `start`, `end` and `abort` has three parts: a read of live state that says whether its result is already there, the change, and a check of the change. A step already done is skipped. After each step the window record in Vault is updated. A failed step stops the run and names the step and the app.

- A stamp file `/var/lib/state/island/WINDOW` holds `started_at` in RFC 3339. `island-base` wipes the Island data only when the stamp is from another window, so a re-run of `start` never wipes live Island data.
- Twin volume copies are `local-path`, reclaim Delete. `end` deletes them only after the copy back passes its checks.
- `marker-clear` writes a closing note (Vault key `closing` at the marker's path) before it clears the marker. A later `end` or `abort` that finds the note and no marker runs only `tether-resume` and `precision-off`, then clears the note. The gate reads only the marker, so the note holds no stack.
- The swap keeps the old Sofia database as `<db>_prewindow_<YYYYMMDD>`. Island Postgres and Garage data stay until the next `start` or `purge`.
- Copies run in the app's namespace, so the existing Garage and app NetworkPolicies admit them. For a volume, the CLI empties the receiver pod's volume, streams `tar` from the sender pod through `kubectl exec`, and compares the sha256 lists of both sides. On the way back it also runs `PRAGMA integrity_check` on each SQLite file. Emptying the receiver first makes the copy a mirror with deletion.

### Writes outside Terraform

The verbs create transient objects with `kubectl apply --server-side --field-manager=homelab-maintenance`, and use `kubectl scale`, `kubectl patch --type=merge` and `kubectl delete`. ADR-0053 approved this exception to the Terraform-only rule. It covers only the objects a window creates, scales or suspends, and `end` returns each one to its declared state. Every object `start` creates carries `app.kubernetes.io/managed-by=homelab-maintenance` and `maintenance.viktorbarzin.me/app=<ns>.<deploy>`.

## Outside calls

Each outside call gets one attempt. A 401, 403 or 429 from Cloudflare stops the run with no retry (constitution V).

| Service | Calls |
|---|---|
| Cloudflare API | The first marker read of a run makes 2 calls: list the KV namespaces to find `maintenance-marker`, then read the key. The CLI keeps the namespace ID for the run, so each later read is 1 call. The gate makes 2 per run that names a listed target, and none when Vault already refuses. `start` writes the key once and `end` deletes it once. Auth is the global key in `secret/platform#cloudflare_api_key`, the one the Cloudflare provider uses |
| HA London | `check` and the `start` preflight read the plug state once. `wake` makes 1 call to switch it on, then waits on the node, not on HA. `precision-off` makes 1 call to switch it off and reads the state to check it |
| Public DNS | the scan resolves env literals and ConfigMap values through `precision.resolvers`. Never Secret values |
| Public HTTP | `public-gate`: one request per listed host and one to `precision.unlisted_probe`, resolved through the public resolvers to reach Cloudflare's edge |

## Accepted limits

The design lists them under "Accepted limits". The ones an operator meets are in the runbook, "During the window".
