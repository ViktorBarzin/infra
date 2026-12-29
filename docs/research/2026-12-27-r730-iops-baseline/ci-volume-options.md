# CI workspace volumes without helper pods (research, 2026-12-27)

Read-only. Nothing was changed, built or applied. Sources: live cluster reads, Woodpecker source at v3.19.0, v3.21.0 and main, upstream repos and docs (links per section), and the earlier findings in this folder (`ci-waste.md`, `etcd-cuts.md`).

## Starting state (verified live)

- Woodpecker server and all three agents run **v3.19.0** (chart 3.7.5). The two chart agents set no `WOODPECKER_BACKEND_K8S_STORAGE_CLASS`, so they get the default class, `local-path`; the builder agent sets `local-path` explicitly. All three use RWO (`STORAGE_RWX=false`) and a 10G claim.
- local-path-provisioner **v0.0.38**, one Deployment pod (on k8s-node4 now). StorageClass `local-path` is the cluster default, WaitForFirstConsumer, reclaim Delete. The header of `stacks/local-path/main.tf` still says v0.0.31.
- **local-path has two users**: Woodpecker workspaces (3 bound PVs, 4 PVCs at the time of reading) and the Maintenance-window Twin volumes on dell-worker (ADR-0053, only while a window is open). A CI-only StorageClass touches nothing else.
- **Helper pods**: 1,012 in the 24 h audit window (`etcd-cuts.md`, push-era load), about 506/day on the 7-day average (`ci-waste.md`: 253 workflows/day, 2 helpers each). Per pod: about 25-29 etcd writes itemised (pod object, Calico IPAM, events, ResourceQuota) or 49 by regression; 126 guest writes on k8s-master; a floor of 300-500 guest writes on the CI node per pod start. Provisioning is about 5 s of the clone pod's 17 s median start (memory #23004).
- Doc drift: `stacks/woodpecker/main.tf` line 204 says the server's data is on local-path. There is no server PVC (`persistentVolume.enabled: false`).

## What Woodpecker can create

