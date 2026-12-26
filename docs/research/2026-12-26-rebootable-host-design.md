# Rebooting either Sofia host without an outage

**Date:** 2026-12-26. **Status:** research and design only. Nothing was applied, bought or changed; all live reads were `kubectl get/top`, `homelab memory recall` and read-only commands over `ssh root@192.168.1.127`.
**Question:** with a second physical server next to the Dell R730, what must change so that either host can be rebooted for maintenance while the other carries the workloads; what the second host must have; in what order to build it.
**Out of scope:** a site power cut or WAN loss (both hosts share the room; see [ADR-0053](../adr/0053-planned-maintenance-runs-listed-apps-on-an-island.md) and [home resilience](../plans/2026-12-26-home-resilience.md)). Unplanned host crashes are covered only where the design gives them for free.
**Related:** [second cluster node](2026-12-26-second-cluster-node.md) (hardware choice), [HA control plane design](../plans/2026-05-21-ha-control-plane-design.md), [block storage without the slot cap](2026-11-09-block-storage-without-slot-cap.md), [restart waves, ADR-0058](../adr/0058-restart-waves-hold-apps-with-an-operator.md).

"Est." marks my estimate. Every other number is measured today (command given) or cited.

## The answer in 10 lines

1. Yes for every VM: a Proxmox 2-node cluster with a QDevice witness, ZFS storage replication and live migration moves OPNsense, `k8s-master` (etcd), the devvm, HA Sofia, VM 300, the registry and a new NFS server VM to the other host with no outage.
2. No for Kubernetes worker VMs as built: Proxmox refuses to migrate a VM that has a disk named for another VMID, and every Proxmox CSI volume is `vm-9999-pvc-*` attached to a worker ([QemuMigrate.pm](https://git.proxmox.com/?p=qemu-server.git;a=blob_plain;f=src/PVE/QemuMigrate.pm;hb=HEAD): `die "owned by other VM"`).
3. So workers stay pinned, one set per host, and a reboot drains that host's workers. Stateless and NFS pods move with no outage; replicated apps (CNPG, Vault, Traefik, Authentik, cloudflared) move one pod at a time with no outage.
4. Each single-replica app with a block volume (about 45 of the 76 Proxmox CSI volumes, MySQL, Redis, Garage, Forgejo, Vaultwarden and so on) gets a short blip while its volume moves to the other host: est. 1 to 3 min each with a ZFS replica in place.
5. GPU pods (Frigate, Immich ML, tv-transcoder, llama-swap and 6 more) pause while the host with the T4 reboots, unless a second GPU is bought; passthrough VMs cannot migrate ([Proxmox wiki](https://pve.proxmox.com/wiki/PCI_Passthrough)).
6. Zero outage for the blip apps too needs synchronously replicated shared storage under Proxmox (LINSTOR/DRBD with a diskless tiebreaker): XL, a later option, not the first build.
7. The NFS server must leave the Proxmox host for a VM; 95 PVs name `192.168.1.127` and must be re-created against the new address (or the host is renumbered).
8. The second host needs about 384 GiB RAM, about 10 TiB usable SSD for ZFS, a 10GbE direct link to the R730 (which has only 1GbE today), and an Intel CPU, with every VM moved off CPU type `host`.
9. Effort: XL overall (est. 6 to 9 working sessions spread over 3 to 5 weeks, plus one full-copy data move of about 6.2 TiB). The R730 storage rebuild to ZFS is the longest single step.
10. Minimum viable version: Phases 1 to 5 below. It gives "VMs and NFS move with no outage, stateful pods blip for minutes" without the LINSTOR step, without the HA control plane, OPNsense CARP or a second GPU.

## What is single today

The R730 is a standalone Proxmox VE 9.3.1 node named `pve` (`pveversion`; no `/etc/pve/corosync.conf`). Every row below stops when it reboots.

### Host and VMs

| Component | Where it lives | What breaks during an R730 reboot | Evidence |
|---|---|---|---|
| NFS server, `/srv/nfs` (4.0T LV, 3.5T used, 92%) and `/srv/nfs-ssd` (197G, 154G used) | kernel nfsd on the Proxmox host | 95 PVs (90 `nfs-pve`, 5 `nfs-truenas`) lose their server; soft mounts return I/O errors | `df -h /srv/nfs /srv/nfs-ssd`; `kubectl get pv -o jsonpath=...server` gives 95 x `192.168.1.127` |
| LVM-thin `pve/data` (10.8T on the HDD RAID1 `sdc`, 79% used), `sas/data` (538G, 50%), LVM `ssd` (single 850 EVO) | host disks behind a PERC (MegaRAID SAS-3 3108) | every VM disk and every Proxmox CSI volume | `lvs`, `pvesm status`, `lspci` |
| Proxmox CSI volumes, 76 PVs (`proxmox-lvm` 17, `-encrypted` 45, `-encrypted-sas` 9, `-sas` 3, `-ssd` 1, plus 1 verify) | LVs named `vm-9999-pvc-*`, hot-plugged into worker VMs | the pods that mount them; handles are `pve/pve/local-lvm/...` with node affinity `zone=pve` | `kubectl get pv -o json` |
| VM 100 `opnsense` (8 GiB, `cpu: host`) | R730 | VLAN 10/20 routing, the IDS, Kea DHCP, the transit link `172.31.255.2` (ADR-0049); every VLAN 20 host loses its gateway | `qm config 100`; [ADR-0049](../adr/0049-opnsense-leaves-the-home-lan.md) |
| VM 200 `k8s-master` (16 GiB) | R730 | the only API server and the only etcd member; `kubeadm-config` has no `controlPlaneEndpoint` | `kubectl -n kube-system get cm kubeadm-config` |
| VM 201-205 `k8s-node1..5` | R730 | every worker; node1 holds the T4 by passthrough (`hostpci0: 0000:06:00.0`) | `qm config 201` |
| VM 102 `devvm` (32 GiB, 368 GiB of disks) | R730 | every T3/Claude session, the `homelab` CLI, Ansible | `qm list` |
| VM 103 `home-assistant` (HA Sofia) | R730, disk on the single SSD | Sofia home automation | `qm config 103` |
| VM 220 `docker-registry` | R730 | pull-through cache `10.0.20.10` for docker.io and ghcr.io | [infrastructure.md](../agents/infrastructure.md) |
| VM 300 `Windows10`, VM 301 `windows-server-eval` | R730 | Emo's apps, the Viber relay, Windows T3 environments; 301 is an evaluation box | `qm config 300/301` |
| Host services | R730 OS | backups (`nightly-chain`, `lvm-pvc-snapshot`, `daily-backup`, `offsite-sync-backup`, `nfs-change-tracker`), `vm300-rest-server`, `nut-server`, `fan-control`, `promtail`, `node_exporter`, `apache2` (purpose not checked) | `systemctl list-units --state=running` |
| Uplink | `bond0` active-backup over `eno1`/`eno2`, both 1 Gb/s; `eno3`/`eno4` unused | everything | `/proc/net/bonding/bond0`, `ethtool` |

### Inside the cluster

All of these are pods on VMs on the R730, so all stop with it. The column that matters for a two-host design is how each behaves when only some nodes go away.

| Component | Shape today | Behaviour when one host's nodes drain | Evidence |
|---|---|---|---|
| etcd | 1 stacked member on `k8s-master` | lost if its VM stops; survives if the VM live-migrates | `kubeadm-config` |
| Vault | 3 raft voters, `vault-0/1/2`, 2 GiB data PVC each on `proxmox-lvm-encrypted`, Shamir 1-of-1 auto-unseal sidecar | keeps quorum only if at most one voter is down at a time | `kubectl get pods -n vault -o wide`; memory #14974 |
| CNPG `pg-cluster-v18` | 2 instances, 80 GiB each on `proxmox-lvm-encrypted-sas`, primary `-1` on node2 | a switchover takes seconds if the replica is on the other host | `kubectl get clusters.postgresql.cnpg.io -A`; [databases.md](../agents/databases.md) |
| MySQL `mysql-v26` | 1 instance, 30 GiB PVC, no PDB | down until its volume moves | `kubectl get sts -n dbaas` |
| Redis `redis-v2` | 1 instance, 5 GiB PVC | same | `kubectl get sts -n redis` |
| Garage | 1 replica, 30 + 20 GiB PVCs | same | `kubectl get deploy -n garage` |
| Technitium | 3 Deployments (primary, secondary, tertiary), each with its own PVC | survives if they sit on different hosts; household DNS is on the Flint since ADR-0060 | `kubectl get deploy -n technitium`; [ADR-0060](../adr/0060-household-dns-is-answered-on-the-home-router.md) |
| Traefik, cloudflared, Authentik server, pgbouncer, CoreDNS, calico-typha | 3 replicas each, no zone spread today | survive if spread across hosts | `kubectl get deploy` per namespace |
| MetalLB | L2 mode (`l2advertisement` `default`, `cloud-lan`), speaker on all 6 nodes | VIPs move to a node on the other host in seconds, if VLAN 20 spans both hosts | `kubectl -n metallb-system get l2advertisements` |
| Tang | `tang-dell-worker`, 1 replica, keys from a Secret, no PVC | moves freely; only the London Precision depends on it | `kubectl -n tang get deploy -o jsonpath=...volumes` |
| GPU pods | 11 pods request `nvidia.com/gpu`, all on node1 | pause while node1 is off | `kubectl get pods -A -o json` (filter on `nvidia.com/gpu`) |
| Prometheus, Loki | 433 GiB and 100 GiB `proxmox-lvm` PVCs | down while the volume moves (large copies) | `kubectl get pvc -A` |

Memory requests per restart group (running pods, `kubectl get pods -A -o json`, namespace label `restart-group`): group 1 45.3 GiB, group 2 19.7 GiB, group 3 21.7 GiB, group 4 65.3 GiB, total 153.5 GiB. Group 4 is 42% of requests, which matters for sizing below.

## Why the obvious design fails at one point

The textbook two-host Proxmox design is "evacuate the host by live migration, reboot, move back". It works for every VM here except the workers:

- **Proxmox refuses the migration.** `scan_local_volumes` in `QemuMigrate.pm` runs `die "owned by other VM (owner = VM $owner)\n" if !$owner || ($owner != $vmid)` on every non-shared volume ([source](https://git.proxmox.com/?p=qemu-server.git;a=blob_plain;f=src/PVE/QemuMigrate.pm;hb=HEAD); a user hit it in [forum thread 117475](https://forum.proxmox.com/threads/vm-migrate-error-owned-by-other.117475/)). Proxmox CSI names every disk `vm-9999-pvc-*` and attaches it to worker VMs 201-205, so a worker with any mounted volume cannot migrate online or offline.
- **The CSI plugin pins volumes to a Proxmox node.** Pods with PVs on "local storage (like: lvm, lvm-thin, zfs, xfs, ext4) cannot automatically migrate across zones" ([proxmox-csi-plugin README](https://github.com/sergelogvinov/proxmox-csi-plugin)). PV handles and node affinity are immutable and name the node `pve`.

What the plugin does offer: `pvecsictl migrate` moves a detached volume to another Proxmox node and re-creates the PV and PVC with the new node affinity; `--force` deletes the pods that use it ([pvecsictl.md](https://raw.githubusercontent.com/sergelogvinov/proxmox-csi-plugin/main/docs/pvecsictl.md)). StorageClass option `replicate: "true"` with `replicateZones` sets up "ZFS replication to another Proxmox node (zone)" ([options.md](https://raw.githubusercontent.com/sergelogvinov/proxmox-csi-plugin/main/docs/options.md)). The docs do not say how a pod fails over to the replica zone; that is the first thing to test (Phase 2).

## The design

```
                   home LAN (Flint 4, 1 GbE)           rpi-sofia: corosync-qnetd (3rd vote)
                  /                        \
        +--------------------+      +--------------------+
        | R730 "pve"         |      | new host "pve2"    |
        | ZFS mirror (HDD)   |<====>| ZFS mirrors (SSD)  |   10GbE DAC: vmbr1 trunk (VLAN 10/20),
        | k8s workers zone=pve|     | k8s workers zone=pve2|  migration, ZFS replication
        | T4 + GPU worker    |      |                    |   1GbE eno3 DAC: corosync link0
        +--------------------+      +--------------------+
   floating VMs (live-migrate, replicated every 5 min): opnsense, k8s-master, nfs, devvm,
   home-assistant, registry, Windows10
```

### Per component

| Component | Options | Pick | Why |
|---|---|---|---|
| Proxmox layer | (a) 2 nodes + QDevice; (b) 2 nodes, `pvecm expected 1` during each reboot; (c) 3 nodes | **(a)** | Proxmox "recommend[s] it for 2 node clusters" and qnetd "isn't limited to the low latencies requirements of corosync" ([Cluster Manager](https://pve.proxmox.com/wiki/Cluster_Manager)). (b) works because a quorum loss makes `/etc/pve` read-only and does not stop running VMs, but nothing can be migrated back until the other host returns |
| qnetd host | rpi-sofia (Pi 3, armv7l, Raspbian Bullseye, memory #4183), the break-glass OCI host (ADR-0061, Frankfurt, tailnet only), the Synology DS218 (aarch64, 1.6 GiB RAM, no qnetd package; read live), a new small box | **rpi-sofia**, with a pre-reboot check that the QDevice is alive | free, in the room, on the LAN. Its SD card failed in July (memory #10296); if that is not fixed, a ~€60 box (est.) is the fallback. The OCI host needs routing from the hosts into the tailnet, which does not exist |
| Corosync links | link0 on a direct 1GbE cable `eno3` to the new host, link1 over `vmbr0` | **as stated** | Proxmox wants a dedicated NIC "not used for any high traffic purposes, like network storage or live-migration", and a second link (same page) |
| VM storage | (a) ZFS on both hosts + Proxmox replication; (b) LVM-thin on both, full-copy `--with-local-disks` each time; (c) LINSTOR/DRBD as Proxmox shared storage; (d) Ceph | **(a)** for the floating VMs | Replication "requires the disk images to be on a storage of type zfspool" ([qm docs](https://pve.proxmox.com/pve-docs/chapter-qm.html)); a migration to a node with a replica sends only "changes since the last replication" ([Storage Replication](https://pve.proxmox.com/wiki/Storage_Replication)); online migration reuses the replica with a dirty bitmap (`QemuMigrate.pm`, `block-dirty-bitmap-add`). (b) copies all ~6.2 TiB at HDD speed for every evacuation: est. 9 to 10 h each way at ~200 MB/s. (d) needs 3 nodes |
| Same storage ID on both hosts | one `zfspool` storage, for example `tank`, defined for both nodes | **yes** | a migrated disk keeps its volid, so VM configs and CSI handles stay valid |
| R730 disks | rebuild the 2x 12TB pair as a ZFS mirror (PERC non-RAID or HBA mode), keep the `sda` backup RAID1 | **rebuild**, after the R730 is emptied onto the new host | Proxmox advises against ZFS on hardware RAID (general guidance; not re-quoted today). Whether the H730-class PERC can expose one pair as non-RAID while `sda` stays a RAID1 virtual disk is **not verified** |
| Kubernetes workers | (a) pinned per host, drained on reboot; (b) live-migrate them | **(a)** | (b) is blocked by the owner check above |
| Block PVs (76) | (a) CSI ZFS zone replication, moved at evacuation time; (b) `pvecsictl migrate` full copies; (c) LINSTOR/DRBD shared storage, Proxmox CSI on top; (d) a storage VM serving iSCSI/NVMe-TCP through democratic-csi | **(a)**, (b) as fallback; (c) is the zero-outage upgrade | (a) keeps Proxmox CSI and its in-guest LUKS keys. (c) gives zero outage because the owner check skips shared storage (`return if $scfg->{shared}`), but it adds DRBD 9 from LINBIT, a tiebreaker node and synchronous HDD write latency on the R730 side; the [Nov research](2026-11-09-block-storage-without-slot-cap.md) costs the LINSTOR move at a full copy and new LUKS keys. (d) brings back a TrueNAS-shaped single VM, which was removed on 2026-04-13 |
| Postgres (CNPG) | one instance per host by zone anti-affinity; switchover before a reboot | **yes** | 2 instances exist; seconds of write pause |
| Vault | 3 voters; evacuation moves one pod at a time and waits for raft health | **yes** | no third failure domain needed, because moves are sequential |
| MySQL, Redis, Garage | add replicas, or accept the blip | **accept the blip** | MySQL InnoDB Cluster was removed on 2026-04-16 ([infrastructure.md](../agents/infrastructure.md)); re-adding HA for a minute per reboot is poor value |
| Replicated Deployments | add `topologySpreadConstraints` on `topology.kubernetes.io/zone` to Traefik, cloudflared, Authentik server, pgbouncer, CoreDNS, calico-typha, Technitium | **yes** | they spread across nodes today, not across hosts |
| etcd and API server | (a) one `k8s-master` VM that live-migrates; (b) the deferred 3-master plan; (c) 3 masters plus a witness member | **(a)** now | (a) survives planned reboots because the VM never stops. (b) and (c) help kubeadm upgrades and crashes; the [design](../plans/2026-05-21-ha-control-plane-design.md) names "second PVE host added" as its revisit trigger, but with 2 hosts one host always holds 2 of 3 members, so a crash of that host still loses quorum |
| Gateway | (a) OPNsense VM live-migrates; (b) an OPNsense CARP pair; (c) routing on the Flint | **(a)** | (b) needs three addresses per VLAN and on the transit link, which is a `/30` with one OPNsense address (ADR-0049). (c) was rejected in ADR-0049 because "the VLANs live inside the R730" |
| VLAN 10 and 20 across hosts | today `vmbr1` is internal to the R730 with no physical port | trunk `vmbr1` over the 10GbE DAC | the only way a worker on the new host reaches OPNsense, the NFS VM and the other nodes |
| NFS | (a) an NFS server VM with a ZFS-replicated data disk; (b) nfsd on both hosts with a moving VIP; (c) the Synology | **(a)** | live migration gives zero outage; (b) fails mounts during the switch; the Synology is a DS218 with 982G free of 5.3T (read live) and is the On-site backup copy |
| NFS address | (a) new VLAN 20 address, re-create 95 PVs through Terraform (`var.nfs_server`); (b) give `192.168.1.127` to the NFS VM and renumber the R730 | **(a)** | `192.168.1.127` appears in 122 non-doc files as the Proxmox API, SSH and backup target (`git grep -l`), including `stacks/proxmox-csi/main.tf`. (a) also removes the `vmbr1.20` route trick (`10.0.20.3`, ADR-0049) |
| Host services | move per service | `nfs-change-tracker` and the Synology push into the NFS VM; `lvm-pvc-snapshot` and `daily-backup` rewritten for ZFS snapshots on each host; `vm300-rest-server` and `/mnt/backup` stay on the R730 (a backup pause during its reboot is not an outage); `fan-control` stays R730-only | backups are not live service |
| Proxmox API for CSI and Terraform | one URL, `https://192.168.1.127:8006` | add the second host's URL or a VIP | CSI volume operations otherwise pause while the R730 is down (not verified whether the plugin accepts several URLs per region) |
| GPU | (a) accept a pause; (b) a second GPU in the other host | **(a)** | 11 GPU pods; a pause of one reboot (est. 10 to 20 min) |
| Tang | unchanged | no change | only the Precision uses it. The new host must be a Proxmox host, not a bare-metal Physical node: a Physical node stops kubelet when Tang is unreachable for 10 minutes ([ADR-0045](../adr/0045-physical-nodes-tang-state-volume-pxe-ansible.md)), and Tang runs in the cluster |
| Proxmox HA (automatic restart on crash) | on or off | **off** at first | a crash would restart VMs from a replica up to 5 min old, and an etcd that steps back in time confuses every watcher. Out of scope |

### Where things live in steady state

- **Workers:** both hosts carry workers in their own zone. The T4 stays in the R730, in node1.
- **Floating VMs:** they normally sit on the new host. Its SSDs end the HDD stalls for etcd, the NFS hot set and the devvm ([SSD research](2026-11-12-ssd-upgrade-cost-benefit.md), memory #13236).
- **R730 reboot:** live-migrate any floating VM that is on it, then drain its workers.
- **New host reboot:** live-migrate the floating VMs to the R730, then drain its workers.

### A reboot, step by step

1. `homelab restart hold 4`: the ADR-0058 tooling holds group 4 (65 GiB of requests) so the survivor's workers have room.
2. Pre-flight checks: QDevice alive, the last replication younger than 5 min, the other host's workers Ready, CNPG healthy.
3. Live-migrate every floating VM to the other host. Only deltas move.
4. CNPG switchover to the instance on the other host.
5. For each block PV in the leaving zone, one at a time: cordon, move the volume, start the pod in the other zone. Vault goes one pod at a time, gated on raft health.
6. Drain the leaving host's workers, then shut them down.
7. Reboot. On return: start the workers, uncordon, move the volumes back, release group 4.

A new verb, for example `homelab host evacuate|return <host>`, does steps 1 to 7 the way `homelab restart` does today.

## What the second host must have

| Need | Number | How it was measured |
|---|---|---|
| RAM | **384 GiB recommended, 320 GiB minimum (est.)** | Running VMs are allocated 256 GiB and resident 249.7 GiB (`/proc/<kvm pid>/status` VmRSS). KSM shares 8,580,521 pages, 32.7 GiB (`/sys/kernel/mm/ksm/pages_sharing`). The host shows 231 GiB used and 36 GiB available (`free -g`). The new host carries the floating VMs (~96 GiB est., with a 16 GiB NFS VM) plus its own workers plus the ZFS ARC. During an R730 reboot its workers must absorb groups 1 to 3 (86.7 GiB of requests). A 256 GiB host does not fit today's 256 GiB of VMs plus host and ARC overhead |
| R730 RAM | unchanged at 272 GiB; it caps growth | During the new host's reboot the R730 carries the floating VMs (~96 GiB) plus its own workers. Growth beyond that needs the second CPU and the B-side DIMMs (sibling note: ~£1,440 plus the CPU for +256 GB) or longer holds |
| Disk | **about 10 TiB usable on SSD (est.)**: for example 6x 3.84 TB in three ZFS mirrors | Live data is ~6.2 TiB: running VM disks 1.7 TiB, block PVCs 0.82 TiB used, NFS 3.65 TiB (`lvs` data% and `df`). During the migration the new host holds all of it, and ZFS wants 20% free. Not counted: 1.15 TiB of LVM PVC snapshots, and 2.7 TiB of disks of the decommissioned TrueNAS VM 9000 (8 LVs, 2,464 GiB on `pve` plus 256 GiB on `ssd`), which can be deleted first |
| NICs | 2x 10GbE (SFP+ or 10GBASE-T) and at least 2x 1GbE | The R730 network daughter card is 4x Broadcom BCM5720 1GbE, so it has no 10GbE (`lspci`, `ethtool`). It needs a dual-port 10GbE card in slot 6 or 7: with one CPU, slots 1 to 4 do not work and the T4 holds slot 5 (`dmidecode -t slot`; Dell [slot guidelines](https://www.dell.com/support/manuals/en-us/poweredge-r730/r730_ompublication/expansion-card-installation-guidelines?guid=guid-48fdcedc-e689-4cb6-a83c-7b9ea4e31449&lang=en-us) and [technical guide](https://i.dell.com/sites/doccontent/shared-content/data-sheets/en/Documents/Dell-PowerEdge-R730-and-R730xd-Technical-Guide-v1-7.pdf)). Connect the two hosts with a direct DAC, no switch |
| Home LAN ports | 1 or 2 ports on the Flint for `vmbr0` (household segment, transit `172.31.255.0/30`, camera VLAN 30 for OPNsense) | memory #20621: the Flint's LAN6-9 ports pass 802.1Q tags, the switch0 ports may drop them. Free port count **not verified** |
| CPU | Intel, with the 2019 Cascade Lake that the sibling note picks | Live migration needs a common CPU model. Every VM is `cpu: host` today (`qm config`). Proxmox says use `host` only with "the same CPU and same microcode version" ([qm docs](https://pve.proxmox.com/pve-docs/chapter-qm.html)). Use `x86-64-v3` ("Intel CPU >= Haswell", same page): the E5-2699 v4 (Broadwell) and Cascade Lake both qualify. Each VM needs one cold restart for the change. Check `aes` inside the guest afterwards, since in-guest LUKS uses it |
| CPU capacity | 48 cores in the sibling pick is ample | R730 52.5% average, 75% p95 of 44 threads over 7 days (sibling note); the survivor carries everything during a window |
| GPU | none required | One T4 stays in the R730. A second GPU only removes the GPU pause |
| BMC | iDRAC 9 or similar | The NAS boot watchdog drives a hung boot through Redfish ([host boot plan](../plans/2026-12-26-host-boot.md)); the new host needs the same |
| Power | on the UPS, dual PSU | Both hosts share the UPS that the power watchdog manages; its runtime with a second ~100-150 W idle server (est., sibling note) is **not verified** |

## Phased plan

Each phase ends in a state you can check. Sizes: S under a session, M one session, L two or three, XL more.

| Phase | Work | Ends when | Size |
|---|---|---|---|
| 0. Prepare | Delete VM 9000's disks and VM 105 if unused. Measure NFS size per top-level directory with an IO-safe method. Settle the decisions below. Fix the doc mismatches listed at the end | the thin pool drops by ~2.7 TiB; the decisions are recorded | S |
| 1. Second host joins | Install Proxmox VE 9.x and a ZFS pool. Fit a 10GbE card in R730 slot 6 (this needs one planned R730 power-off, the last full outage) and cable the DAC and the corosync link. `pvecm create` on the R730, `pvecm add` from the new host (the joining node must hold no guests), QDevice on rpi-sofia. Trunk `vmbr1` over the DAC. All through `playbooks/pve-host.yml` | `pvecm status` shows 3 votes; `iperf3` runs near 10 Gb/s over the DAC; a VLAN 20 test VM on the new host pings `10.0.20.1` | M |
| 2. Spikes, the go/no-go gate | (1) Set `x86-64-v3` on a test VM and live-migrate it both ways. (2) A test PVC on a ZFS StorageClass with `replicate: "true"`: drain its node and record what the plugin does and how long the pod is down. (3) `pvecsictl migrate` of a 1 GiB and a 50 GiB volume between hosts. (4) Live-migrate a VM with a replicated 300 GiB disk and time it | each result written down; (2) or (3) proves a path for block PVs | M |
| 3. CPU type | Set `x86-64-v3` on every VM, one cold restart each, inside a restart window. VM 300 may ask for Windows reactivation (not verified) | `qm config` shows no `cpu: host` | S |
| 4. Floating VMs move | Online migration with `--with-local-disks --targetstorage tank` for the registry, HA 103, VM 300, devvm, OPNsense and `k8s-master`. Each is a full copy, with no downtime. Set up replication back once the R730 has ZFS (Phase 7) | `qm list` on the new host shows them; one R730-only reboot test is not yet possible | M |
| 5. NFS VM | Build the NFS VM on the new host (ZFS data disk, ~5 TiB). Rsync `/srv/nfs` and `/srv/nfs-ssd` while live. Cut over in one planned window with groups 2 to 4 held: final rsync, stop host nfsd, re-create the 95 PVs on the new `nfs_server` stack by stack. Move `nfs-change-tracker` and the Synology push into the VM | every NFS PV names the new address; `showmount -e` on the R730 is empty; the Synology sync runs from the VM | L |
| 6. Workers and block PVs | Create worker VMs on the new host with `zone=<new node>`. Move PVs there with the method Phase 2 proved, a few apps per session. New StorageClasses on ZFS (with `replicate` if spike 2 passed). Add zone spread to the replicated Deployments, and zone anti-affinity to CNPG | the R730 runs only node1 and the workers you keep there; `kubectl get pv` shows both zones | L |
| 7. R730 to ZFS | With the R730's data moved, delete the `pve` and `sas` thin pools, expose the 12TB pair to ZFS, create the pool with the same storage ID, and start replication from the new host for every floating VM. Rewrite `lvm-pvc-snapshot`, `daily-backup` and the disk-wear attribution for ZFS, since attribution keys on `vm-9999-pvc-*` device-mapper names ([Nov research](2026-11-09-block-storage-without-slot-cap.md)) | `pvesr status` is green both ways; the backup chain is green for 3 nights | L |
| 8. Evacuate verb and drills | Write `homelab host evacuate/return`, a runbook and alerts (replication lag, QDevice down, a VM on the wrong host for over 24 h). Drill: reboot the R730, then the new host, with Slack timings | both reboots done; the outage per app is measured and recorded | M |
| 9. Optional | LINSTOR/DRBD for zero-outage block PVs (XL); the 3-master control plane (L); OPNsense CARP (L, needs a wider transit subnet); a second GPU (spend); R730 RAM upgrade (spend) | per item | |

**What can be skipped, and what each skip costs:**

- **Skip Phase 7 (R730 stays LVM).** Every move of the floating VMs to the R730 becomes a full copy, est. 1.5 h for the VMs and 6 h for the NFS VM at HDD speed, and writes ~5 TiB to the R730's HDDs each time. A reboot of the new host needs that copy first. Fine if the new host reboots a few times a year.
- **Skip the zone replication in Phase 6 (full-copy PV moves).** The blip per app grows with its volume size. A 1 GiB volume takes seconds; Prometheus (433 GiB) takes est. 40 min at HDD speed, so give it an accepted monitoring gap instead of moving it.
- **Accept a 5 minute blip for everything stateful.** Hold groups 2 to 4, move all PVs in one batch and release. This is simpler than one-at-a-time and costs the household one short outage per reboot.
- **Skip the QDevice.** Run `pvecm expected 1` on the survivor during each reboot, or live with a read-only `/etc/pve` until the other host is back.

**Write wear.** ZFS replication writes every block on both hosts. Each host's disks then see roughly today's write volume plus copy-on-write overhead (est.). Viktor turned down moving busy volumes to SSD over wear (ADR-0058), so the SSDs in the new host should be enterprise drives with a stated DWPD.

## Decisions for Viktor

| # | Decision | Recommendation |
|---|---|---|
| 1 | How block-volume apps behave during a reboot: blip of minutes (zone replication or `pvecsictl`), or zero outage through LINSTOR/DRBD | **Blip first.** It reuses Proxmox CSI and its LUKS keys; LINSTOR stays a later option if the measured blips bother anyone |
| 2 | Where qnetd runs | **rpi-sofia**, if its storage is healthy; otherwise a ~€60 box (est., needs spend approval) |
| 3 | NFS server address | **A new VLAN 20 address for an NFS VM, PVs re-created through Terraform**, not renumbering the Proxmox host |
| 4 | Which NFS data must survive a reboot | **All of it**, unless Phase 0's measurement shows a large cold set (media, dumps) worth leaving unreplicated on the R730 |
| 5 | Where the floating VMs live normally | **The new host**, for its SSDs |
| 6 | GPU | **Accept a pause** during reboots of the T4 host |
| 7 | New-host RAM | **384 GiB** |
| 8 | New-host storage | **~10 TiB usable enterprise SSD in ZFS mirrors** (spend, quote before buying) |
| 9 | R730 storage rebuild to ZFS | **Yes**, after the R730 is empty in Phase 6 |
| 10 | 10GbE | **Dual-port card in R730 slot 6 plus a direct DAC**, no switch |
| 11 | HA control plane, OPNsense CARP, Proxmox HA | **Defer all three**; live migration covers planned reboots |
| 12 | Hold group 4 during every evacuation | **Yes**, through `homelab restart hold` |
| 13 | The London Island (ADR-0053) | **Keep it**, for site-wide events only; it stops being the plan for host maintenance |

## Repo docs that disagree with the live system

- `.claude/reference/proxmox-inventory.md`: node1 is 40 GiB, not 48 GB (`qm list`, `qm config 201`). The registry VM has 2 disks and a 150 GiB boot disk, not 64G. VM 9000 is listed as decommissioned, but its 9 LVs (2,720 GiB) still sit in the `pve` thin pool, which is 79% full, and on `ssd`.
- `docs/agents/storage-backup.md`: it says `/srv/nfs` is 2 TB in one place and 3 TB in another, and `/srv/nfs-ssd` is 100GB. Live they are 4.0T and 197G (`df -h`). It names the StorageClass `nfs-proxmox`; the live one is `nfs-pve` (`kubectl get sc`).
- `docs/agents/infrastructure.md`: 142GB RAM and nodes node1-4; live 267 GiB and node1-5 (also in the sibling note). It still calls the gateway "pfSense", which ADR-0038 replaced with OPNsense. It says `mysql-standalone` was deleted on 2026-12-26; its PVC is gone, but StatefulSet `dbaas/mysql-standalone` still exists at 0/0 (`kubectl get sts -n dbaas`).
- `docs/plans/2026-05-21-ha-control-plane-design.md`: it plans an apiserver VIP on pfSense HAProxy; the gateway is OPNsense now.
- Sibling note's open question answered: the R730 daughter card is 4x 1GbE BCM5720, with no 10GbE.

## What I could not verify

- How Proxmox CSI's `replicate: "true"` behaves when a pod moves to the replica zone, and whether `pvecsictl migrate` sends only a delta when a replica exists. Both are Phase 2 spikes; the docs do not say.
- Whether Proxmox CSI accepts more than one API URL per region, so that volume operations keep working while the R730's API is down.
- Whether the R730's PERC can expose the 12TB pair as non-RAID disks while `sda` stays a RAID1 virtual disk, and whether its BIOS bifurcates slot 7 for a dual M.2 card.
- Whether Proxmox's replication job carries disks attached to a VM but owned by another VMID. The design avoids depending on it, because workers do not migrate.
- How many free Flint 4 ports pass VLAN tags, and the UPS runtime with a second server.
- NFS size per directory. I did not run `du` on 3.5 TiB, because it saturates the disk that etcd shares (`docs/architecture/devvm-io-guard.md`).
- What `apache2` on the Proxmox host serves.
- The `x86-64-v3` flag set against these two exact CPUs, and Windows 10 reactivation after a CPU model change.
- rpi-sofia's current storage health after the July SD card failure.
- All timings marked est.: migration and copy times, blip lengths, the effort sizes and the RAM for the NFS VM.
