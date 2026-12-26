# Restore Vault (Raft)

Last updated: 2026-12-26 (Vault 2.2.0)

The steps in "Restore into a new Vault with no working token" run in the
recovery drill (`docs/runbooks/recovery-drill.md`), which restores the newest
snapshot on a throwaway VM. The in-cluster steps below are not exercised by it.

## Prerequisites
- `kubectl` access to the cluster
- A Vault token with `sudo` on `sys/storage/raft/snapshot-force`: the devvm admin token (`~/.vault-token`, policy `vault-admin`). Vault keeps no standing root token since 2026-12-06. If no admin token works, see "Vault 2.x: generate-root needs a token" below
- Raft snapshot available on NFS at `192.168.1.127:/srv/nfs/vault-backup/` (PVC `vault-backup-host` in the `vault` namespace)
- The unseal key (single Shamir share, threshold 1; kept in the `vault-unseal-key` K8s Secret, and in the emergency kit, `vault/unseal-key.txt`: `docs/runbooks/restore-full-cluster.md`, "Emergency kit")

## Backup Location
- Written by CronJob `vault/vault-raft-backup` (`stacks/vault`): it logs in through Kubernetes auth (role `vault-raft-backup`) and runs `vault operator raft snapshot save`.
- Schedule: Sundays only. The PVE host's nightly chain (`scripts/nightly-chain.sh`, 00:00 UTC) starts every CronJob annotated `backup.viktorbarzin.me/nightly-chain=sunday` on Sundays, after the night's DB dumps, so the snapshot lands at about 00:40 UTC. The CronJob's own schedule (`0 2 * * 0`) is suspended and never fires. Start one by hand with `kubectl -n vault create job --from=cronjob/vault-raft-backup <name>`.
- File name: `vault-raft-YYYYMMDD-HHMMSS.db`, time in UTC.
- PVE host NFS: `/srv/nfs/vault-backup/` (PVC `vault-backup-host` in `vault`). The newest snapshot is the last `vault-raft-*.db` in name order.
- sda: `/mnt/backup/vault-backup/` (nfs-mirror, nightly chain).
- Synology: `192.168.1.13:/volume1/Backup/Viki/pve-backup/vault-backup/` (offsite-sync-backup Step 1, from sda).
- Retention: 30 days on the NFS share (`find -mtime +30 -delete` in the job), the same on sda (nfs-mirror deletes what the share deleted); the Synology drops a file at the next full pass.

## CRITICAL: Vault is a dependency for many services
Vault provides secrets to the entire cluster via ESO (External Secrets Operator). A Vault outage affects:
- All ExternalSecrets (43 secrets + 9 DB-creds secrets)
- Vault DB engine password rotation
- K8s credentials engine
- CI/CD secret sync

**Priority: Restore Vault before any other service (except etcd).**

## Restore Procedure

### 1. Identify the snapshot to restore
```bash
# List available snapshots
ls -lt /srv/nfs/vault-backup/vault-raft-*.db | head -10   # on the PVE host 192.168.1.127
```

### 2. Restore Raft snapshot
```bash
# Admin token (devvm: ~/.vault-token, policy vault-admin)
VAULT_TOKEN=$(cat ~/.vault-token)

# Port-forward to Vault
kubectl port-forward svc/vault-active -n vault 8200:8200 &

# Restore the snapshot (this will overwrite current state)
export VAULT_ADDR=http://127.0.0.1:8200
export VAULT_TOKEN
vault operator raft snapshot restore -force /path/to/vault-raft-YYYYMMDD-HHMMSS.db
```

A snapshot taken before 2026-12-06 still holds the root token that was revoked that day (accessor `W7nklWFmQByUtt7RmF2PTkjQ`). After restoring one, revoke it again: `vault token revoke -accessor W7nklWFmQByUtt7RmF2PTkjQ`.

### 3. Unseal Vault (if sealed after restore)

Unsealing is automatic. The seal config is a single Shamir share (shares=1,
threshold=1), and every Vault pod runs an `auto-unseal` sidecar that checks
`vault status` every 10 s and runs `vault operator unseal` with the key from the
`vault-unseal-key` K8s Secret (key `unseal-key`) whenever the pod is sealed. A
pod that restarts after the restore unseals itself within about 10 s; its
sidecar logs `Vault is sealed, unsealing...` once:

```bash
kubectl logs -n vault vault-0 -c auto-unseal | tail -3
```

Manual fallback, only if the sidecar is not running or the Secret is missing:

```bash
vault status            # Sealed: true
vault operator unseal   # prompts for the one key: the emergency kit's vault/unseal-key.txt
```

`sys/unseal` needs no token in Vault 2.x either, so the sidecar and the manual
fallback work the same as on 1.x. Without a terminal, send the key in a
request body: `vault operator unseal -` (key on stdin) fails on 2.2.0 with
`'key' must be a valid hex or base64 string` even for a good key.

```bash
jq -Rn '{key: input}' <unseal-key.txt | curl -s -X PUT --data @- "$VAULT_ADDR/v1/sys/unseal" | jq .sealed
```

### 4. Verify restoration
```bash
# Check Vault health
vault status

# Check raft peers
vault operator raft list-peers

# Verify key secrets exist
vault kv get secret/viktor
vault kv list secret/

# Check DB engine
vault list database/roles

# Check K8s engine
vault list kubernetes/roles
```

### 5. Trigger ESO refresh
After Vault restore, ExternalSecrets may need a refresh:
```bash
# Restart ESO to force re-sync
kubectl rollout restart deployment -n external-secrets

# Check ExternalSecret status
kubectl get externalsecrets -A | grep -v "SecretSynced"
```

## Alternative: Restore from sda Backup

If the Proxmox host NFS mount is unavailable but the PVE host itself is accessible:

```bash
# 1. SSH to PVE host
ssh root@192.168.1.127

# 2. Find the latest snapshot
ls -lt /mnt/backup/vault-backup/

# 3. Copy snapshot to a location accessible from cluster
# Port-forward to Vault and restore
kubectl port-forward svc/vault-active -n vault 8200:8200 &
export VAULT_ADDR=http://127.0.0.1:8200
export VAULT_TOKEN=$(cat ~/.vault-token)   # admin token, run from the devvm

# Copy snapshot from PVE host to local workstation, then restore
scp root@192.168.1.127:/mnt/backup/vault-backup/vault-raft-YYYYMMDD-HHMMSS.db ./
vault operator raft snapshot restore -force ./vault-raft-YYYYMMDD-HHMMSS.db
```

## Alternative: Restore from Synology (if PVE host is down)

If the PVE host itself is unavailable:

```bash
# 1. SSH to Synology NAS
ssh Administrator@192.168.1.13

# 2. Navigate to backup directory
cd /volume1/Backup/Viki/pve-backup/vault-backup/

# 3. Copy snapshot to local workstation
scp Administrator@192.168.1.13:/volume1/Backup/Viki/pve-backup/vault-backup/vault-raft-YYYYMMDD-HHMMSS.db ./

# 4. Restore via port-forward (same as above)
```

## Full Vault Rebuild (from zero)
If Vault needs to be rebuilt from scratch:
1. Comment out data sources + OIDC config in `stacks/vault/main.tf`
2. Apply Helm release: `scripts/tg apply -target=helm_release.vault stacks/vault`
3. Initialize with a single share, which is what the auto-unseal sidecar expects:
   `vault operator init -key-shares=1 -key-threshold=1`
4. Store the unseal key where the sidecar reads it:
   `kubectl create secret generic vault-unseal-key -n vault --from-literal=unseal-key=<key>`.
   The pods unseal themselves within about 10 s (or run `vault operator unseal <key>`).
5. Restore raft snapshot (step 2 above). The snapshot carries the old cluster's
   keyring and root token, so after the restore Vault unseals only with the old
   unseal key and accepts the old root token, not the ones `init` printed. Put
   the old key into `vault-unseal-key` (same key name) so the sidecar can unseal
   restarted pods.
6. The backup CronJob needs no token Secret: it logs in through Kubernetes auth (role `vault-raft-backup`), which the snapshot restores with the rest of Vault
7. Populate `secret/vault` with OIDC credentials
8. Uncomment data sources + OIDC
9. Re-apply: `scripts/tg apply stacks/vault`

