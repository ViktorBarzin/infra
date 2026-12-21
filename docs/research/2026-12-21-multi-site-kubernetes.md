# Multi-site Kubernetes: keeping critical apps up when the Sofia R730 is down (2026-12-21)

Read-only research. Nothing was created, applied or committed. Measurements ran from the devvm and, read-only, from the London Flint on 2026-12-21. Repo and cluster facts cite file paths or the command used; vendor facts cite the vendor's own page, read on 2026-12-21. This builds on [2026-12-21-degraded-mode-offload-targets.md](2026-12-21-degraded-mode-offload-targets.md) (free hosting targets, edge copies, OCI capacity), which is not repeated here.

Scope: the three apps the owner tagged critical, Vaultwarden, the tatkovagradina shop and tripit, must keep running and accept writes with Sofia down, with Kubernetes rescheduling and database failover doing the work.

## Answer

| Option | Survives Sofia down? | Sofia internet down | Data failover | Cost/month (list, ex VAT) | Effort | Main risk |
|---|---|---|---|---|---|---|
| **A. Stretched cluster**, etcd majority outside Sofia | Yes, after the eviction delay (30 min today, tunable per pod) | Sofia's API server loses quorum; Sofia pods keep running unmanaged; cloud side starts copies of the critical apps | Automatic only with a third failure domain: CNPG 3 instances or a witness, Vaultwarden on Postgres, files in S3 with rf 3 | About €18-27: two 8 GB VMs, or one 8 GB VM plus a free OCI Micro etcd witness | XL | Every cluster operation now crosses the internet; split brain if any data layer has no quorum |
| **B. Second small cluster + CNPG replica cluster** | Yes, but promotion is a declarative step, not automatic | Standby stays passive | CNPG replica cluster: promotion by `promotionToken`, a manual or scripted step | €6-9: one 4 GB VM | L | The trigger is custom code: the "hand-built failover" the owner wants to avoid |
| **C. Multi-cluster tools** (Karmada, Liqo, ClusterMesh, Admiralty) | Karmada only, with off-by-default gates; the others no | Varies | None of them move data | Same hosts as A or B, plus a home for Karmada's control plane | XL | Beta features and an extra control plane, with data still unsolved |
| **D. k3s + external datastore (kine)** | Only if the datastore survives, which moves the quorum problem to Postgres | Same as A | Same as A | Same as A | XL | Same as A, plus a second distribution |
| **E. Move the critical apps to an always-on cloud VM** (no failover) | Yes, nothing to fail over | Apps unaffected; Sofia users reach them over the internet | None needed; Sofia keeps backups | €6-9: one 4 GB VM | M | A single VM is now the failure point; secrets and data live off-site |
| Status quo + edge copies (sibling doc) | Read-only shop, offline Bitwarden clients | n/a | n/a | $0 | Done / low | No writes during an outage |

**Ranked recommendation**

1. **E** is the cheapest way to get "writable during a Sofia outage" without any failover logic: put the three apps, a small CNPG cluster and their secrets on one 4 GB VM outside Sofia, with backups flowing back to Sofia.
2. **A** is the only option that is "automatic and native", and it needs **three always-on failure domains**, two outside Sofia, a retrofit of `controlPlaneEndpoint`, a non-Sofia network path, and new storage for every critical volume. It is a rebuild of the platform, not a feature.
3. **B** gives a warm standby for about the same money as E, but its promotion is a manual or scripted step, so it fails the "no hand-built failover" test.
4. **C and D** add moving parts without solving data; Admiralty is archived and ClusterMesh needs Cilium.
5. **Nothing here fits free tiers today**: a control plane needs about 4 GB (measured), and OCI A1 had no capacity in any Frankfurt AD on 2026-12-21 (sibling doc).

## Hard blockers