- Each step and each service is its own pod. The workspace has to outlive every pod of the workflow, so it has to be a volume shared across pods.
- `SetupWorkflow` (`pipeline/backend/kubernetes/kubernetes.go`) calls `startVolume` unconditionally, also for `skip_clone` workflows. `mkPersistentVolumeClaim` (`volume.go`) builds a PVC and nothing else. The only settings are `VOLUME_SIZE`, `STORAGE_CLASS` and `STORAGE_RWX`. Named step `volumes:` also become PVC references (`pvcVolumes` in `pod.go`).
- **Same in v3.21.0 (latest release, 2026-11-25) and on main today**: `volume.go` is byte-identical to v3.19.0. Upstream issue [#1594](https://github.com/woodpecker-ci/woodpecker/issues/1594) (configurable volume type, emptyDir) has been open since 2023-03. A maintainer's answer there is that one pod per step rules out emptyDir. Open PR #7784 adds `workspaceMounts` (subPaths of the same PVC), which is not a new volume type.
- **emptyDir and generic ephemeral volumes** live and die with one pod, so the clone would be gone before the next step's pod starts. A generic ephemeral volume would also still provision through local-path, with its helper pods.
- Side finding: **v3.21.0 fixes leak path 1** of the PVC reaper comment. `DestroyWorkflow` now deletes the step pods in parallel, logs pod and service errors, and still deletes the volume. Path 2 (the agent dies holding the task) stays, so the reaper stays.

## local-path has no helper-less mode

In v0.0.39 (`provisioner.go`), `provisionFor` and `deleteFor` both call `createHelperPod` unconditionally. Only reclaim policy Retain skips the teardown pod, and then nothing ever deletes the folder. `setupCommand`/`teardownCommand` only change the binary that runs inside the helper pod. `sharedFileSystemPath` and `storageClassConfigs` use the same helper pod.

## Options

### A. OpenEBS LocalPV Hostpath in node-deployment mode

- [openebs/dynamic-localpv-provisioner](https://github.com/openebs/dynamic-localpv-provisioner). Node-deployment mode came in PR #306, first released in **v4.5.0 (2026-05-20)**; current release v4.6.0 (2026-08-19).
- `localpv.nodeDeployment.enabled: true` renders a DaemonSet instead of the Deployment. Each pod handles only the PVCs whose selected node is its own node (`provisioner.go`: "PVC is scheduled to node X, not this node Y" is ignored). It runs `mkdir -m 0777 -p` and the cleanup script inside its own container through a host `/` mount (`local_volume_manager.go`). In `provisioner_hostpath.go`: `if p.nodeDeployment { createVolumeLocally } else { createInitPod }`, and the same for delete.
- **Helper pods: none.** The PV is a `local` volume with node affinity under WaitForFirstConsumer, so later steps follow the first pod to its node, as they do today.
- **Node writes per pipeline**: mkdir plus `rm -rf` of the workspace, the same as local-path without the two pod starts.
- **Maintenance**: one Helm release and a StorageClass (`basePath` on the root disk, as now), with the DaemonSet limited to the three CI nodes by `nodeSelector`. One more chart to bump. Leader election is off in this mode.
- **Settings it needs**: `analytics.enabled: false` (the default is true, which sends events to Google Analytics and holds a Lease renewed hourly). `localpv.privileged` defaults to true, and is needed only for quota, so it can be false. The host `/` mount is fixed in the template. If the pod stays privileged, its namespace goes on the Kyverno `security_policy_exclude_namespaces` list, like `nfs-csi` and `proxmox-csi`.
- **Cleanup of leaked volumes**: unchanged. Woodpecker or the reaper deletes the PVC, and the DaemonSet pod on that node removes the folder. If that node is down, the delete waits for it.
- **Risk**: the mode is 7 months old. Its bugs so far were quota bugs (we would not turn quota on) and a per-node race, fixed in 4.6.0 (#359, #367). #388 (reschedule when the selected node is gone) is open.
- **Effort**: about half a day. A new stack, `STORAGE_CLASS` on the three agents (`values.yaml` and `builder.tf`), then one pipeline checked end to end.

### B. Static pool: sig-storage-local-static-provisioner

- [kubernetes-sigs/sig-storage-local-static-provisioner](https://github.com/kubernetes-sigs/sig-storage-local-static-provisioner), v2.10.0 (2026-10-08). A DaemonSet finds mount points under a discovery directory and creates a `local` PV for each one. When a PV is Released, the DaemonSet cleans it **in its own process** (`useJobForCleaning: "false"` is the default), deletes the PV and creates it again.
- **Helper pods: none.** The pod mounts only the discovery directory. Its `privileged` setting can be changed.
- **What it needs**: N bind-mounted directories on each CI node, because it ignores plain directories (FAQ "Why I need to bind mount normal directories"). They go in `playbooks/k8s-node-tuning.yml` as fstab entries, which the hourly drift check then covers. It also needs a `kubernetes.io/no-provisioner` WaitForFirstConsumer StorageClass. The pool must hold the concurrent workflows (MAX_WORKFLOWS 2+2+2 = 6) plus leaks, which hold a PV until the reaper's 6 h gate. For example, 6 per node.
- **Node writes**: `rm -rf` of the contents. etcd gets a PV delete and a PV create per pipeline, as it does now.
- **Risk**: an empty pool leaves pipelines Pending, which is a new failure mode. The pool has to follow every change in agent or slot count. A rebuilt node needs the play before it can run CI. Every PV reports the root filesystem's size.
- **Effort**: about a day.

### C. democratic-csi `local-hostpath`

- [democratic-csi](https://github.com/democratic-csi/democratic-csi) v1.1.0 (2026-10-01). A CSI driver with one controller per node (`--node-deployment`) that makes the folders itself, so it starts **no helper pods**. Each node runs the Node.js driver plus the csi-provisioner, snapshotter and registrar sidecars. The chart example turns on storage capacity tracking, which updates CSIStorageCapacity objects up to once a minute per node unless it is turned off. The README describes the driver as "crudely provisions node-local directories". It gives the same result as A with more to run.

### D. TopoLVM or OpenEBS LVM LocalPV

- CSI drivers on LVM. They start **no helper pods**, but every pipeline creates a logical volume and formats a filesystem on it. In the Proxmox CSI trial (2026-12-26 to 27), formatting a 40G ext4 volume wrote about 0.9 GB, about 14,000 writes in its first 25 s. A 10G ext4 volume would be roughly a quarter of that (estimate: inode tables and journal grow with size). Even 0.2 GB is more than 10 times what the two helper pods cost. Each CI node needs a volume group, which means a new Proxmox virtual disk per node. The TopoLVM chart depends on cert-manager, which this cluster does not run. **Rejected.**

### E. kubernetes-csi `csi-driver-host-path`

- Its README: "just a demo implementation and is used for CI testing ... should not be used". **Rejected.**

### F. NFS CSI (already deployed)

- The controller makes and removes the subfolder in its own process (`os.MkdirAll`, `onDelete: delete` by default), so it starts **no helper pods**. RWX also means steps would not need to share a node.
- The costs are larger:
  - `/srv/nfs` is on sdc, the RAID1 HDD that also holds etcd and every node's root disk, so each 70 MB, 3,500-bio clone lands on the same disk over NFS.
  - `nfs-change-tracker` logs every change under `/srv/nfs` and `/srv/nfs-ssd` into the backup chain.
  - The mounts are `soft,timeo=30`, so a host stall becomes an I/O error in the build.
  - NFS on the host must never be restarted.
- **Rejected.**

### G. Proxmox CSI (already deployed, tried 2026-12-26 to 27)

- No helper pods, but about 0.9 GB of writes per pipeline. Its Retain classes left 53 Released PVs in 4 hours. A Delete class would fix the leftover PVs, but every pipeline would still format a volume. **Rejected.**

### H. Reuse one workspace through a Woodpecker setting

- No such setting exists in v3.19.0, v3.21.0 or main. The PVC is created unconditionally in `SetupWorkflow`.

### I. A Kyverno rule that rewrites the workspace volume to hostPath (considered)

- Woodpecker would still create the PVC, and no pod would use it, so it would stay Pending forever. That fires `PVCStuckPending` and writes a WaitForFirstConsumer event every 15 s. Nothing would pin later step pods to the first pod's node; the PV's node affinity does that today. Nothing would delete the folder, so it needs custom code on the nodes. **Rejected.**

## Comparison

| Option | Helper pods | Node writes per pipeline vs local-path | Extra to run | Leaked-volume cleanup | Risk | Effort |
|---|---|---|---|---|---|---|
| local-path (now) | 2 per workflow | baseline: mkdir, rm -rf, 2 pod starts | none | reaper, then teardown pod | known | none |
| **A. OpenEBS hostpath, node mode** | **0** | mkdir, rm -rf; no pod starts | 1 chart, DaemonSet on 3 CI nodes | reaper, then DaemonSet rm -rf | new mode (2026-05), host `/` mount | ~0.5 day |
| B. Static pool (local-static-provisioner) | 0 | rm -rf; no pod starts | 1 chart, bind mounts in node play, pool sizing | reaper, then DaemonSet cleans and recreates the PV | empty pool stalls CI | ~1 day |
| C. democratic-csi local-hostpath | 0 | as A, plus capacity updates unless off | CSI with 4+ containers per node | CSI DeleteVolume | heavier, smaller project | ~1 day |
| D. TopoLVM / LVM LocalPV | 0 | +LV and mkfs: about 0.2 GB est. at 10G ext4 | CSI, a VG disk per node, cert-manager | lvremove | high write cost | 2-3 days |
| F. NFS CSI | 0 | moves workspace IO to sdc over NFS | none (deployed) | controller rm | sdc, backup tracker, soft mounts | small |
| G. Proxmox CSI | 0 | about 0.9 GB measured (40G) | none (deployed) | Retain leaks | measured bad | tried |
| emptyDir, ephemeral, reuse setting | n/a | n/a | n/a | n/a | not possible in Woodpecker 3.19 to main | n/a |

**What removing the helper pods saves** (from the unit costs above, not measured for any option): per workflow, about 600-1,000 CI-node guest writes, 50-100 etcd writes, about 250 k8s-master writes and about 5 s of start time. At 250-500 workflows a day, that is 150k-500k node writes and 12k-50k etcd writes a day.

## Recommendation

**A: OpenEBS LocalPV Hostpath in node-deployment mode, as a CI-only StorageClass on the three CI nodes.** It is the only option that removes the helper pods and keeps local-path's model: a folder per claim made on demand, a local PV pinned to its node, and `rm -rf` on delete. So there is no pool to size and no node config, and the reaper, the clone-step memory requests and the node selector carry over unchanged. local-path stays for the Twin volumes.

Fallback: B, if a long-running pod with the host's `/` mounted is not acceptable. It costs bind mounts in `k8s-node-tuning.yml` and a pool that has to follow the slot count.

Not verified: how node-deployment mode behaves on this cluster. One test pipeline on a CI-only class settles it after approval.