## Restore into a new Vault with no working token

Use this when the cluster's Vault is gone and no token survives, or to check a
snapshot away from production. The recovery drill runs exactly these steps.
The restored Vault keeps its database secrets engine, which rotates static
roles on its schedule, so a copy that can reach the live Postgres changes the
live passwords. Run it where nothing in production answers, or as the
production Vault.

1. Start Vault 2.2.0 with raft storage and an empty data directory. The
   snapshot carries the file audit device at `/vault/audit/vault-audit.log`,
   and Vault fails closed when it cannot open it, so create `/vault/audit`
   first.
2. Initialise a new one-key cluster and unseal it with its own key:
   `vault operator init -key-shares=1 -key-threshold=1 -format=json`. Keep the
   printed key and root token for the next step only.
3. Restore with that root token:
   `VAULT_TOKEN=<new root token> vault operator raft snapshot restore -force vault-raft-YYYYMMDD-HHMMSS.db`.
   The new key and token stop working: the snapshot's keyring replaces them,
   and Vault seals.
4. Unseal with the live key, the emergency kit's `vault/unseal-key.txt`
   (manual fallback in step 3 above). Vault becomes active with all the
   snapshot's data, as a one-node raft cluster.
5. Make a root token with the unseal key: "Vault 2.x: generate-root needs a
   token" below.

### Vault 2.x: generate-root needs a token

From Vault 2.0, `sys/generate-root` and `sys/rekey` (`vault operator
generate-root`, `vault operator rekey`) need a Vault token as well as the unseal
key; without one, `generate-root -init` returns 403 permission denied. If any
token with `sudo` on `sys/generate-root` works (the devvm admin token, policy
`vault-admin`), use it. With none, let the unseal key alone mint the token for
a few minutes. Vault reloads `enable_unauthenticated_access` on SIGHUP, so this
needs no restart:

```bash
# 1. Allow it: add the line to the server's config file, then reload.
echo 'enable_unauthenticated_access = ["generate-root"]' >> <config file>
kill -HUP <vault server pid>

# 2. Start, give the key, decode. -init prints the nonce and the OTP.
vault operator generate-root -init -format=json > gen.json
tr -d '[:space:]' < unseal-key.txt |
  vault operator generate-root -nonce="$(jq -r .nonce gen.json)" -format=json - |
  jq -r .encoded_token |
  vault operator generate-root -decode=- -otp="$(jq -r .otp gen.json)" -format=json |
  jq -r .token            # the root token
rm gen.json

# 3. Close it again: remove the line and reload. generate-root -init without a
#    token returns 403 again.
sed -i '/^enable_unauthenticated_access/d' <config file>
kill -HUP <vault server pid>
```

Revoke the root token when the work is done (`vault token revoke -self`).

In the cluster, the config file is `/tmp/storageconfig.hcl` in the `vault`
container: the chart's start command copies it there from the ConfigMap, the
container user `vault` may write it, and the server runs as a child of PID 1, so
signal it by name. Do it on the active pod and point the CLI at that pod
(`kubectl -n vault port-forward svc/vault-active 8200:8200`). The change ends
with the pod, so no ConfigMap edit and no Terraform drift:

```bash
POD=$(kubectl -n vault get pod -l vault-active=true -o name)
kubectl -n vault exec "$POD" -c vault -- sh -c \
  'echo "enable_unauthenticated_access = [\"generate-root\"]" >> /tmp/storageconfig.hcl && kill -HUP $(pidof vault)'
# ... generate-root as above, then:
kubectl -n vault exec "$POD" -c vault -- sh -c \
  'sed -i "/^enable_unauthenticated_access/d" /tmp/storageconfig.hcl && kill -HUP $(pidof vault)'
```

The drill checks the standalone steps; the in-pod variant has not run against
the cluster.

## Estimated Time
- Snapshot restore + unseal: ~10 minutes
- Full rebuild: ~30-45 minutes
- In the recovery drill, a new one-node Vault, the snapshot restore, the
  unseal and a new root token take about 90 seconds.
