# Storage Architecture

Last updated: 2026-05-24

## Overview

The cluster uses two storage backends: **Proxmox CSI** for database block storage and **Proxmox NFS** for application data.

**Block storage (Proxmox CSI)**: ~69 PVCs for databases and stateful apps use two StorageClasses provisioned from the same `local-lvm` thin pool (sdc, 10.7TB RAID1 HDD):
- **`proxmox-lvm`**: Unencrypted block storage for non-sensitive workloads (~26 PVCs)
- **`proxmox-lvm-encrypted`**: LUKS2-encrypted block storage for all sensitive data (~43 PVCs) — databases, auth, email, password managers, git repos, health data, etc. Uses Argon2id key derivation with passphrase from Vault KV.
- **Both StorageClasses use `reclaimPolicy: Retain`.** Deleting a PVC frees the SCSI-LUN slot (the volume is detached) but **retains the underlying LV** for data safety — the PV goes `Released` and the LV (plus its daily `lvm-pvc-snapshot` snapshots) lingers on the thin pool. Deleting the Released PV too leaves the LV with no PV at all: a **leftover volume**. Since 2026-12-29 `csi-ghost-reconcile` lists every `vm-9999-pvc-*` volume on the Proxmox image storages (`local-lvm`, `sas-lvm`, `ssd`; snapshots left out) and reports the ones no PV names as `csi_leftover_volume`; `CsiLeftoverVolume` (info) fires after 7 days and nothing deletes on its own (`docs/runbooks/proxmox-csi-wedged-attach.md`, "Leftover volumes"). The slot is freed regardless — orphans consume thin-pool space, not LUN slots.

All services storing sensitive data were migrated to `proxmox-lvm-encrypted` on 2026-04-15. This eliminates the previous double-CoW (ZFS + LVM-thin) path and ensures data-at-rest encryption.

**NFS storage (Proxmox host)**: ~100 NFS shares for media libraries (Immich, audiobookshelf, servarr, navidrome), backup targets (`*-backup/` directories), and app data are served directly from the Proxmox host at `192.168.1.127`. Two NFS export roots exist:
- **HDD NFS**: `/srv/nfs` on ext4 LV `pve/nfs-data` (4TB) — bulk media and backup targets
- **SSD NFS**: `/srv/nfs-ssd` on ext4 LV `ssd/nfs-ssd-data` (200GB) — high-performance data (Immich ML)

Three NFS StorageClasses exist, all served by the nfs-csi driver and all `reclaimPolicy: Retain`:

- **`nfs-pve`** — the Proxmox host at `192.168.1.127`. Use this for new volumes.
- **`nfs-synology`** — the Synology NAS at `192.168.1.13`.
- **`nfs-truenas`** — the historical name, also pointing at the Proxmox host. TrueNAS was decommissioned on 2026-04-13, so this name no longer describes where the data is.

`nfs-pve` and `nfs-synology` were added on 2026-08-31 so a volume's class says which server holds it. Both names work, and volumes move across one stack at a time rather than in a single pass: a PVC's `storageClassName` is immutable, so terraform destroys and recreates the PVC to change it.

Counts on 2026-09-03: **67** on `nfs-pve`, **8** on `nfs-truenas`, 1 on `nfs-synology`. They were 15 / 59 / 1 two days earlier, so the bulk moved on 2026-09-02 and 09-03. Any number written here goes stale while the migration runs, so read it live rather than trusting the line:

```bash
kubectl get pv -o jsonpath='{range .items[*]}{.spec.storageClassName}{"\n"}{end}' | sort | uniq -c
```

The six still on `nfs-truenas` are `dbaas/dbaas-mysql-backup-host`, `dbaas/dbaas-postgresql-backup-host`, `headscale/headscale-data-host`, `immich/immich-postgresql-data-host`, `vault/vault-backup-host`, and one unbound 2Gi PV with no `claimRef`. Two of those stacks are Tier 0 (`dbaas`, `vault`), where the destroy-recreate costs a database or Vault restart, so they are worth scheduling rather than sweeping up with the rest. Tracked as `code-yizt`.

Moving a volume copies no data — the PV keeps its `volumeHandle`, server and share. Two things stall the apply if unhandled, both documented in `modules/kubernetes/nfs_volume/main.tf`: the Retain PV keeps the deleted claim's `claimRef` so the new PVC cannot bind until it is cleared, and a Succeeded CronJob pod still holds `kubernetes.io/pvc-protection` so the old PVC stays in `Terminating`.

A third one is quieter and was found on openclaw on 2026-09-03. When the `claimRef` is not cleared, the apply does not fail fast: it sits for about five minutes waiting for the PVC to bind and then errors with `client rate limiter Wait returned an error: context deadline exceeded`. That timed-out create leaves the PVC **tainted** in Terraform state, so the next plan reads `2 to add, 0 to change, 2 to destroy` and the next CI apply of that stack would repeat the whole outage unattended. After clearing the `claimRef` by hand, run `scripts/tg untaint <module>.kubernetes_persistent_volume_claim.this` for each and confirm the plan reports `No changes`.

The workload has to be scaled to 0 for any of this: `pvc-protection` holds the delete open while a pod mounts the volume, and a PVC with a `deletionTimestamp` cannot be un-deleted, so a stack left half-migrated fails at whatever moment its pod next restarts. Fingerprint the data first (`find <mount> -type f | wc -l` and `du -sb <mount>`) and compare after — openclaw came back byte-identical on `/tools` and 7078 files on both sides of `/workspace`.

(A short-lived parallel `nfs-proxmox` StorageClass was removed on 2026-04-25, commit 484b4c71, during the vault NFS-hostile migration.)