| # | Blocker | Evidence |
|---|---|---|
| 1 | **Every quorum system needs a third failure domain.** etcd, Vault Raft, Garage writes and CNPG's safe failover all need a majority. Two sites can never tell "Sofia dead" from "Sofia cut off". Today the only always-on host outside Sofia is mx2 (1 GB, 440 MB free). The London Dell is off for days by design and closes its State volume 10 minutes after it loses Tang | etcd FAQ table: 2 members tolerate 0 failures ([etcd FAQ](https://etcd.io/docs/v3.6/faq/)); Vault quorum `ceil((N+1)/2)` ([integrated storage](https://developer.hashicorp.com/vault/docs/internals/integrated-storage)); [ADR-0045](../adr/0045-physical-nodes-tang-state-volume-pxe-ansible.md) Tether; [docs/agents/nodes.md](../agents/nodes.md) line 9 |
| 2 | **No free host can run a control plane.** The live kube-apiserver holds 3.8 GiB RSS and etcd 525 MiB. k3s documents a 2 GB minimum for a server | `ps -o rss` on k8s-master: kube-apiserver 3,999,648 KiB, etcd 537,872 KiB; [k3s requirements](https://docs.k3s.io/installation/requirements) "Server 2 cores, 2 GB" |
| 3 | **The API endpoint is one VM's address.** `kubeadm-config` has no `controlPlaneEndpoint`; every kubeconfig points at `https://10.0.20.100:6443`. A second control-plane node needs a shared endpoint, which means new certificate SANs and a rewrite of every kubelet's kubeconfig | `kubectl -n kube-system get cm kubeadm-config`; kube-proxy kubeconfig; the unexecuted [HA control plane plan](../plans/2026-05-21-ha-control-plane-plan.md) Phase 0 (VIP on pfSense, in Sofia) |
| 4 | **Site traffic is hub and spoke through OPNsense, a VM on the R730.** Two remote hosts must reach each other without Sofia. Headscale, the tailnet control server, also runs in the Sofia cluster | [vpn.md](../architecture/vpn.md) "WireGuard Site-to-Site"; [ADR-0050](../adr/0050-sites-route-to-each-other-without-nat.md) "Hub and spoke"; `kubectl -n headscale get deploy` |
| 5 | **All critical storage is R730-local.** Vaultwarden `vaultwarden-data-encrypted` (1 Gi RWO, `proxmox-lvm-encrypted`), tripit `tripit-personal-documents` (2 Gi RWO) and `tripit-documents-host` (NFS on the PVE host), shop images in Garage (one pod, `replication_factor = 1`) | `kubectl get pvc` in each namespace; [garage.md](../architecture/garage.md) line 23 |
| 6 | **The shared Postgres is too big to copy to a small node.** `pg-cluster-v18` holds 44.7 GB in total and runs with a 5 Gi pod limit; the critical databases are 25 MB (shop) and 22 MB (tripit), plus Authentik at 394 MiB, which tripit needs for sign-in | `cnpg_pg_database_size_bytes`; [databases.md](../agents/databases.md) "CNPG tuning"; [stacks/tripit/authentik.tf](../../stacks/tripit/authentik.tf) |
| 7 | **Pods on a lost node are evicted after 30 minutes, not 5.** The API server runs with `default-unreachable-toleration-seconds=1800`, set after the 2026-10-23 slow boot | [stacks/rbac/modules/rbac/apiserver-eviction-tuning.tf](../../stacks/rbac/modules/rbac/apiserver-eviction-tuning.tf) lines 1-41; Kubernetes default is 300 s ([taint-based evictions](https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/)) |
| 8 | **First-party images are amd64 only.** An ARM host (OCI A1, Hetzner CAX) needs multi-arch builds of tatkovagradina and tripit | [docs/agents/images.md](../agents/images.md) line 7: "Always build for `linux/amd64`" |

## Measurements

| Path | RTT | Method |
|---|---|---|
| Sofia devvm to London Flint (over the WireGuard hub) | 42.0 ms avg (41.6-43.8) | `ping -c 20 10.3.2.6` |
| Sofia devvm to mx2, OCI Frankfurt (public internet) | 26.7-28.5 ms median TCP connect | Python `socket.connect` to ports 22, 25, 443, 10 samples each (mx2 drops ICMP) |
| London Flint to mx2 | 13-21 ms TCP connect | `curl -w %{time_connect}` from the Flint |
| Site tunnel MTU | 1200 on both ends | `ip link show wgclient1` (London), `ifconfig wg0` (OPNsense), `tracepath` "pmtu 1200" |
| mx2 over the tunnel (`10.3.2.10`) | no reply | ping; mx2 admits only `10.0.20.1/32` on its tunnel ([vpn.md](../architecture/vpn.md)) |

| etcd now (Prometheus, 2026-12-21) | Value |
|---|---|
| DB size / in use | 340 MB / 244 MB |
| Committed proposals | 7.0 /s (1 h rate) |
| WAL written | 20 KB/s, about 1.7 GB/day that each follower must receive |
| WAL fsync p99 | 48 ms |
| Members | 1 (`etcd-k8s-master`) |

## 1. Stretched cluster: etcd placement

### Where the members must be

To keep a majority with Sofia gone, more than half of the members must be outside Sofia.

| Layout | Sofia down | Sofia internet down | Remote site down |
|---|---|---|---|
| 1 Sofia + 1 remote (2) | No quorum anywhere | No quorum anywhere | No quorum anywhere |
| 2 Sofia + 1 remote (3) | No quorum: cluster frozen | Sofia keeps quorum, remote frozen | Sofia keeps quorum |
| **1 Sofia + 2 remote, in two independent places (3)** | **Remote keeps quorum** | **Remote keeps quorum; Sofia's API server cannot write** | One remote down: still 2 of 3 |
| 2 Sofia + 3 remote (5) | Remote keeps quorum | Remote keeps quorum | Same as above, more hosts |

Source: the etcd FAQ fault-tolerance table and "an odd number of members guarantees that there will always be a majority partition" ([etcd FAQ](https://etcd.io/docs/v3.6/faq/)).

So "Sofia down keeps running" means "**Sofia alone cannot run the cluster**". Every Sofia WAN outage then stops changes to Sofia's own workloads. The record has three in 2026: 2026-07-18 (power), 2026-10-23 (router), 2026-12-15 (WAN, 38 minutes) (sibling doc, "What a degraded target must survive"; memory #20703).

What happens in Sofia during its own WAN outage under the 1+2 layout:

- The Sofia API server cannot reach an etcd majority, so its reads and writes fail. kubelets keep running the containers they have, but nothing new starts, and no Deployment heals.
- The remote control plane sees the Sofia nodes go `Unknown`. After the toleration (1800 s today) it evicts every Sofia pod and tries to place them on the remote nodes. Without a taint on the remote nodes that only the critical apps tolerate, it tries to move the whole cluster onto them.
- Sofia's old copies keep running, because their kubelets cannot hear the eviction. Any app whose data is not quorum-replicated now has two writers. See section 3.

Kubernetes' own guidance stays inside one region: "select at least three failure zones and replicate each individual control plane component", and "Kubernetes does not provide cross-zone resilience for the API server endpoints" ([multiple zones](https://kubernetes.io/docs/setup/best-practices/multiple-zones/)). kubeadm wants three stacked control-plane nodes, or three control-plane plus three etcd hosts for external etcd ([kubeadm HA topology](https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/ha-topology/)). Neither page covers WAN latency.

### Latency against etcd's guidance

- etcd defaults: 100 ms heartbeat, 1000 ms election timeout. Heartbeat should be about the maximum average RTT between members, election timeout at least 10 times the RTT, upper limit 50 s ([etcd tuning](https://etcd.io/docs/v3.6/tuning/)).
- Measured RTTs are 27 ms (Sofia to Frankfurt) and 42 ms (Sofia to London). Both fit the defaults: 10 x 42 ms = 420 ms, under 1000 ms. Internet jitter and the drop record above argue for a longer election timeout, for example 2500-5000 ms, which etcd allows; this is a judgement, not a documented number.
- Each write commits after the leader's own fsync plus one round trip to the nearest other member. With the leader in Sofia that adds about 27 ms to every API write at today's 7 writes/s. etcd's hardware page says "Deploy etcd members within a single data center when possible" ([etcd hardware](https://etcd.io/docs/v3.6/op-guide/hardware/)).
- The cluster already tuned for a slow disk: `--backend-batch-interval=1s`, `--snapshot-count=50000`, and 60 s leader-election leases on the controller manager and scheduler (`kubectl -n kube-system get pod etcd-k8s-master`, `kube-controller-manager-k8s-master`).

### Can a 1 GB E2.1.Micro hold a member or a worker?

| Role | Needs (measured on this cluster) | Fits 1 GB (954 MB usable)? |
|---|---|---|
| etcd-only witness | etcd RSS 525 MiB at a 340 MB DB, plus OS | Tight: about 750 MB with the OS, no headroom as the DB grows. Not tested. Also outside kubeadm's stacked model, so `kubeadm upgrade` does not manage it |
| Full control plane | kube-apiserver 3.8 GiB + etcd 525 MiB + controller manager and scheduler | No |
| Worker as this cluster configures one | 14 DaemonSets on k8s-node5 sum to 1,131 MiB (tetragon 307, alloy 204, calico-node 174, crowdsec 121, csi drivers 146, others), plus kubelet 130-250 MiB and containerd 100-220 MiB | No |
| Stripped worker (kubelet, containerd, calico-node, csi-node-driver, kube-proxy, node-local-dns) | About 520 MiB before any app | Leaves about 300 MB for apps; the three critical apps alone use 514 MiB (`kubectl top`) | 

etcd's own hardware page says "Typically 8GB is enough" and uses 2 vCPU in its small-cluster examples ([etcd hardware](https://etcd.io/docs/v3.6/op-guide/hardware/)). The Micro has 1/8 OCPU ([OCI Always Free](https://docs.oracle.com/en-us/iaas/Content/FreeTier/resourceref.htm)).

**Conclusion:** a Micro is at best an etcd witness. The remote control plane needs about 8 GB.

## 2. Pod network across sites

Today:

- Calico, iptables dataplane, IP pool `10.10.0.0/16` with `VXLANCrossSubnet`, VXLAN interface MTU 1450, pod veth MTU 1430 (`kubectl get installation default`; `ip link` on k8s-node5). Calico encapsulates only across a subnet boundary ([Calico overlay](https://docs.tigera.io/calico/latest/networking/configuring/vxlan-ipip)).
- The London Dell already runs as a node over the site tunnel. It needs a per-node FelixConfiguration with `vxlanMTU` 1280; pod packets over 1150 bytes fragment in the 1200-byte tunnel, and IPv6 pod traffic does not route ([physical-node runbook](../runbooks/physical-node.md) step 6, "Known limits").
- Every remote node reaches Sofia through OPNsense's `wg0`. London is behind carrier-grade NAT (`100.67.94.6/18`), so it can only dial out ([london-site.md](../architecture/london-site.md) "Topology").

What a stretched cluster needs:

- **Remote nodes must reach each other directly.** If the two remote hosts route through the Sofia hub, Sofia's loss cuts them apart and etcd loses quorum on the "surviving" side too. Cloud VMs have public addresses, so a direct WireGuard link between them works; Sofia stays a spoke of each. This is network config, not failover logic, but it is a second topology to keep next to ADR-0050's hub and spoke.
- **Calico WireGuard** could replace the hand-made links: `wireguardEnabled: true` encrypts "the host-to-host portion", IPv4 inter-node pod traffic only, and needs "IP addresses for every node in the cluster" to build the tunnels ([Calico WireGuard](https://docs.tigera.io/calico/latest/network-policy/encrypt-cluster-pod-traffic)). The page says nothing about nodes behind NAT. Sofia nodes sit behind OPNsense and the Flint, so remote nodes would still reach them through a site tunnel.
- **MTU:** "set the MTU to the minimum MTU of any path"; VXLAN costs 50 bytes and WireGuard 60 on IPv4 ([Calico MTU](https://docs.tigera.io/calico/latest/networking/configuring/mtu)). Over the existing 1200-byte tunnel that is 1150 for VXLAN pods; per-node MTUs as on the Dell avoid lowering every Sofia pod.
- **When OPNsense is down but the R730 is up**, the cluster sees exactly what it sees during a Sofia WAN outage: Sofia nodes cut off from the remote quorum.
- **DNS and registry fall back without Sofia, partly.** CoreDNS forwards `.` to `10.0.20.1` then `8.8.8.8` and `1.1.1.1`, but `viktorbarzin.me` and `viktorbarzin.lan` go to the Technitium ClusterIP (`kubectl -n kube-system get cm coredns`). containerd tries the `10.0.20.10` pull-through cache, then the upstream registry ("a cache outage degrades to a direct pull", `/etc/containerd/certs.d/ghcr.io/hosts.toml`, managed by `playbooks/k8s-node-tuning.yml`).

## 3. Data: native automatic failover for the critical apps

### Postgres (shop, tripit, Authentik)

CloudNativePG 1.30.2 runs here (`kubectl -n cnpg-system get deploy`). From its 1.30 docs:

- **Detection:** when the primary's node becomes unreachable, the operator acts on the pod's `Ready` condition, which flips "about 40 to 55 seconds after the node becomes unreachable". That flip is not held back by `tolerationSeconds`; "CloudNativePG promotes a new primary as soon as the `Ready` condition flips" ([failover.md](https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.30/docs/src/failover.md), "Detection of node-level failures"). So the 1800 s eviction delay does not slow Postgres failover. It does slow the app pods.
- **The operator must be alive on the surviving side.** Failover is "picked up in the controller's reconciliation loop" (same page). The operator here is one replica (`cnpg-cloudnative-pg 1/1`); on a dead Sofia node it waits for eviction like any pod.
- **Self-fencing:** the liveness probe of a primary fails when the instance manager "cannot reach the Kubernetes API server" **and** "cannot reach any other instance". The kubelet then restarts it, but a smart shutdown "lets sessions that are already open keep committing" for up to 180 s by default ([instance_manager.md](https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.30/docs/src/instance_manager.md), "Primary Isolation"). A Sofia primary with a Sofia replica beside it is not isolated by this rule.
- **Sync durability:** `dataDurability: required` pauses writes when the sync standbys are missing (RPO 0); `preferred` keeps writing and "may result in data loss if all standbys become unavailable" ([replication.md](https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.30/docs/src/replication.md)).
- **Failover quorum:** with 3 instances and one reachable replica, failover is refused (`R=1`) (failover.md, Scenario 5). That is the right answer for a partition and the wrong one for a dead site, unless the third instance is in a third place.
- **Replica clusters** in another Kubernetes cluster are promoted by setting `.spec.replica.primary` and a `promotionToken` together ([replica_cluster.md](https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.30/docs/src/replica_cluster.md), "Promoting a Replica to a Primary Cluster"). Nothing promotes them on its own.

**What works natively:** a new small CNPG cluster for the critical databases (about 450 MB with Authentik), 3 instances, one per failure domain (Sofia, remote A, remote B), sync `method: any, number: 1`, `dataDurability: required`. Losing Sofia leaves 2 of 3 and a safe promotion; a Sofia partition leaves Sofia's primary unable to commit. Cost: the shared `pg-cluster-v18` cannot be the source (44.7 GB, blocker 6), so the critical apps move to their own cluster.

### Vaultwarden (SQLite, 23 MB)

| Approach | Automatic? | Fit |
|---|---|---|
| **Move to Postgres** on the critical CNPG cluster | Yes, inherits CNPG failover | Supported backend; the SQLite-to-Postgres move via `pgloader` is "unsupported and has not been robustly tested" (tested on 1.34.3 and PG 16.10; [Vaultwarden wiki](https://github.com/dani-garcia/vaultwarden/wiki/Using-the-PostgreSQL-Backend)). Best fit |
| Longhorn replicated volume | Yes, sync replication | Minimum "3 nodes", "4 vCPUs per node", "4 GiB per node", "10 Gbps" between nodes; "it is hard to do cross-region replication" ([Longhorn best practices](https://longhorn.io/docs/latest/best-practices/), [concepts](https://longhorn.io/docs/latest/concepts/)). No |
| Piraeus / DRBD | Yes, with quorum | Protocol C waits for the remote write; protocol A is for "long distance replication" and loses the latest writes on failover; quorum needs 3 nodes, the third can be diskless; DRBD kernel module on every node; about 32 MiB RAM per TiB ([DRBD guide](https://linbit.com/drbd-user-guide/drbd-guide-9_0-en/), [Piraeus DRBD loader](https://piraeus.io/docs/stable/how-to/drbd-loader/)). Works over a WAN, adds 27-42 ms to every fsync, one more storage stack |
| OpenEBS Mayastor | Not checked | Its install page returned 404 |
| Litestream | No | Async, about 1 s window, "single writer", no failover described ([Litestream tips](https://litestream.io/tips/)) |
| LiteFS | Primary by Consul lease | Pre-1.0, "outside our scope of support" at Fly ([LiteFS](https://docs.fly.io/litefs)) |

### Files: shop images, tripit documents

- **Garage** is built for "multi-sites ... interconnected through regular Internet connections". With `replication_factor` 3 and `consistent` mode, writes need 2 of 3 copies and survive "node failures ... only in a single zone (in a deployment with at least three zones)". With factor 2, one node down stops writes ([Garage goals](https://garagehq.deuxfleurs.fr/documentation/design/goals/), [configuration](https://garagehq.deuxfleurs.fr/documentation/reference-manual/configuration/)). Today Garage is one pod, factor 1, started with `--single-node`, which refuses a larger layout ([garage.md](../architecture/garage.md) lines 23, 75). Two zones are not enough: the zone holding two copies takes the write quorum with it (my inference from the quorum table).
- **tripit's 4.8 GB on NFS and 2 GB RWO volume** have no cross-site path. Both would move to S3 (Garage rf 3) or to a replicated block volume. That is an app change in tripit.

### Sofia-only dependencies that block a pod on a remote node

| Dependency | Blocks a remote pod? | What it would need |
|---|---|---|
| NFS (PVE host) | Yes: the mount fails, the pod stays `ContainerCreating` | tripit documents and `vaultwarden-backup-host` move off NFS |
| Proxmox CSI volumes | Yes: R730 LVM cannot attach elsewhere | Postgres for Vaultwarden; S3 or DRBD for tripit |
| Vault | No for start: ExternalSecrets have already written Kubernetes Secrets, which live in etcd. Refresh fails; Tuesday DB rotation does not run | Nothing for the critical apps. Vault Raft across sites needs the same 3-domain majority ([Vault integrated storage](https://developer.hashicorp.com/vault/docs/internals/integrated-storage)) |
| Authentik | Yes for tripit sign-in and shop admin sign-in | Authentik server and worker (about 775 MiB) plus its 394 MiB database on the critical CNPG cluster, plus Redis |
| Technitium | Partly: in-cluster lookups of `*.viktorbarzin.me` fail | A secondary instance on a remote node, or apps call public names |
| Registry VM | No: containerd falls back to ghcr.io and docker.io | Nothing |
| Traefik, cloudflared, Anubis, CrowdSec | Yes for public traffic | Replicas on remote nodes. Note: Cloudflare sends traffic to the closest healthy tunnel replica, so a Frankfurt replica takes live traffic in normal times too (sibling doc) |
| Kyverno, CNPG, MetalLB webhooks | No for pods: Kyverno's resource webhooks are `Ignore`; the `Fail` ones cover policies, CNPG objects and MetalLB objects | Replicas on the remote side so admin changes work |

## 4. Alternatives to a stretched cluster

- **Karmada:** failover is a Beta feature gate "turned off by default". "Starting with v1.14, Karmada no longer performs automatic `NoExecute` effect taint management"; automatic failover needs a `ClusterTaintPolicy` plus two more flags that are "disabled by default". Stateful failover (`StatefulFailoverInjection`) is Alpha and copies a label, not data ([cluster failover](https://karmada.io/docs/userguide/failover/cluster-failover), [taint management](https://karmada.io/docs/userguide/failover/cluster-taint-management)). Its own API server and etcd need a home outside both member clusters, or a failed member takes the brain with it (my inference; the architecture page does not say where it runs).
- **Liqo:** offloaded pods run on a virtual node; when the remote is unreachable it is marked not ready, "triggering the standard Kubernetes eviction strategies" ([Liqo offloading](https://docs.liqo.io/en/latest/features/offloading.html)). If Sofia is the consumer cluster and dies, its control plane is gone and nothing re-plans; the docs read do not cover that case.
- **Cilium ClusterMesh:** routes a global Service to the other cluster's endpoints; it does not move pods. Needs Cilium on both sides and unique pod CIDRs ([ClusterMesh setup](https://docs.cilium.io/en/stable/network/clustermesh/setup/), [global services](https://docs.cilium.io/en/stable/network/clustermesh/global-services/)). This cluster runs Calico; a CNI swap was studied in [2026-11-02-cni-alternatives.md](2026-11-02-cni-alternatives.md).
- **Admiralty:** "archived by the owner on Dec 19, 2026" ([GitHub](https://github.com/admiraltyio/admiralty/releases)).
- **k3s with an external datastore:** kine is "an etcdshim that provides an etcd-compatible API on top of various backend datastores" ([kine](https://github.com/k3s-io/kine)); k3s takes Postgres, MySQL, MariaDB or etcd, and embedded-etcd HA needs "Three or more server nodes" ([k3s datastore](https://docs.k3s.io/datastore), [embedded HA](https://docs.k3s.io/datastore/ha-embedded)). The datastore then needs the same three-domain quorum.
- **GitOps standby (option B):** a single-node k3s or kubeadm cluster outside Sofia, applied from the same Terraform, with a CNPG replica cluster. The standby is warm; promotion and the traffic switch are custom (the outage Worker in the sibling doc is the switch that already exists).
- **Move, do not fail over (option E):** the critical apps run outside Sofia all the time. Fewest cross-site failure modes: there is no cross-site write path at all.

## 5. Hosts and cost

Memory budget for the remote side of the critical set, from `kubectl top` on 2026-12-21:

| Part | MiB |
|---|---|
| Vaultwarden 49, shop 128, tripit + mail listener 337 | 514 |
| Edge: one Traefik (251-420), two cloudflared (about 30 each), Anubis, turnstile gate, small proxies | about 600 |
| Authentik server + worker | 775 |
| Technitium secondary | 386 |
| CNPG operator 103, External Secrets 191 | 294 |
| One small Postgres instance | 300-500 (estimate) |
| Node baseline: stripped / as configured today | 520 / about 1,500 |
| **Worker total** | **about 3.4-4.6 GiB** |
| Control plane (option A only): apiserver 3,906 + etcd 525 + controller manager and scheduler | about 4.5 GiB |

| Option | Always-on hosts outside Sofia | Monthly (list, ex VAT) |
|---|---|---|
| A | Remote A: 8 GB control plane + worker. Remote B: 8 GB control plane, or an etcd-only witness on the free OCI Micro (tight, outside kubeadm) | 2 x Hetzner CX33 (8 GB) €17.98, or CX33 + OCI Micro €8.99; a third CNPG instance and Garage zone ride on the same hosts. Add a 4 GB worker (€5.99) if the 8 GB node is too tight |
| B | One 4 GB VM | Hetzner CX23 €5.99 / CAX11 €6.49 (ARM, needs multi-arch images) |
| C | As A or B, plus a home for Karmada's control plane | A + about €6 |
| D | As A | As A |
| E | One 4 GB VM | €5.99-6.49 |
| Any, free | OCI A1 (2 OCPU, 12 GB) would hold A's remote control plane and worker, with the Micro as witness | $0, but `OUT_OF_HOST_CAPACITY` in all three Frankfurt ADs (sibling doc) |

Prices: Hetzner CX23 "€ 5.99 per month, excl. VAT", CAX11 "€ 6.49", CX33 "€ 8.99", all "Price incl. IPv4", locations NBG1 and HEL1 ([Hetzner cost-optimized](https://www.hetzner.com/cloud/cost-optimized/)). **Every cost-optimized plan showed "This product is currently unavailable" on 2026-12-21.** Primary IPv4 alone is €0.50/month ex VAT ([Hetzner primary IPs](https://docs.hetzner.com/cloud/servers/primary-ips/overview/)). Orderable alternatives read: OVHcloud VPS-1, 2 vCore, 4 GB, "From $4.54 /month" (VAT, IPv4 and location not confirmed; [OVHcloud VPS](https://www.ovhcloud.com/en/vps/)); netcup VPS 500 G12.5, 4 GB, €8.26-9.50 with a 12-month term ([netcup VPS](https://www.netcup.com/en/server/vps)). Scaleway and Contabo pages refused the fetch.

Bandwidth is not a cost driver: etcd sends about 1.7 GB/day to each follower and Postgres for the small databases far less (shared cluster WAL is 46 KB/s, about 4 GB/day, of which the critical databases are a small part).

## Prior work in this repo

- [2026-05-21 HA control plane plan](../plans/2026-05-21-ha-control-plane-plan.md): three masters in Sofia behind a pfSense HAProxy VIP; status "Drafted, awaiting approval". Its Phase 0 (`controlPlaneEndpoint` and SAN retrofit) is the same first step option A needs, with the VIP outside Sofia instead.
- Memory #8794 lists stacks that SSH to `k8s-master` by name (`stacks/rbac/modules/rbac/{apiserver-oidc,audit-policy,etcd-tuning}.tf`) and would misbehave with several masters.
- The London Dell proves a node can join over the site tunnel with per-node MTU ([physical-node runbook](../runbooks/physical-node.md)).

## Not verified

- etcd on a 1 GB Micro: RAM and fsync latency on OCI block storage not measured.
- How much a second kube-apiserver needs: 3.8 GiB is this master's RSS; a fresh member's watch cache may be smaller or larger.
- RTT between Frankfurt and a second provider or region; only Sofia-Frankfurt and London-Frankfurt were measured.
- Whether Hetzner cost-optimized plans become orderable again, and OVHcloud's EUR price, VAT and locations.
- OpenEBS Mayastor requirements (page 404).
- Vaultwarden on Postgres with this instance's data.
