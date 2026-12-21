# Planned-maintenance failover to the Dell Precision: design details

Status: approved by Viktor on 2026-12-21, not built. The plan page is `2026-12-21-planned-maintenance-failover.md`; the decision and the options not taken are in ADR-0053. Three Opus reviewers checked four revisions before approval.

## Problem

Every Kubernetes node, the control plane, OPNsense (server firewall and WireGuard hub), NFS, Vault, the shared CNPG Postgres, Redis, Garage, Technitium, Authentik and the registry VM run on one Dell R730 in Sofia. A reboot or maintenance of that host takes every service down.

## Goal

1. During a **planned** maintenance window, a short list of apps keeps running, read-write, on a second machine.
2. During **any** outage, every other site shows its last saved pages, or its own outage page.
3. Generic: no per-app failover code. The same steps serve every listed app.
4. Zero new spend, and as little new infrastructure as possible.

## Design in one sentence

During planned maintenance, generated twins of the listed apps run on a self-contained island on the Dell Precision, which joins the existing Cloudflare tunnels, and every other site shows its last saved pages.

## 1. The list

`maintenance-apps.yaml`, one entry per Deployment (namespace/name) with its public hosts and a hostPort: `vaultwarden/vaultwarden` (vaultwarden.viktorbarzin.me), `tatkovagradina/tatkovagradina` (the shop's hosts). An entry also lists the names the twin is allowed to lose: the shop loses Listmonk, Rybbit, GlitchTip, its telemetry pipeline and Authentik (admin sign-in); Vaultwarden loses `mail.viktorbarzin.me` (email 2FA codes, invites and new-device mail fail during a window). Rules:

- State lives in the shared Postgres, in small PVCs (under 1 GiB each) or in small Garage buckets.
- Hosts with Authentik forward auth are not served by the island (Listmonk's admin host); they fall back to saved copies.
- During a window, listed hosts have no Traefik middlewares (rate limit, bot block, CSP) and no Authentik sign-in. Cloudflare's own protections stay. Shop order mail goes through Brevo.

## 2. The Precision

- Dell Precision 5530 laptop in the London flat: 12 threads, 48 GB RAM, ~250 GB Ubuntu partition, Wi-Fi only, docked on a WD19. Physical node `dell-worker` per ADR-0045, joined over the site-to-site WireGuard tunnel to OPNsense. Not in the cluster today; build step 0 re-joins it and makes the Ubuntu worker the GRUB default.
- Off by default. Woken by an HA London smart plug through BIOS WakeOnAc. Build step 0 picks the plug.
- Boot unlock stays on Sofia's Tang. `start` pauses the Tether; `end` resumes it. Before each window the State-volume recovery passphrase is available offline to Viktor, since Vault is off during the window.
- `local-path-config` gets a `nodePathMap` entry so `dell-worker` volumes live under `/var/lib/state/local-path`. `remove-offline` stays suspended (it is today, `stacks/opportunistic-nodes/main.tf:116`).
- Kubelet eviction thresholds are set so node-pressure eviction cannot fire on twins during a window; twins and island pods set memory requests equal to limits and a high PriorityClass. (Kyverno's `strip-cpu-limits` removes CPU limits, so they are Burstable, not Guaranteed.)
- Every island pod and twin tolerates `node.kubernetes.io/unreachable` and `not-ready` with no time limit, so the drill (API up, Precision cut off) does not evict them.

## 3. The island (namespace `island`, excluded from Kyverno's `deny-host-namespaces`)

Created by `start`, deleted by `end`:

- `island-postgres`: the CNPG image (`cnpg-postgis-pgvector:18`, same major version as CNPG), `hostNetwork`, listening on the node IP, port 5432. Data on hostPath under `/var/lib/state/island/postgres`. `pg_hba` allows scram only from the Precision's own Calico block. Before the dump, `start` creates each owner role with `LOGIN` and the password from that app's own DB Secret.
- `island-garage`: standalone Garage, `hostNetwork`, port 3900, data under `/var/lib/state/island/garage`, listed buckets and keys imported.
- `island-proxy`: a small static reverse proxy (Caddy), `hostNetwork`, on `127.0.0.1:443`, one site `https://traefik.traefik.svc.cluster.local` with `tls internal` (cloudflared sends that name as SNI, since `origin_server_name` is empty), routing by `Host`. Listed hosts go to their twin; every other host goes to Sofia Traefik (`10.0.20.203:443`) with a 3 s dial timeout, so after power-off it answers 502 at once.
- `island-connector-<tunnel>`: one cloudflared per existing tunnel that serves a listed host (today: the main `sof` tunnel and the shop's `com` tunnel), `hostNetwork`, using that tunnel's existing token. Both tunnels are remotely configured to send everything to `https://traefik.traefik.svc.cluster.local:443` with `no_tls_verify`; a `hostAliases` entry maps that name to `127.0.0.1`, so the connector reaches `island-proxy`. No new tunnels and no DNS changes.

## 4. Twins

`start` generates one twin per listed Deployment from its live spec, with the same image, env, Secrets, ConfigMaps and init containers, and these changes, identical for every app:

1. Name `<name>-twin`, labels kept (so the app's Service selects the twin) plus `island-twin: "true"`; Reloader and Kyverno `wait-for` annotations removed.
2. `nodeSelector: dell-worker`; the Precision taint, `node.kubernetes.io/unreachable` and `not-ready` tolerated with no time limit.
3. `dnsPolicy: None` with public resolvers. `hostAliases` map the original data names (`pg-cluster-rw.dbaas.svc.cluster.local`, `pg-cluster-rw.dbaas`, `postgresql.dbaas`, `garage.garage.svc.cluster.local`, `garage.garage`) to the node IP. No env or Secret value is rewritten.
4. Each PVC swapped for a local-path copy; the container port gets the entry's `hostPort`.
5. Each mounted or referenced Secret is replaced by a snapshot copy `<secret>-twin` taken at `start`, so a Vault rotation (DB static roles rotate Tuesdays 10:00-10:45 UTC, caught up when Vault returns) cannot change the twin's password under `island-postgres`.
6. The generator scans env, `envFrom` and referenced Secret and ConfigMap values (resolved, read-only) for `cluster.local`, `.svc` and `viktorbarzin.me` names, and names that resolve to Sofia, and stops unless the entry allows each one. Defaults compiled into an image are out of its reach; the drill covers them.

A generated NetworkPolicy in the app namespace admits the node IP and the `traefik` namespace on the app port to pods with `island-twin: "true"` (a first policy on an unisolated pod would otherwise cut Sofia Traefik off).

## 5. `homelab maintenance start`

Each step checks the last and stops on failure.

1. Set the maintenance marker in Vault (`secret/maintenance#active`) and Workers KV. `scripts/tg` (so every apply path, CI or local) and `first-party-deploy.yml` read both and refuse listed stacks and images if either is set or unreadable (fail closed).
2. Switch the plug on; wait for `dell-worker` Ready. Pause the Tether. Create `island-postgres` and `island-garage`.
3. For each listed app, while Sofia is fully up: suspend CronJobs that mount its PVCs; scale the Sofia Deployment to 0; create roles, then `pg_dump` its databases into `island-postgres` from a pod on `dell-worker`; copy each PVC with a sender pod in Sofia and a receiver on the Precision; mirror its buckets; create the twin. From here the app's Service selects only the twin, so Sofia's Traefik serves the app from the island over the tunnel.
4. Create `island-proxy` and the island connectors. Local gate: each twin Ready; on the Precision, `curl --connect-to ::127.0.0.1:443 https://traefik.traefik.svc.cluster.local -H 'Host: <host>'` returns 200 for each listed host.
5. Scale both Sofia cloudflared Deployments (`cloudflared/cloudflared`, `tatkovagradina/cloudflared`) to 0 (transient). Public gate: each listed host answers 200 publicly and each island connector's `cloudflared_tunnel_total_requests` rises; one unlisted host answers 200 through `island-proxy` (proxied to Sofia).
6. Report "R730 safe to shut down".

Cloudflare sends each request to the geographically closest connector and does not steer traffic, so step 5 is what makes the island path the only path before power-off. From step 5 until power-off, unlisted traffic runs London connector to Sofia Traefik over the site tunnel.

## 6. During the window

The twins and the island run headless; the kubelet restarts crashed containers. Recreating a pod or rebooting the Precision is not possible until the R730 returns (Calico IPAM uses the API; the State volume needs Tang). Listed hosts are served by the island; unlisted hosts get 502 from `island-proxy` and the outage Worker serves saved copies. HA London polls each listed host through Cloudflare and notifies Viktor; an alert fires if a window stays open over 12 h.

## 7. `homelab maintenance end`

The R730 boots; the cluster resumes; the marker keeps CI and the Sofia apps off.

1. Scale the Sofia cloudflared Deployments back up; once Ready, delete the island connectors and `island-proxy`. Sofia Traefik reaches the twins through the app Services.
2. For each listed app: scale the twin to 0; create `<db>_restore` with `OWNER <role>` and `pg_restore --single-transaction --exit-on-error` into it from `island-postgres`; compare per-table row counts; set `ALLOW_CONNECTIONS false` on both databases, terminate their sessions (the CNPG monitoring exporter connects to every database), rename-swap, allow connections. Mirror PVCs back with deletion (sender on the Precision, receiver in Sofia) so no stale SQLite `-wal`/`-shm` survives; check `PRAGMA integrity_check` and checksums. Mirror buckets back. Delete the twin and its Secret snapshots; scale the Sofia Deployment up; resume its CronJobs.
If a restore, a row-count compare or a volume check fails, `end` stops for that app: it drops `<db>_restore`, scales the twin back up, and Sofia Traefik keeps serving the app from the island through the app Service. The island data stays, and Viktor fixes the cause and runs `end` again.

3. When every app is back: clear the marker, resume the Tether, shut the Precision down and switch the plug off. Island data stays under `/var/lib/state/island` until the next `start` or `homelab maintenance purge`.

`homelab maintenance abort` before an app's step 3 undoes that app's steps; after it, it runs `end` for that app.

## 8. Every other site (always on, covers unplanned outages)

- Coverage: replay 30 days of hourly Cloudflare traffic against the planned route set first. If the worst day stays under 70% of the 100k/day quota, every ingress host gets a route (generated from live ingresses). Otherwise today's allow-list plus every host that serves HTML. Heavy sync and asset paths get routes with no script. `scripts/cf-worker-routes-fail-open` runs in the same CI apply.
- Copies: 30 days in the Cache API, per colo and evictable, of HTML page loads only (GET, `Accept: text/html`, status 200, `Content-Type: text/html`, under 10 MB), with `Set-Cookie` stripped from the stored copy. Never API or JSON, Range, media, WebSockets or sync paths.
- Anonymous requests share copies. On hosts behind Authentik forward auth, signed-in copies are keyed on a hash of the `authentik_proxy_*` cookie value; nothing is stored or served when that cookie is absent. Hosts with IP-allowlist middlewares are never copied.
- Served on 530, 521-523, 502-504. No copy: the site's own outage page from its ingress homepage annotations.
- tatkovagradina.com keeps its own Worker in Ivan's account unchanged. Mail is covered by the backup MX on mx2.

## 9. Before first use

A drill with the R730 up: run `start`; on the Precision drop all traffic to `10.0.0.0/8` except its own Calico block, and stop the Sofia connectors' replicas so only island connectors serve, for 2 h. During it restart `calico-node`, `kube-proxy`, one twin container and an island connector, and kill one twin's sandbox with `crictl stopp` to confirm the documented limit. Write through each listed app (a Vaultwarden item, a test shop order). Then `end`. Pass: every listed host answered and accepted writes throughout, island pods kept their original UIDs after reconnect, writes are present in CNPG and the Sofia PVC after `end`, unlisted hosts showed copies or outage pages. Cost: for the 2 h, every unlisted public site serves saved copies or outage pages. The drill also settles: the CNPG image running without the operator, hostAliases on hostNetwork pods, the source address of host-to-hostPort traffic, and Calico and kube-proxy restarts without the API. The drill avoids the Tuesday 10:00-11:05 UTC rotation slot.

## Measured facts

- Both tunnels are remotely configured (`config_src = cloudflare`) with every hostname routed to `https://traefik.traefik.svc.cluster.local:443`, `no_tls_verify = true` (`stacks/cloudflared/modules/cloudflared/cloudflare.tf:65-122`, `stacks/tatkovagradina/domain.tf:52-86`).
- Vaultwarden `/data` (db, `rsa_key.*`, attachments, icons) on PVC `vaultwarden-data-encrypted`, a Proxmox volume pinned to `region=pve, zone=pve`; CronJobs `vaultwarden-backup` and `vaultwarden-integrity-check` mount it.
- The shop: `DATABASE_URL` host `pg-cluster-rw.dbaas.svc.cluster.local`; `S3_ENDPOINT=http://garage.garage.svc.cluster.local:3900` from ESO Secret `tatkovagradina-bucket`; database, tables and schema `drizzle` owned by role `tatkovagradina`; NetworkPolicy admits port 3000 only from namespace `traefik`; init container `migrate`.
- CNPG: PostgreSQL 18.6, image `cnpg-postgis-pgvector:18`. Calico pool 10.10.0.0/16 shared by all nodes, IPAM `calico-ipam` with the Kubernetes datastore.
- Forward auth sets `authentik_proxy_<hash>` with `cookie_domain = viktorbarzin.me`.
- Universal SSL covers `*.viktorbarzin.me` and the apex only.

## Accepted limits

- Unplanned outages get saved copies only.
- About a minute of downtime per listed app at start and at end.
- No deploys of listed apps from `start` until `end`.
- During a window, listed hosts lose Traefik middlewares and Authentik sign-in; lost pods and Precision reboots are not recovered until the R730 returns.
- While the R730 is still up inside the window, some unlisted traffic takes the London path (island connector to Sofia Traefik over the tunnel).

## Known weak spots

- Calico or kube-proxy restarting without the API (the data path avoids them; the drill proves it).
- Wi-Fi drops on the Precision.