**Second block pool (sdd, added 2026-11-03)**: 2x 600 GB 10K SAS (Dell ST600MM0069, 2017, about 65,400 power-on hours each) in bays 6 and 7, as PERC virtual disk `sas` (RAID1, write-back, adaptive read-ahead, 64K stripe, same policies as sdc). On the host it is `sdd`, `wwn-0x6d0946603b92b600327cad9c5059bc29`, holding VG `sas` with thin pool `sas/data` (537.6 GiB, 64K chunks, 2 GiB metadata) and Proxmox storage `sas-lvm`. Two StorageClasses point at it for kept data: `proxmox-lvm-encrypted-sas`, configured like its sdc counterpart, and `proxmox-lvm-sas-cache` for regenerable caches (buildkitd, Renovate). The cache class is unencrypted, reclaim `Delete`, with qemu `discard=on` and the ext4 `discard` mount option, so blocks a cache deletes go back to the thin pool. Without discard a thin LV keeps every block it has written, up to its full size. The encrypted classes have no discard at creation, and proxmox-csi opens LUKS2 without `--allow-discards`; an existing encrypted volume gets all three layers (VolumeAttributesClass `proxmox-discard`, the LUKS2 `allow-discards` header flag, the ext4 `discard` mount option) from `scripts/proxmox-csi-discard-volume.sh`, which every encrypted SAS volume has had since 2026-12-29 (`docs/runbooks/proxmox-csi-discard.md`). The unencrypted Retain class `proxmox-lvm-sas` it replaced had no discard; buildkitd's 40 GB cache grew to a 55.6 GB LV there. A third, `proxmox-lvm-encrypted-sas-scratch`, is the encrypted class with reclaim `Delete`, for throwaway volumes only (today the dbaas restore test's Cluster and the Immich restore test's scratch volume): every other Proxmox class is `Retain`, so a deleted PVC keeps its LV and the pool space until someone removes it on the host.

It exists to take random-I/O load off sdc: over the week to 2026-11-02 sdc averaged 207 reads/s and 351 writes/s on a pair rated for roughly 150-200 random IOPS, with read latency p50 5.7 ms and p99 58 ms. The goal is hourly p99 read latency under 20 ms on both sdc and sdd. The pool was created empty. Which workloads move here is still open; the candidates measured so far are database engines (about 32% of sdc reads in 181 GB), databases plus devvm, and databases plus regenerable caches. The pool suits small, hot volumes and is too small for bulk data such as `nfs-data` or the k8s node root disks.

The 3-2-1 chain is the same as for sdc. `lvm-pvc-snapshot` (`LVM_SNAP_VGS`) and `daily-backup` (`PVC_VGS`) both walk `pve` and `sas`, so a PVC on either pool gets the 3-day snapshots and the nightly file copy to sda, then the Synology. A new pool needs adding to both lists. The dbaas and monitoring namespaces are excluded from snapshots on either pool, since their backups are the dump CronJobs writing to `/srv/nfs`. Alerts: `HDDReadLatencyHigh` and `HDDSaturated` cover `sdc|sdd`, and `SASThinPoolFilling` warns at 85% used. `StorageForecastFull` warns when the trend of `sas/data`, `pve/data`, `/srv/nfs` or `/mnt/backup` fills it within 30 days (`docs/runbooks/proxmox-host.md`, "Storage forecast").

**SSD class (2026-11-03)**: `proxmox-lvm-ssd` provisions on the Samsung 850 EVO (`sdb`, VG `ssd`, Proxmox storage `ssd`, thick LVM). One consumer drive with no mirror and no power-loss protection, outside the snapshot and daily-backup scripts (they walk thin pools only), so it holds only read-heavy, regenerable caches: `android-emulator-sdk`, and until 2026-12-12 the renovate caches, about 20 reads/s taken off sdc. The renovate caches moved to the SAS pool on 2026-12-12 (now `proxmox-lvm-sas-cache`): after their scope grew on 2026-12-08 they wrote about 4 GB a day, and the SSD's 7-day write pace crossed the `DiskSSDWearPace` line (HA Sofia's VM disk, on the same SSD, is in `docs/architecture/home-automation.md`). Never a database, never user data. A writethrough read cache of the devvm root LV ran on it from 2026-12-17 to 2026-12-19; it wrote about 51 GB a day against a 22.6 GB/day budget and Viktor noticed no slowdown in the 60 uncached hours that followed, so it was removed on 2026-12-21 (`docs/runbooks/devvm-t3-data.md`). Nextcloud data (1 read/s) and Prometheus history (1.1 reads/s, 158 GB) were considered and left on sdc: real data, little to gain.

Bay 5 is free. Three 1 TB Seagate ST1000DM003 desktop SATA drives were also available and were left out: desktop drives lack a bounded error-recovery time, so the PERC can drop them from an array during a long retry, and the controller cannot mix SATA and SAS in one virtual disk.

**Backup storage (sda)**: 1.1TB RAID1 SAS disk, VG `backup`, LV `data` (ext4), mounted at `/mnt/backup` on PVE host. Dedicated backup disk for weekly PVC file backups, auto SQLite backups, pfSense backups, and PVE config. NFS data syncs directly to Synology via inotify change tracking (not stored on sda). Independent of live storage (sdc).

**History (2026-04-02)**: iSCSI block volumes migrated from democratic-csi (TrueNAS iSCSI → ZFS → LVM-thin) to Proxmox CSI (direct LVM-thin hotplug). democratic-csi iSCSI driver removed.

**History (2026-04-13)**: TrueNAS (VM 9000, 10.0.10.15) fully decommissioned. NFS storage migrated to the Proxmox host (192.168.1.127). ZFS datasets under `/mnt/main/` and `/mnt/ssd/` moved to ext4 LVs at `/srv/nfs/` and `/srv/nfs-ssd/`. Legacy PVs referencing `/mnt/main/` paths still work (bind-mounted or symlinked on the Proxmox host); new PVs use `/srv/nfs/` and `/srv/nfs-ssd/`. TrueNAS VM still exists in stopped state on PVE pending user decision on deletion.

**History (2026-06-05) — Wave 2 NFS migration + strategy decision**: Decided to **keep proxmox-csi and harden it** (option ① — keeps PVC mobility, £0, no new hardware) rather than re-architect to TopoLVM (pins PVCs to a node) or Longhorn (2× write-amplification on the single shared sdc HDD). See `docs/plans/2026-06-05-block-storage-harden-nfs-design.md`. Migrated 5 non-DB, embedded-DB-free workloads off block to NFS to relieve the per-VM LUN cap: **tandoor** (media, PG-backed), **speedtest** (config, MySQL), **hackmd** (image uploads, MySQL — dropped LUKS for low-sensitivity images), **changedetection** (JSON datastore), **send** (upload blobs, Redis). Freed 5 SCSI-LUN slots (4 on the then-hot node6, 21→16). Each followed the scale-0 → busybox mover (`cp -a`) → swap `claim_name` → delete block PVC pattern. (Phase-1 follow-on 2026-06-05: insta2spotify also migrated — note its reschedule re-pulled a 3.26 GB image, a ~6 min blip; large-image services incur a pull-delay when a migration moves the pod to a fresh node.)

