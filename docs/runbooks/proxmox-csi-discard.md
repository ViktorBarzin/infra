# Proxmox CSI: hand freed space back to the thin pool

A thin LV on `sas/data` or `pve/data` keeps every block its guest has written, up to the volume's full size, unless TRIM reaches LVM. Three layers must pass it:

| Layer | New volume | Existing volume made before its class had discard |
|---|---|---|
| qemu disk (`discard=on` in the VM config) | StorageClass parameter `discard = "on"` | VolumeAttributesClass `proxmox-discard` on the PVC (`stacks/proxmox-csi`), applied at every attach by the edge controller build; PV volume attributes are immutable |
| dm-crypt (encrypted classes only) | not set: proxmox-csi v0.23.0 opens LUKS2 without `--allow-discards` (upstream PR [#731](https://github.com/sergelogvinov/proxmox-csi-plugin/pull/731)) | the `allow-discards` flag in the LUKS2 header (`cryptsetup refresh --allow-discards --persistent`), read at every later `luksOpen` |
| ext4 | StorageClass `mountOptions: ["discard"]` | PV `spec.mountOptions: ["discard"]`, read at the next stage; the nodes' weekly fstrim walks `/etc/fstab` only |

Every thin-pool class (`proxmox-lvm`, `proxmox-lvm-encrypted`, `proxmox-lvm-encrypted-sas`, `proxmox-lvm-encrypted-sas-scratch`, `proxmox-lvm-encrypted-sas-scratch-capped`, `proxmox-lvm-sas-cache`, and `verify-proxmox-lvm` in `stacks/verify`) has the qemu and ext4 layers. `proxmox-lvm-ssd` gets qemu discard from `ssd = true`. StorageClass parameters are immutable: to change one, run `kubectl delete storageclass <name>` right before `homelab tf apply proxmox-csi`. Existing PVs keep working, and a PVC created in the gap waits until the class is back.

## Turn it on for an existing volume, or a new encrypted one

`scripts/proxmox-csi-discard-volume.sh` does every step for the PVCs of one workload. It restarts the workload once so the disk is attached again, then runs `fstrim` on the staging mount and prints the LV usage before and after:

```sh
scripts/proxmox-csi-discard-volume.sh <ns> deploy:<name> <pvc>...
scripts/proxmox-csi-discard-volume.sh <ns> sts:<name> <pvc>
scripts/proxmox-csi-discard-volume.sh vault pod:vault-2 audit-vault-2 data-vault-2
scripts/proxmox-csi-discard-volume.sh dbaas cnpg:pg-cluster-v18/<instance pod> <instance pvc>
scripts/proxmox-csi-discard-volume.sh <ns> none:- <pvc>...
```

It needs `ssh root@192.168.1.127`. For an attached encrypted volume it reads the LUKS key `/root/.luks-backup-key` there and pipes it to `cryptsetup` in the CSI node pod, never to disk. Each restart is about 30-60 s of downtime.

- `sts:` scales the StatefulSet to 0 and back, so use it only for one-replica sets.
- `pod:` restarts one pod of a StatefulSet that must keep its other pods (Vault). It taints the pod's node `discard-retrofit=<pod>:NoSchedule`, deletes the pod, waits until the disks leave that node and removes the taint once the pod is Ready elsewhere. Pod anti-affinity must leave a free node.
- `none:` is for volumes attached nowhere. It sets the flags only: for an encrypted one it opens and closes the LUKS header on the host with `--persistent`. proxmox-csi refuses to modify a detached volume (`NotFound: volume is not published`), and the resizer retries. The class therefore lands at the next attach, and qemu discard comes at the attach after that.
- `cnpg:` sets `cnpg.io/reconciliationLoop=disabled` on the Cluster, deletes the pod, waits for the disk to detach and removes the annotation. Without the pause the operator recreates the pod before the disk detaches, and the attach keeps its old options. A replica comes back as a replica. A primary does not: once the annotation is gone, the operator sees no primary and promotes the replica before the old pod returns. That run is a failover with a new timeline (on 2026-12-29, about 25 s without a primary), and the new timeline gets a full base backup in Garage. Do replicas first and the primary last.

A CronJob that mounts the same PVC can hold the disk attached after the workload scales to 0. The script then waits until that job ends.

Check one volume by hand:

- `grep <pv uid> /etc/pve/qemu-server/*.conf` on the host shows `discard=on` and no copy under `[PENDING]`.
- `cryptsetup status <sdX>-encrypted` in the CSI node pod shows `flags: discards`.
- `/proc/mounts` in the workload pod shows `discard` on the mount.

## Gaps

- A new PVC on an encrypted class starts without the LUKS flag until upstream PR #731 ships in the image we run. Until then, run the script on it once it is attached.
- A snapshot made by `lvm-pvc-snapshot` still holds the blocks it shares. The pool gets them back when the snapshot expires (3 days).
