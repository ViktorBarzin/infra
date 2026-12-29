# Restore etcd

## Prerequisites
- SSH access to `k8s-master` (`wizard@k8s-master`, passwordless sudo) and to the PVE host (`root@192.168.1.127`)
- The offline age identity: Vaultwarden "sops age offline recovery key" (`homelab vault get ... --field password` on the devvm) or `age/offline-identity.txt` in the emergency kit (`restore-full-cluster.md`, "Emergency kit")
- `age` 1.3 or later where you decrypt; the recipient is post-quantum (`age1pq1...`). The devvm has 1.4.0 (`devvm_age_version` in `playbooks/devvm.yml`)
- etcd PKI certs at `/etc/kubernetes/pki/etcd/` on the master

## Backup Location
- Written by CronJob `default/backup-etcd` (`stacks/infra-maintenance`), started each night by the PVE host's nightly chain (`scripts/nightly-chain.sh`; the CronJob's own schedule is suspended). Start one by hand with `kubectl -n default create job --from=cronjob/backup-etcd <name>`.
- Since 2026-12-26 each snapshot is encrypted with age to the offline recipient in `state/age-recipient.txt`, the same one as the `terraform_state` dump. The API server has no encryption provider, so a snapshot holds every Secret, the Vault unseal key included, in plain text. The plaintext exists only in the Job pod's memory-backed `emptyDir`.
- Since the evening of 2026-12-26 the Job compresses each snapshot with gzip before it encrypts it (age output does not compress): about 165 MB on NFS for a 481 MB snapshot, against 503 MB with age alone.
- File name: `etcd-snapshot-YYYYMMDD-HHMMSS.db.gz.age`, time in UTC. The Job's log line `Backup done: <file> (<bytes> bytes)` names the file and gives the snapshot's size before compression and encryption.
- PVE host NFS: `/srv/nfs/etcd-backup/` (PVC `infra-etcd-backup-host` in `default`). The newest snapshot is the newest `etcd-snapshot-*.age` there.
- sda: `/mnt/backup/etcd-backup/` (nfs-mirror, nightly chain).
- Synology: `192.168.1.13:/volume1/Backup/Viki/pve-backup/etcd-backup/` (offsite-sync-backup Step 1, from sda).
- Retention: 7 days on the NFS share (30 until 2026-12-28; the Job prunes after each snapshot with `find -mtime +6`), the same on sda (nfs-mirror deletes what the share deleted); the Synology drops a file at the next full pass.
- Older formats age out with the same 7-day rule, by 2027-01-03 at the latest:
  - `etcd-snapshot-*.db.age` (2026-12-26 only) is age without gzip: in step 2, leave out `gzip -dc`.
  - `etcd-snapshot-*.db` (before 2026-12-26) is plaintext: skip step 2's decrypt and decompress.

## CRITICAL: etcd is the foundation of the cluster
Restoring etcd will reset the entire Kubernetes state to the snapshot time. All objects created after the snapshot will be lost. This is a last-resort operation.

**Only restore etcd if the control plane is completely broken.**

## Restore Procedure

### 1. Identify the snapshot to restore
```bash
ssh root@192.168.1.127 'ls -lt /srv/nfs/etcd-backup/etcd-snapshot-*.age | head -10'
```

### 2. Decrypt and decompress it onto the master
Run this where the identity is (the devvm, or a machine with the emergency
kit). The identity stays there; the plaintext goes straight to the master as a
root-only file and touches no other disk. Decrypt first, then decompress: gzip
is inside the age layer.
```bash
SNAP=etcd-snapshot-YYYYMMDD-HHMMSS.db.gz.age
D=$(mktemp -d); chmod 700 "$D"
# devvm: from Vaultwarden. With the kit: cp age/offline-identity.txt "$D/id.txt"
( umask 077; homelab vault get "sops age offline recovery key" --field password | tr -d '\n' > "$D/id.txt"; echo >> "$D/id.txt" )
age-keygen -y "$D/id.txt" | diff - state/age-recipient.txt && echo "identity matches"   # from the infra repo root
ssh root@192.168.1.127 "cat /srv/nfs/etcd-backup/$SNAP" \
  | age -d -i "$D/id.txt" \
  | gzip -dc \
  | ssh wizard@k8s-master 'sudo sh -c "umask 077; cat > /var/lib/etcd-restore.db"'
rm -rf "$D"
```
If the PVE host's NFS share is gone, read the same file from sda
(`/mnt/backup/etcd-backup/`) or from the Synology path above.