**The "harden" half is now SHIPPED (2026-06-05):**
- **Orphan cleanup** — removed 67 `Released` proxmox PVs + 475 orphan LVs/snapshots (VG `pve` 997 → ~410 LVs; thin pool freed). 1 LV left (`f127a41c`, stuck-open stale qemu fd — harmless, clears on node reboot; do not force `dmsetup remove`).
- **Ghost-loop prevention** — `csi-ghost-reconcile` CronJob (`stacks/proxmox-csi/ghost-reconcile.tf`, every 6 hours since 2026-12-27, was 30 min and before that 15) compares each worker VM's real scsi disks (Proxmox API, scoped CSI token) against k8s VolumeAttachments and safely detaches ghosts (`PUT .../config delete=scsiN`); detection mirrors check #47, with a 60 s re-confirm + per-run cap-5. The same run reports leftover volumes (above). Script: `stacks/proxmox-csi/files/ghost_reconcile.py`, tests beside it. Verified live (66 VAs, 0 ghosts). This closes the doom loop by construction — **beads `code-dfjn` can be retired.**
- **Cap at 28, then lowered to 20 on 2026-11-09.** The 24→28 raise came from the 2026-05-25 eviction-cascade post-mortem, when node1 ran through a 24 cap during evictions on a 6-worker cluster. By November k8s-node4 had packed to 27, inside the 20-23 range where hotplug has failed, so the cap went to 20 ("Capacity model" above). The cascade risk is now covered by headroom, not a high per-node cap: `BlockVolumeHeadroomLow` fires before a one-node-down drain could run out of slots (52 of 80 attached on 2026-11-10).

### Poisoned LUN slots — leaked QEMU throttle objects (2026-08-04)

A **fourth** proxmox-CSI failure mode, distinct from ghost / wedged / LUN-cap and invisible to all three:

Proxmox wraps every disk in a QEMU throttle filter, creating a `throttle-drive-scsiN` object per slot. A detach that removes the *device* but leaves the *block node* behind strands both — and QEMU then rejects **every future attach to that slot**:

```
qm set <vmid> --scsiN ...
  → 400 scsiN: hotplug problem - qmp command 'object-add' failed -
    attempt to add duplicate property 'throttle-drive-scsiN'
```

The orphans are invisible to `qm config`, to `info block`, to `qom-list /machine/peripheral`, and to the guest SCSI table — every layer the existing checks compare agrees. Worse, **proxmox-csi swallows that HTTP 400**: it logs `ControllerPublishVolume: volume published` and k8s fires `SuccessfulAttachVolume`, so the only visible symptom is a pod stuck in `ContainerCreating` on `device /dev/disk/by-id/wwn-0x... is not found`. Because the CSI always allocates the **lowest free LUN**, the poisoned slot is handed out repeatedly — whichever workload attaches next inherits the failure.

Seen live on **k8s-node3 / VM 203 scsi2**, poisoned since the 2026-06-27 aiostreams (`pvc-d83539be`) half-attach and silently breaking every attach that drew that slot for weeks. It surfaced only when `stirling-pdf` — Sablier scale-to-zero, so it re-attaches its RWO PVC on every wake (~daily) — started landing on node3 (10/10 wakes onto node5 worked, 0/3 onto node3).

**Ground truth is the PVE task log**, not the CSI logs: `pvesh get /nodes/pve/tasks --vmid <id> --limit 25 --output-format json` shows the real status of every `qmconfig` call by the CSI token (`csi@pve!csi-token-2026-12`).

**Fix — data-safe, no reboot** (`object_del` alone fails `"in use"`; the block node must go first):

```bash
echo 'drive_del drive-scsiN'           | qm monitor <vmid>
echo 'object_del throttle-drive-scsiN' | qm monitor <vmid>
```

This was first read as a one-off orphan. On 2026-11-02 it turned out to be a repeatable qemu-server 9.2.x detach bug: unplug polls QMP `query-pci` with a 5s timeout before it removes the block node, and when the shared HDD is saturated the poll times out and the node leaks. The CSI's retry then succeeds without cleaning up. Eight failed detaches during that night's upgrade drains left exactly eight poisoned slots (0 failures in 226 detaches the week before). `csi-leak-reconcile` on the PVE host now clears these every 15 minutes; see `docs/runbooks/proxmox-csi-wedged-attach.md`. Detection is now automated: **check #47** compares `qom-list /objects` throttle objects against the VM config (`leaked=N` → FAIL), and **check #50** reports failed CSI `qmconfig` tasks straight from the PVE task log.

## Architecture Diagram

```mermaid
graph TB
    subgraph Proxmox["Proxmox Host (192.168.1.127)"]
        sdc["sdc: 10.7TB RAID1 HDD<br/>VG pve, LV data (thin pool)<br/>~67 proxmox-lvm PVCs<br/>~28 proxmox-lvm-encrypted PVCs"]
        sda["sda: 1.1TB RAID1 SAS<br/>VG backup, LV data (ext4)<br/>/mnt/backup"]
        NFS_HDD["LV pve/nfs-data (4TB ext4)<br/>/srv/nfs<br/>~100 NFS shares<br/>Media + backup targets"]
        NFS_SSD["LV ssd/nfs-ssd-data (200GB ext4)<br/>/srv/nfs-ssd<br/>High-performance data<br/>(Immich ML)"]
        NFS_Exports["NFS Exports<br/>managed by /etc/exports"]
        NFS_HDD --> NFS_Exports
        NFS_SSD --> NFS_Exports
    end

    subgraph K8s["Kubernetes Cluster"]
        CSI_NFS["nfs-csi driver<br/>StorageClasses: nfs-pve, nfs-synology,<br/>nfs-truenas (historical)<br/>soft,timeo=30,retrans=3"]
        CSI_PVE["Proxmox CSI plugin<br/>StorageClass: proxmox-lvm<br/>StorageClass: proxmox-lvm-encrypted"]

        NFS_PV["NFS PersistentVolumes<br/>RWX, ~100 volumes"]
        Block_PV["Block PersistentVolumes<br/>RWO, ~67 PVCs (unencrypted)"]
        Enc_PV["Encrypted Block PVs<br/>RWO, ~28 PVCs (LUKS2)"]

        Pods["Application Pods"]
        DBPods["Database Pods<br/>PostgreSQL CNPG<br/>MySQL InnoDB"]
    end

    NFS_Exports -->|NFS mount| CSI_NFS
    sdc -->|LVM-thin hotplug| CSI_PVE

    CSI_NFS --> NFS_PV
    CSI_PVE --> Block_PV
    CSI_PVE --> Enc_PV

    NFS_PV --> Pods
    Block_PV --> Pods
    Enc_PV --> DBPods

    style Proxmox fill:#e1f5ff
    style K8s fill:#fff4e1
    style NFS_HDD fill:#c8e6c9
    style NFS_SSD fill:#ffe0b2
```

