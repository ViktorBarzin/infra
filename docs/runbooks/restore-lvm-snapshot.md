# Runbook: Restore PVC from LVM Thin Snapshot

Last updated: 2026-12-26

## When to Use

- Rolling back a PVC to a previous state after a bad migration, data corruption, or accidental deletion
- Pre-upgrade safety: snapshot before upgrade, restore if upgrade fails
- Fast recovery for data changed within the last 3 days

## Prerequisites

- SSH access to PVE host (192.168.1.127)
- The `lvm-pvc-snapshot` script at `/usr/local/bin/lvm-pvc-snapshot`
- kubectl configured on PVE host (`/root/.kube/config`)

## Snapshot Retention

- **Daily snapshots**: step 4 of the nightly backup chain (`nightly-chain.timer`, 00:00 UTC; `docs/architecture/backup-dr.md`)
- **Retention**: 3 days (older snapshots automatically pruned)
- **Coverage**: All proxmox-lvm PVCs in the `pve` and `sas` volume groups except the `dbaas` and `monitoring` namespaces, the rebuildable caches in `LVM_SNAP_EXCLUDE_PVC_RE`, and, since 2026-12-29, the 13 volumes `scripts/pvc-backup-policy.sh` lists with snapshot `no` (restore those from their own backups, `restore-pvc-from-backup.md`). `lvm-pvc-snapshot selection` on the host shows which volumes a run snapshots and why it leaves one out.
- **Inactive after a boot**: since 2026-12-26 snapshots have autoactivation off, so the host does not activate them at boot (spec 008). A snapshot is active from its creation until the next host boot, then inactive. `lvm-pvc-snapshot restore` activates the snapshot it restores; a manual restore must do it by hand (below). The `lv_active` column of `lvs` shows which are active.

**If you need data older than 3 days**, see "Alternative: Restore from sda Backup" below.

## Procedure

### 1. List Available Snapshots

```bash
ssh root@192.168.1.127 lvm-pvc-snapshot list
```

Output shows all snapshots with their original LV, age, and data divergence percentage.

### 2. Identify the PVC LV Name

Find the LV name for your PVC:

```bash
# From your workstation (with kubectl):
kubectl get pv -o custom-columns='PV:.metadata.name,PVC:.spec.claimRef.name,NS:.spec.claimRef.namespace,HANDLE:.spec.csi.volumeHandle'

# The HANDLE column shows "local-lvm:<lv-name>"
```

### 3. Run the Restore

```bash
ssh root@192.168.1.127
lvm-pvc-snapshot restore <pvc-lv-name> <snapshot-lv-name>
```

The script will:
1. Look up the K8s PV/PVC/workload for the LV
2. Show a dry-run of all actions
3. Ask for confirmation (type `yes`)
4. Scale down the workload (Deployment or StatefulSet)
5. Wait, up to 180 s, until the node's VM releases the LV (`lvs -o lv_device_open` no longer says `open`), then deactivate it. If it cannot, it stops with "still in use, so nothing was swapped" and prints the command that scales the workload back
6. Activate the snapshot LV (`lvchange -ay`), which is inactive after a host boot
7. Rename the current LV to `<name>_pre_restore_<timestamp>`
8. Rename the snapshot LV to the original name
9. Scale the workload back up
10. Wait for pod to become Ready

Step 5 exists since 2026-12-26. Before, the script waited 5 s and swapped even when the LV was still open. In a drill that day the node's VM still held the disk, so the new pod got the old device back, and the script reported "Restore complete!" with nothing restored. Proxmox CSI took 12 to 40 s to release the disk after the pod stopped.

### 4. Verify

```bash
# Check pod is running
kubectl get pods -n <namespace> -l app=<workload>

# Check the application is working correctly
# (service-specific verification)
```

### 5. Clean Up

Once you've verified the restore is correct, remove the pre-restore backup:

