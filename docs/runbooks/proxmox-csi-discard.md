# Proxmox CSI: hand freed space back to the thin pool

A thin LV on `sas/data` or `pve/data` keeps every block its guest has written, up to the volume's full size, unless TRIM reaches LVM. Three layers must pass it:

| Layer | Off by default because | Turned on by |
|---|---|---|
| qemu disk (`discard=on` in the VM config) | the StorageClass has no `discard` or `ssd` parameter, and PV volume attributes are immutable | VolumeAttributesClass `proxmox-discard` on the PVC (`stacks/proxmox-csi`), applied at every attach by the edge controller build |
| dm-crypt (encrypted classes only) | proxmox-csi v0.23.0 opens LUKS2 without `--allow-discards` | the `allow-discards` flag in the LUKS2 header (`cryptsetup refresh --allow-discards --persistent`), read at every later `luksOpen` |
| ext4 | no `discard` mount option, and the nodes' weekly fstrim walks `/etc/fstab` only | PV `spec.mountOptions: ["discard"]`, read at the next stage |

The class `proxmox-lvm-sas-cache` has all three from creation (unencrypted, `discard = "on"`, mount option `discard`).

## Turn it on for an existing encrypted volume

`scripts/proxmox-csi-discard-volume.sh` does every step for the PVCs of one workload, restarts the workload once so the disk is attached again, then runs `fstrim` on the staging mount and prints the LV usage before and after:

```sh
scripts/proxmox-csi-discard-volume.sh <ns> deploy:<name> <pvc>...
scripts/proxmox-csi-discard-volume.sh <ns> sts:<name> <pvc>
scripts/proxmox-csi-discard-volume.sh dbaas cnpg:pg-cluster-v18/<instance pod> <instance pvc>
```

It needs `ssh root@192.168.1.127` (it reads the LUKS key `/root/.luks-backup-key` there and pipes it to `cryptsetup` in the CSI node pod, never to disk) and a volume that is attached. The restart is about 30-60 s of downtime. For a CNPG instance it sets `cnpg.io/reconciliationLoop=disabled` on the Cluster, deletes the pod, waits for the disk to detach and removes the annotation; without the pause the operator recreates the pod before the disk detaches, and the attach keeps its old options. A replica comes back as a replica. A primary does not: once the annotation is gone the operator sees no primary and promotes the replica before the old pod returns, so the run is a failover with a new timeline (on 2026-12-29, about 25 s without a primary), and the new timeline gets a full base backup in Garage. Do replicas first and the primary last.

Check one volume by hand:

- `grep <pv uid> /etc/pve/qemu-server/*.conf` on the host shows `discard=on` and no copy under `[PENDING]`.
- `cryptsetup status <sdX>-encrypted` in the CSI node pod shows `flags: discards`.
- `/proc/mounts` in the workload pod shows `discard` on the mount.

## Gaps

- A new PVC on an encrypted class starts without the LUKS flag and without discard. Run the script on it once it is attached.
- A snapshot made by `lvm-pvc-snapshot` still holds the blocks it shares. The pool gets them back when the snapshot expires (3 days).
- The `pve/data` classes (`proxmox-lvm`, `proxmox-lvm-encrypted`) have none of this yet.