## Components

| Component | Version/Config | Location | Purpose |
|-----------|---------------|----------|---------|
| **Proxmox CSI plugin** | Helm chart `proxmox-csi-plugin` 0.5.17, controller app v0.23.0 (csi-provisioner v6.4.0, csi-resizer v2.3.0, csi-attacher v4.13.0). Renovate bumps the chart. Since 2026-12-26 the node plugin runs the upstream `edge` build pinned by digest, for the stale-path fstrim fix (infra#332), only while the chart ships app v0.23.0; the first v0.23.1 chart drops the override (`local.node_plugin_image` in `stacks/proxmox-csi/modules/proxmox-csi/main.tf`) | Namespace: proxmox-csi | Block storage via LVM-thin hotplug |
| **StorageClass `proxmox-lvm`** | RWO, WaitForFirstConsumer | Cluster-wide | Non-sensitive stateful apps |
| **StorageClass `proxmox-lvm-encrypted`** | RWO, WaitForFirstConsumer, LUKS2 | Cluster-wide | **All sensitive data** (databases, auth, email, passwords, git) |
| Proxmox NFS (HDD) | LV `pve/nfs-data`, 4TB ext4 | 192.168.1.127:/srv/nfs | Bulk NFS data for all services |
| Proxmox NFS (SSD) | LV `ssd/nfs-ssd-data`, 200GB ext4 | 192.168.1.127:/srv/nfs-ssd | High-performance data (Immich ML) |
| nfs-csi | Helm chart | Namespace: nfs-csi | NFS CSI driver |
| StorageClass `nfs-pve` | RWX, soft mount | Cluster-wide | Proxmox host at 192.168.1.127. **Use this for new volumes.** Added 2026-08-31; 67 PVs on 2026-09-03. |
| StorageClass `nfs-synology` | RWX, soft mount | Cluster-wide | Synology NAS at 192.168.1.13. Added 2026-08-31; 1 PV on 2026-09-03. |
| StorageClass `nfs-truenas` | RWX, soft mount | Cluster-wide | **Historical name**, points to the Proxmox host. 8 PVs on 2026-09-03, down from 59 on 09-01, migrating to `nfs-pve` per stack. (Sibling `nfs-proxmox` SC removed 2026-04-25, commit 484b4c71.) |
| TF module `nfs_volume` | `modules/kubernetes/nfs_volume/` | Infra repo | Static NFS PV/PVC factory |
| StorageClass `local-path` | RWO, WaitForFirstConsumer, reclaim Delete, the default class | Cluster-wide, `stacks/local-path` | Node-local volumes under `/opt/local-path-provisioner`. `dell-worker` maps to `/var/lib/state/local-path` on its encrypted State volume, for Twin volume copies in a Maintenance window (ADR-0053). The helper pod tolerates the Opportunistic worker taint so it can run there. |
| openebs-hostpath | Helm chart `localpv-provisioner` 4.6.0 in node-deployment mode: a DaemonSet on the CI nodes, unprivileged, analytics off | Namespace: openebs-hostpath, `stacks/openebs-hostpath` | Makes and deletes `ci-scratch` folders in its own container, so no helper pod starts; local-path starts two per claim. The pod mounts only `/opt/ci-scratch` from the node, at `/host/opt/ci-scratch`: the chart mounts the whole `/`, and a post-renderer (`stacks/openebs-hostpath/files/postrender.sh`) narrows it. The same post-renderer adds `--logtostderr=true`, so klog does not also write and fsync a log file on the CI node's HDD every 5 s. |
| StorageClass `ci-scratch` | RWO, WaitForFirstConsumer, reclaim Delete, no quota | CI nodes only (`allowedTopologies` on `woodpecker.viktorbarzin.me/ci-node=true`) | Woodpecker workspace volumes, nothing else. Folders under `/opt/ci-scratch` on the node's root disk; a `local` PV pinned to the node the first step ran on. |
| ~~TrueNAS VM~~ | **DECOMMISSIONED 2026-04-13** | Was VM 9000 at 10.0.10.15 | Replaced by Proxmox NFS. VM still in stopped state pending deletion. |
| ~~democratic-csi-iscsi~~ | **REMOVED** | Was namespace: iscsi-csi | Replaced by Proxmox CSI (2026-04-02) |
| ~~StorageClass `iscsi-truenas`~~ | **REMOVED** | Was cluster-wide | Replaced by `proxmox-lvm` |

## How It Works

### NFS Storage Flow

1. **Directory creation**: NFS share directories are created under `/srv/nfs/<service>` (HDD) or `/srv/nfs-ssd/<service>` (SSD) on the Proxmox host
2. **Export configuration**: `/etc/exports` on the Proxmox host lists per-directory NFS exports
3. **Terraform module**: Stacks use `modules/kubernetes/nfs_volume/` to declaratively create static PV + PVC pairs:
   ```hcl
   module "nfs_data" {
     source     = "../../modules/kubernetes/nfs_volume"
     name       = "immich-data"
     namespace  = kubernetes_namespace.immich.metadata[0].name
     nfs_server = var.nfs_server  # 192.168.1.127
     nfs_path   = "/srv/nfs/immich"
   }
   ```
4. **Pod mount**: Applications reference PVCs in their deployment specs
5. **Mount options**: All NFS mounts use `soft,timeo=30,retrans=3` (set in StorageClass) to prevent indefinite hangs

**Note**: Some legacy PVs still reference `/mnt/main/<service>` paths. These work via compatibility symlinks/bind-mounts on the Proxmox host. New PVs should use `/srv/nfs/<service>` or `/srv/nfs-ssd/<service>`.

**CRITICAL**: Never use inline `nfs {}` blocks in pod specs — they default to `hard,timeo=600` which causes 10-minute hangs on network issues. Always go through a PVC on one of the NFS StorageClasses — `nfs-pve` for the Proxmox host, `nfs-synology` for the NAS.

### Block Storage Flow (Proxmox CSI) — NEW

1. **PVC creation**: Pod requests a PVC with `storageClass: proxmox-lvm`
2. **CSI provisioning**: Proxmox CSI plugin calls the Proxmox API to create a thin LV in the `local-lvm` storage
3. **SCSI hotplug**: The thin LV is hotplugged as a VirtIO-SCSI disk directly into the K8s node VM
4. **Filesystem**: CSI formats the disk as ext4 and mounts it into the pod
5. **Exclusive access**: RWO only — disk is attached to one VM at a time
6. **Topology**: Nodes are labeled with `topology.kubernetes.io/region=pve` and `zone=pve` for scheduling

**Key advantage**: Single CoW layer (LVM-thin only). No ZFS, no iSCSI network hop, no double-CoW corruption.

**Proxmox API token**: `csi@pve!csi-token-2026-12` (privsep off; it replaced `csi@pve!csi-token` on 2026-12-06), using the `csi@pve` user's CSI role (`VM.Audit VM.Config.Disk Datastore.Allocate Datastore.AllocateSpace Datastore.Audit`). Stored in Vault at `secret/viktor`.

### Encrypted Block Storage Flow (proxmox-lvm-encrypted) — 2026-04-15

1. **PVC creation**: Pod requests a PVC with `storageClass: proxmox-lvm-encrypted`
2. **CSI provisioning**: Same as `proxmox-lvm` — thin LV created in `local-lvm`
3. **LUKS encryption**: CSI node plugin reads the encryption passphrase from K8s Secret `proxmox-csi-encryption` (namespace `kube-system`), formats the disk with LUKS2 (Argon2id key derivation), then creates ext4 on top
4. **Transparent mounting**: Application sees a normal ext4 filesystem — encryption/decryption is handled by dm-crypt in the kernel
5. **Passphrase management**: ExternalSecret syncs passphrase from Vault KV (`secret/viktor/proxmox_csi_encryption_passphrase`) → K8s Secret. Backup key at `/root/.luks-backup-key` on PVE host.

**Services on encrypted storage (2026-04-15 migration):**
vaultwarden, dbaas (mysql+pg+pgadmin), mailserver, nextcloud, forgejo, matrix, n8n, health, hackmd, redis, headscale, frigate, meshcentral, technitium, actualbudget, grampsweb, wealthfolio, monitoring (alertmanager)

**Services migrated later** (post-audit catch-up): paperless-ngx (2026-04-25 — sensitive document scans had been left on plain `proxmox-lvm` by an abandoned attempt; rsync swap cleaned up the orphan and re-did via Terraform). Vault raft cluster (2026-04-25 — all 3 voters migrated from `nfs-proxmox` to `proxmox-lvm-encrypted` after the 2026-04-22 raft-leader-deadlock post-mortem found NFS fsync semantics incompatible with raft consensus log; rolled non-leader-first with force-finalize on the pvc-protection finalizer to avoid pod-recreating on the old PVCs).

**CSI node plugin memory**: Requires 1280Mi limit for LUKS2 Argon2id key derivation (~1GiB). Set via `node.plugin.resources` in Helm values (not `node.resources`).

**Terraform stack**: `stacks/proxmox-csi/` manages both StorageClasses, the ExternalSecrets, and CSI plugin resources. The controller's cluster config (Proxmox API URL and the `csi@pve` token) is the Secret `proxmox-csi/proxmox-csi-config`, rendered by an ExternalSecret from Vault `secret/viktor` (`proxmox_csi_token_id`, `proxmox_csi_token_secret`) and passed to the chart as `existingConfigSecret`, so neither the Helm values nor the state hold the token (ADR-0046). The ghost-reconcile CronJob reads the same token from the ExternalSecret `proxmox-csi/csi-ghost-reconcile-pve`.

### iSCSI Storage Flow (DEPRECATED — replaced 2026-04-02)

> **This section is historical.** All iSCSI PVCs have been migrated to Proxmox CSI (`proxmox-lvm`). The democratic-csi iSCSI driver is pending removal.

1. ~~Zvol creation: democratic-csi creates ZFS zvols under `main/iscsi/<pvc-name>` via SSH commands~~
2. ~~Target setup: TrueNAS iSCSI service exposes zvols as iSCSI LUNs~~
3. ~~Initiator connection: K8s nodes connect via open-iscsi~~

### SQLite on NFS — Why It Fails

SQLite uses `fsync()` to guarantee durability. NFS's soft mount + async semantics break this:
- Soft mount returns success even if data is still in client cache
- Network blips during fsync → incomplete writes → corruption
- WAL mode helps but doesn't eliminate the race

**Solution**: Use Proxmox CSI (`proxmox-lvm`) for any SQLite database (Vaultwarden, plotting-book) or local disk (ephemeral).

### ~~Democratic-CSI Sidecar Resources~~ (HISTORICAL — democratic-csi removed)

> Democratic-csi has been removed along with TrueNAS decommissioning (2026-04). This section is kept for historical reference only.

### Per-VM SCSI-LUN cap (29 block PVCs per K8s node)

**The proxmox-csi-plugin hardcodes a per-VM LUN ceiling at 29.** The plugin
scans `scsi1..scsi29` for a free slot when attaching a PVC
(`pkg/csi/utils.go:662` at v0.22.0: `for lun = 1; lun < 30; lun++`); when the loop exits
without a hit, ControllerPublishVolume returns
`Internal desc = no free lun found`. `CSINode.allocatable.count` is advertised
as `20` for every worker since 2026-11-09 (was `28`), from the node label
`csi.proxmox.sinextra.dev/max-volume-attachments` set by
`local.max_volume_attachments` in `stacks/proxmox-csi/modules/proxmox-csi/main.tf`.

**Capacity model (2026-11-09).** The scheduler's NodeVolumeLimits filter enforces
the 20, so a full node is safe: new volume pods go elsewhere. 20 sits below the
20-23 disks per VM where hotplug has failed. Nothing spreads or rebalances by
volume count: no maintained project does it, and preemption cannot free a slot
because kube-scheduler counts live VolumeAttachments, which a preemption dry run
does not remove (`pkg/scheduler/framework/plugins/nodevolumelimits/csi.go:308-330`
at v1.35.0). The guard is cluster headroom with one node down: alert
`BlockVolumeHeadroomLow` above 80% of `20 x (workers - 1)`, plus
`NodeBlockVolumesOverCap`; memory for one node down is the existing
`ClusterCannotTolerateNonGpuNodeLoss`. Changing the cap
restarts the node-plugin DaemonSet through Terraform so CSINode picks it up.
Rejected spreading designs: `docs/plans/2026-11-09-volume-aware-scheduling-design.md`.
Slot-freeing candidates: `docs/research/2026-11-09-block-volume-db-consolidation.md`.

What this means in practice:
- Each K8s node VM can hold at most 29 block PVCs simultaneously (scsi0 is the
  OS disk).
- Switching `scsihw` from `virtio-scsi-pci` to `virtio-scsi-single` gains
  per-disk iothread isolation but **zero additional capacity** — the cap lives
  in the CSI plugin, not the QEMU device topology. Proxmox itself allows
  `scsi0..scsi30` (31 slots, `$MAX_SCSI_DISKS = 31` in
  `/usr/share/perl5/PVE/QemuServer/Drive.pm`).
- NFS PVCs (`nfs.csi.k8s.io`) are kernel NFS mounts and do not count against
  the SCSI cap. Moving non-DB workloads (config-only, static content,
  regenerable cache, pure upload buckets) to NFS is the simplest relief.
- Symptom when the cap is hit: pods stuck `ContainerCreating` with
  `FailedAttachVolume … no free lun found` event, and the proxmox-csi
  controller hot-loops `ControllerPublishVolume` against the saturated VM.

Levers (in order of leverage-per-effort):
1. **Migrate non-DB workloads off block** to NFS. Pre-flight every candidate
   for embedded DBs (SQLite/LevelDB/RocksDB/H2/BoltDB) — they corrupt on NFS
   due to lock semantics. Wave 1 (2026-05-26) moved 5 services
   (excalidraw, resume, whisper, onlyoffice, f1-stream (now tv)). Wave 2 (2026-06-05)
   moved 5 more (tandoor, speedtest, hackmd, changedetection, send — see
   History "2026-06-05"). Pre-flighted-and-rejected (stay on block): plotting-book
   (SQLite+WAL), stirling-pdf (H2), navidrome/ntfy/uptime-kuma/vaultwarden/
   freshrss/actualbudget (SQLite), rybbit (ClickHouse). **This is the
   chosen long-term strategy (option ①)** — keep proxmox-csi's mobility, shrink
   the block footprint, prevent the ghost loop (`code-dfjn`); not TopoLVM/Longhorn.
2. **Add another K8s worker VM** — each new worker brings up to 29 fresh
   slots; the most durable answer if PVC count keeps growing.
Designs that remove the cap rather than raise it (network attach from the
host, LINSTOR, Mayastor, Longhorn, Ceph) are compared against the wear and
copy-on-write constraints in `docs/research/2026-11-09-block-storage-without-slot-cap.md`.

3. **Patch+fork `sergelogvinov/proxmox-csi-plugin`** to bump the loop bound
   from `< 30` to `< 31` (matches Proxmox `MAX_SCSI_DISKS`). +1 slot per VM.
   File upstream PR. Self-maintained image until merged.

## Configuration

### Key Files

| Path | Purpose |
|------|---------|
| `/etc/exports` (on Proxmox host) | NFS export configuration for all service shares |
| `stacks/proxmox-csi/` | Terraform stack for Proxmox CSI plugin + StorageClass |
| `stacks/nfs-csi/` | NFS CSI driver + StorageClasses (`nfs-pve`, `nfs-synology`, legacy `nfs-truenas`) |
| `stacks/local-path/` | local-path provisioner, StorageClass `local-path` and its `nodePathMap` in ConfigMap `local-path-config` |
| `stacks/openebs-hostpath/` | OpenEBS LocalPV Hostpath DaemonSet and StorageClass `ci-scratch`, for Woodpecker workspaces |
| `modules/kubernetes/nfs_volume/` | Reusable module for static NFS PV/PVC creation |
| `config.tfvars` | Variable `nfs_server = "192.168.1.127"` shared by all stacks |

### Vault Paths

| Path | Contents |
|------|----------|
| `secret/viktor/proxmox_csi_encryption_passphrase` | LUKS2 encryption passphrase for `proxmox-lvm-encrypted` StorageClass |
| ~~`secret/viktor/truenas_ssh_key`~~ | **REMOVED** — was SSH key for democratic-csi SSH driver (TrueNAS decommissioned 2026-04-13) |
| ~~`secret/viktor/truenas_root_password`~~ | **REMOVED** — was TrueNAS root password (TrueNAS decommissioned 2026-04-13) |
| ~~`secret/viktor/truenas_api_key`~~ | **REMOVED** — was TrueNAS API key (TrueNAS decommissioned 2026-04-13) |
| ~~`secret/viktor/truenas_ssh_private_key`~~ | **REMOVED** — was TrueNAS SSH private key (TrueNAS decommissioned 2026-04-13) |

### Terraform Stacks

- **`stacks/proxmox-csi/`**: Deploys Proxmox CSI plugin + `proxmox-lvm` and `proxmox-lvm-encrypted` StorageClasses + ExternalSecret for encryption passphrase + node topology labels
- **`stacks/nfs-csi/`**: Deploys NFS CSI driver + the `nfs-pve`, `nfs-synology` and legacy `nfs-truenas` StorageClasses
- All application stacks reference NFS volumes via `module "nfs_<name>"` calls
- Database PVCs use `storageClass: proxmox-lvm` (CNPG, MySQL Helm VCT, Redis Helm, standalone PVCs)

### NFS Export Management

NFS exports are NOT managed by Terraform. To add a new service:

1. SSH to Proxmox host: `ssh root@192.168.1.127`
2. Create the directory: `mkdir -p /srv/nfs/<service> && chmod 777 /srv/nfs/<service>`
3. Edit `/etc/exports` — add the export entry
4. Reload exports: `exportfs -ra`
5. Verify: `showmount -e 192.168.1.127`

## Decisions & Rationale

### Why NFS for Most Workloads?

- **Simplicity**: No volume provisioning delays, instant mounts
- **RWX support**: Multiple pods can share one volume (Nextcloud, Immich)
- **Good enough**: For SQLite on NFS specifically, we accept the risk for low-value data (logs, caches) but mandate proxmox-lvm for critical DBs

### Why Proxmox CSI for Databases? (formerly iSCSI)

- **ACID guarantees**: Block device + local filesystem = real fsync
- **Performance**: No NFS protocol overhead for random I/O, no network hop (LVM-thin hotplug direct to VM)
- **Tested**: PostgreSQL CNPG and MySQL InnoDB Cluster both run on proxmox-lvm, zero corruption
- **Single CoW layer**: LVM-thin only, no ZFS double-CoW issues

### Why etcd Stays on the Shared HDD (decided 2026-10-19)

etcd's data (`/var/lib/etcd`, 842 MB) is on k8s-master's root disk, the thin LV `pve/vm-200-disk-1` in the `local-lvm` pool on `sdc` (2x 12 TB 7200 rpm, RAID1), which it shares with every VM disk, every PVC and `/srv/nfs`. When other tenants load `sdc`, etcd's WAL fsync p99 rises past 1 s (4.7% of 2-minute windows over the 3 days to 2026-10-19, peaks of 7-8 s), the apiserver slows with it, and clients with short timeouts fail: controllers lose leader election and the CNPG primary's liveness probe times out.

Measured medians in windows with fsync p99 over 1 s, against windows under 0.1 s: guest write await 40.5 ms vs 0.52 ms, etcd's thin LV 19.8 ms vs 0.22 ms, `sdc`'s own write await 19.3 ms vs 0.11 ms, thin-pool metadata reads 91.7 ms vs 13.3 ms. The delay sits in the spindle and controller, so only a different device removes it.

Options researched on 2026-10-19:

| Option | Downtime | Trade-off |
|---|---|---|
| A. Dedicated 16G thick disk for etcd on the `ssd` VG (`qm set 200 --scsi1 ssd:16`, copy `/var/lib/etcd`, mount by UUID) | control plane 1-3 min | moves etcd from RAID1 to one Samsung 850 EVO with no power-loss protection |
| B. Online `qm move-disk 200 scsi0 ssd` | none | same single-SSD exposure for the whole root disk; reverted once on 2026-09-15 |
| C. `promote-to-rt` IO priority for VM 200's cgroup on `sdc` | none | small expected effect: `sdc` queue depth is 256, so the host scheduler has little backlog to reorder |
| D. Two new SSDs as a RAID1 virtual disk in the free bays, then A | control plane 1-3 min | needs a purchase; 3 of 8 LFF bays were free and the PERC creates virtual disks online (bays 6 and 7 hold the SAS pair since 2026-11-03, so 1 is free now) |
| E. Thick LV for etcd on `sdc` | 1-3 min | no gain: `sdc` itself is slow in the bad windows |

Viktor chose to keep etcd on `sdc` and to make the clients more tolerant instead: kube-controller-manager and kube-scheduler run with no leader election, and the CNPG operator, proxmox-csi, kyverno and the tigera-operator run long leader-election renew deadlines, the gpu-operator none (see `docs/agents/known-issues.md`), and the `pg-cluster-v18` liveness probe and isolation check were loosened (see `databases.md`). Traefik's liveness probe allows 2 minutes of failed `/ping` (timeout 5 s x 12) and a `startupProbe` gives a cold start 5 minutes, while readiness stays at one failure so a stalled pod leaves the Service at once (`stacks/traefik/modules/traefik/main.tf`, 2026-12-11: the chart defaults restarted pods that were only waiting on `sdc`). The weekly fstrim on k8s-master, which stalled etcd for 5-12 minutes every Sunday, is off (`docs/agents/nodes.md`). Reducing load on `sdc` remains the lever: large image pulls, Trivy scans of large images, bulk restores and containers thrashing their page cache at a memory limit all show up as etcd latency.

### Why Soft Mount for NFS?

Hard mounts with default `timeo=600` (10 minutes) cause:
- 10-minute pod startup delays if NFS server is unreachable
- `kubectl delete pod` hangs for 10 minutes
- Kernel task hangs blocking node operations

Soft mount (`soft,timeo=30,retrans=3`) trades availability for responsiveness:
- Max 90s hang (30s × 3 retries)
- Operations return EIO after timeout → app can handle error
- Acceptable for non-critical data paths

**Critical paths**: Databases use proxmox-lvm (not NFS), so soft mount never affects data integrity.

### Why the NFS server grants no delegations (decided 2026-10-31)

The Proxmox host runs with `fs.leases-enable = 0` (`/etc/sysctl.d/90-nfsd-no-delegations.conf`, from `playbooks/pve-host.yml`), so nfsd grants no file or directory delegations.

nfsd skips the recall when the change that conflicts with a delegation comes from the client that holds it. Each k8s node is one NFSv4 client, but a node often holds several superblocks of the same export: a pod that mounts a PVC read-only and a pod that mounts it read-write get separate ones. A change made through one superblock does not reach another that holds a delegation, so readers on that node keep their cached view until the delegation is returned.

This showed up twice in tv (then f1-stream): on 2026-10-12 as replaced files served from read delegations on k8s-node5, and in infra#159 as `releases/` listings on k8s-node2 that stayed stale for 15-67 minutes after a TV publish ran on the same node. The second case needed directory delegations, which arrived with the 7.0 kernels on both the server and the nodes. The probe that confirmed it: the node2 Edge took a directory delegation on a test directory, a read-write pod on node2 created and removed entries, and the Edge kept listing the old entries (a removed file as `-?????????`) until the delegation went away; the same change made from node5 showed up on node2 within 1 s.

Without delegations, clients revalidate on their attribute cache timeout (`actimeo`), which is how the mounts were already configured.

## Troubleshooting

### NFS Mount Hangs

**Symptom**: Pod stuck in `ContainerCreating`, `df -h` hangs on NFS mount

**Diagnosis**:
```bash
# On K8s node
mount | grep nfs
showmount -e 192.168.1.127

# Check NFS server (Proxmox host)
ssh root@192.168.1.127
ls -la /srv/nfs/<service>
cat /etc/exports | grep <service>
```

**Fix**:
1. Verify directory exists: `ls /srv/nfs/<service>` (or `/srv/nfs-ssd/<service>`)
2. Verify export: `grep <service> /etc/exports`
3. If missing: add to `/etc/exports` and run `exportfs -ra`
4. Restart NFS server: `systemctl restart nfs-server`

### ~~iSCSI Session Drops~~ (HISTORICAL — iSCSI removed)

> iSCSI was replaced by Proxmox CSI (2026-04-02) and TrueNAS has been decommissioned. This section is kept for historical reference only.

### SQLite Corruption on NFS

**Symptom**: `database disk image is malformed`, checksum errors

**Diagnosis**:
```bash
# In pod
sqlite3 /data/db.sqlite "PRAGMA integrity_check;"
```

**Fix**: Migrate to proxmox-lvm
1. Create proxmox-lvm PVC in Terraform stack
2. Restore from backup to new volume
3. Update deployment to use new PVC
4. Delete old NFS PVC

### Slow NFS Performance

**Symptom**: High latency on file operations, `iostat` shows NFS wait times

**Diagnosis**:
```bash
# On Proxmox host
ssh root@192.168.1.127
iostat -x 5
lvs --reportformat json pve/nfs-data ssd/nfs-ssd-data

# On K8s node
nfsiostat 5
```

**Optimization**:
1. Move hot data to SSD NFS: relocate from `/srv/nfs/<service>` to `/srv/nfs-ssd/<service>` and update PV path
2. Tune NFS mount: add `rsize=1048576,wsize=1048576` to StorageClass `mountOptions`

## Nextcloud as PVE-NFS browser

Both NFS export roots are mounted into the Nextcloud server pod — `/srv/nfs` at `/mnt/pve-nfs` and `/srv/nfs-ssd` at `/mnt/pve-nfs-ssd` — via standard NFS PVs (`nfs_volume` module). No host-level Unix user/group setup; Nextcloud is the sole household-facing surface.

**ACL model — two patterns:**

- **Root browser mounts** (`PVE NFS Pool`, `PVE NFS-SSD Pool`): scoped to NC group `admin`. Used by Viktor for ad-hoc browsing of any cluster NFS state. Other users never see these mounts.
- **Per-archive mounts** (e.g. `/anca-elements` → `/mnt/pve-nfs/anca-elements`): one NC External mount per archive, `applicable_users` set to the archive owners. Users see only the mounts assigned to them. Write/delete access is implicit at the OS level (NC pod writes via `no_root_squash`); deny semantics come from mount visibility — if the mount is not in your list, you cannot reach the path.

**Why mount-level ACL, not Files Access Control**: NC 30/31's workflow engine check classes are `FileName` (basename), `FileMimeType`, `FileSize`, `FileSystemTags`, and `UserGroupMembership`. There is no `FilePath` and no `UserId` check class. Per-(directory, user) rules are not expressible via FAC. Mount-level ACL via `occ files_external:applicable` is the supported primitive and maps cleanly onto the model.

**Manifest**: `kubernetes_config_map_v1.nextcloud_external_storage_manifest` in `stacks/nextcloud/external_storage.tf`. Mount entries reference NC usernames (`admin`, `anca`, `emo` — not display names; admin is Viktor). JSON shape:
```json
{
  "rootMounts": [
    { "mountPoint": "/PVE NFS Pool",     "dataDir": "/mnt/pve-nfs",     "applicableGroup": "admin", "enableSharing": true },
    { "mountPoint": "/PVE NFS-SSD Pool", "dataDir": "/mnt/pve-nfs-ssd", "applicableGroup": "admin", "enableSharing": true }
  ],
  "archiveMounts": [
    { "mountPoint": "/anca-elements", "dataDir": "/mnt/pve-nfs/anca-elements", "applicableUsers": ["anca", "admin"], "applicableGroups": [], "enableSharing": false }
  ]
}
```
A one-shot K8s bootstrap Job applies the manifest idempotently on every `tg apply` via `occ files_external:*`, `occ files_external:applicable`, and `occ files_external:option`. `enableSharing: true` lets admin re-share a subfolder of the mount with another NC user/group/public link; default is `false` (NC's local-backend default).

**Adding a new archive**: drop the directory under `/srv/nfs/<name>/` on PVE, append an `archiveMounts` entry to the manifest, then `scripts/tg apply` the nextcloud stack. See `docs/runbooks/nextcloud-add-archive.md` for the full step-by-step.

**Trade-off**: a compromised NC admin account has destructive reach over the cluster NFS roots (admin sees the root browser mounts). Accepted — Viktor's account is the single high-value target either way. No lateral movement to databases or block PVCs via this path (those are not NFS).

**Backup**: Synology retains a frozen copy of each archive (3-2-1 coverage); the existing `offsite-sync-backup` pipeline (a legacy name for the On-site copy job) provides nightly delta sync from `/srv/nfs/<archive>` → Synology `nfs/`.

## Related

- **Runbooks**:
  - `docs/runbooks/restore-postgresql.md`
  - `docs/runbooks/restore-mysql.md`
  - `docs/runbooks/recover-nfs-mount.md`
  - `docs/runbooks/nextcloud-add-archive.md`
- **Architecture**: `docs/architecture/backup-dr.md` (backup strategy using LVM snapshots and Proxmox host scripts)
- **Reference**: `.claude/reference/service-catalog.md` (which services use NFS vs proxmox-lvm)