### 3. SSH to the master and check the snapshot
The master has `etcdctl` 3.5 on the host, older than the 3.6 server, and no
`etcdutl`. Run `etcdutl` from the image the etcd static pod runs:
```bash
ssh wizard@k8s-master
ETCD_IMAGE=$(sudo grep -oP 'image: \K\S+' /etc/kubernetes/manifests/etcd.yaml)   # registry.k8s.io/etcd:3.6.6-0 on 2026-12-26
etcdutl() { sudo ctr -n k8s.io run --rm --mount type=bind,src=/var/lib,dst=/var/lib,options=rbind:rw "$ETCD_IMAGE" etcd-restore etcdutl "$@"; }
etcdutl snapshot status /var/lib/etcd-restore.db -w table
```
A good snapshot prints a hash, a revision and about 21,000 keys.

### 4. Stop the API server and etcd
```bash
# Move static pod manifests to stop them
sudo mv /etc/kubernetes/manifests/kube-apiserver.yaml /etc/kubernetes/
sudo mv /etc/kubernetes/manifests/etcd.yaml /etc/kubernetes/

# Wait for pods to stop
sudo crictl ps | grep -E "etcd|apiserver"
```
`ETCD_IMAGE` from step 3 stays set; read it before moving the manifest.

### 5. Back up current etcd data
```bash
sudo mv /var/lib/etcd /var/lib/etcd.bak.$(date +%Y%m%d-%H%M%S)
```

### 6. Restore the snapshot
The name and peer URL match the live etcd flags (`--name=k8s-master`,
`--initial-advertise-peer-urls=https://10.0.20.100:2380`).
```bash
etcdutl snapshot restore /var/lib/etcd-restore.db \
  --data-dir=/var/lib/etcd \
  --name=k8s-master \
  --initial-cluster=k8s-master=https://10.0.20.100:2380 \
  --initial-advertise-peer-urls=https://10.0.20.100:2380
```

### 7. Fix permissions and delete the plaintext
```bash
sudo chown -R root:root /var/lib/etcd
sudo rm -f /var/lib/etcd-restore.db
```

### 8. Restart etcd and API server
```bash
sudo mv /etc/kubernetes/etcd.yaml /etc/kubernetes/manifests/
# Wait for etcd to be ready
sleep 30
sudo mv /etc/kubernetes/kube-apiserver.yaml /etc/kubernetes/manifests/
```

### 9. Verify restoration
```bash
# Check etcd health
sudo ETCDCTL_API=3 etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/healthcheck-client.crt \
  --key=/etc/kubernetes/pki/etcd/healthcheck-client.key \
  endpoint health

# Check cluster status
kubectl get nodes
kubectl get pods -A | head -20
```

### 10. Reconcile state
After etcd restore, some objects may be stale:
```bash
# Re-apply critical infrastructure
cd /path/to/infra
scripts/tg apply stacks/platform

# Check for orphaned resources
kubectl get pods -A | grep -E "Terminating|Error|Unknown"
```

## What has been tested
On 2026-12-26 steps 1 to 3 ran against `etcd-snapshot-20261226-182759.db.age`
(the decrypt on the devvm into tmpfs instead of onto the master, and
`etcdutl` 3.7.5 through podman): 502,485,024 bytes, the snapshot's embedded
SHA-256 matched, `etcdutl snapshot status` read revision 438414298 and 21,017
keys. Steps 4 to 10 were not run on the live master.

On 2026-12-26 the Job's compress-and-encrypt commands ran on the PVE host
against the plaintext `etcd-snapshot-20261226-094704.db` (481,427,488 bytes)
with a throwaway age key: 165,055,367 bytes out, and `age -d | gzip -dc` gave
back a byte-identical file in 4 s.

## Estimated Time
- Decrypt: ~2 minutes for an age-only 500 MB snapshot (128 s on 2026-12-26, read over ssh); a gzip one is a third of the bytes to read
- Snapshot restore: ~10-15 minutes
- Full reconciliation: ~30-60 minutes (depends on drift)