```bash
ssh root@192.168.1.127 lvremove -f pve/<original-lv>_pre_restore_<timestamp>
```

## Manual Restore (if script fails)

If the automated restore fails, perform these steps manually:

```bash
# 1. Scale down the workload
kubectl scale deployment/<name> -n <ns> --replicas=0
# or for StatefulSets:
kubectl scale statefulset/<name> -n <ns> --replicas=0

# 2. Wait for pods to terminate
kubectl wait --for=delete pod -l app=<name> -n <ns> --timeout=120s

# 3. SSH to PVE host
ssh root@192.168.1.127

# 4. Verify the node's VM released the LV: lv_device_open must be empty, not "open"
lvs -o lv_name,lv_active,lv_device_open pve | grep <lv-name>

# 5. Activate the snapshot (inactive after a host boot, autoactivation is off)
lvchange -ay pve/<snapshot-lv>

# 6. Rename LVs
lvrename pve <original-lv> <original-lv>_pre_restore_$(date +%Y%m%d_%H%M)
lvrename pve <snapshot-lv> <original-lv>

# 7. Scale back up
kubectl scale deployment/<name> -n <ns> --replicas=1
```

## Database-Specific Notes

- **MySQL InnoDB**: After restore, InnoDB will replay redo logs automatically on startup. Check `SHOW ENGINE INNODB STATUS` for recovery progress.
- **PostgreSQL**: WAL replay happens automatically. Check `pg_is_in_recovery()` and PostgreSQL logs.
- **Redis**: Redis loads `appendonlydir/` on startup (AOF is on), never `dump.rdb`; with no `appendonlydir/` it starts empty. Check `INFO persistence` for load status.

For databases, prefer the app-level backup restore (see `restore-mysql.md`, `restore-postgresql.md`) unless you need a very recent point-in-time that predates the last dump.

## Alternative: Restore from sda Backup

If LVM snapshots are too old or missing (data lost >7 days ago), use the weekly file-level backup on sda:

**Location**: `/mnt/backup/pvc-data/<YYYY-WW>/<namespace>/<pvc-name>/` on PVE host
**Retention**: 4 weekly versions (weeks 0-3)

### Procedure

```bash
# 1. List available backup weeks
ssh root@192.168.1.127
ls -l /mnt/backup/pvc-data/

# 2. Identify the PVC backup directory
ls -l /mnt/backup/pvc-data/2026-14/<namespace>/

# 3. Scale down the workload
kubectl scale deployment/<name> -n <ns> --replicas=0

# 4. Mount the live PVC LV on PVE host
lvchange -ay pve/<pvc-lv-name>
mkdir -p /mnt/restore-temp
mount /dev/pve/<pvc-lv-name> /mnt/restore-temp

# 5. Restore from backup
rsync -avP --delete /mnt/backup/pvc-data/2026-14/<namespace>/<pvc-name>/ /mnt/restore-temp/

# 6. Unmount and scale up
umount /mnt/restore-temp
lvchange -an pve/<pvc-lv-name>
kubectl scale deployment/<name> -n <ns> --replicas=1
```

See `restore-pvc-from-backup.md` for detailed walkthrough.

## Troubleshooting

| Problem | Cause | Fix |
|---------|-------|-----|
| "Another instance is running" | Concurrent snapshot/restore | Wait for timer to finish: `systemctl status lvm-pvc-snapshot.service` |
| Restore stops with "still in use, so nothing was swapped" | The node's VM still holds the disk after 180 s | Check `kubectl get pods -n <ns>` and `lvs -o lv_name,lv_device_open pve/<lv>`. Scale the workload back with the printed command, or wait for the detach and run the restore again |
| Pod stuck in ContainerCreating | Volume not attached to node | `kubectl describe pod` — check events for attach errors |
| No PV found for volume handle | LV name doesn't match any PV | Check `kubectl get pv -o yaml` for the correct volumeHandle format |
