# Restore MySQL (Standalone)

Last updated: 2026-12-26 (rollback copy `mysql-standalone` deleted, eight unused schemas dropped)

Applies to the `mysql-v26` StatefulSet in the `dbaas` namespace (raw
`kubernetes_stateful_set_v1`, MySQL 26.10.0, on 26.x since 2026-10-15). The
previous 8.4.8 instance, `mysql-standalone`, and its PVC were deleted on
2026-12-26, so there is no rollback copy: this runbook is the only way back.
The historic InnoDB-Cluster recovery flow is gone.

Restoring a dump made by the 8.4 servers into 26.x is a supported logical
upgrade. FLOAT columns in a dump carry only about 6 significant digits (see
the gotchas in `mysql-major-upgrade.md`), so a restore rounds them.

## Prerequisites
- `kubectl` against the cluster
- Root password: `kubectl -n dbaas get secret cluster-secret -o jsonpath='{.data.ROOT_PASSWORD}' | base64 -d`
- A backup dump on NFS at `/srv/nfs/mysql-backup/` (exported via
  `dbaas-mysql-backup-host` PVC inside the cluster)

## Backup Locations

| Location | Purpose | Retention |
|---|---|---|
| `/srv/nfs/mysql-backup/grants_YYYY_MM_DD_HH_MM.sql.gz` | Users and grants (`SHOW CREATE USER` + `SHOW GRANTS`), CronJob `mysql-backup`, started each night by the PVE host's nightly chain (`scripts/nightly-chain.sh`) | 14 days |
| `/srv/nfs/mysql-backup/per-db/<dbname>/dump_*.sql.gz` | Per-DB dumps with routines and events, same job and run | 14 days |
| `/srv/nfs/mysql-backup/archive/<schema>_final_2026-12-26.sql.gz` | Final dumps of the eight schemas dropped on 2026-12-26: wrongmove, crowdsec, crowdsec-metabase, codimd, finance, finance-backup, vikunja, onlyoffice | kept; the rotation prunes only the top level and `per-db/` |
| sda `/mnt/backup/mysql-backup/` | Copy of the share by nfs-mirror, nightly chain | follows the share |
| Synology `192.168.1.13:/volume1/Backup/Viki/pve-backup/mysql-backup/` | On-site copy of sda by offsite-sync-backup Step 1 | follows sda; deletions land at the next full pass |

Latest full dump is ~230MB compressed (~3GB uncompressed). Restore
of a full dump into a fresh MySQL pod takes ~3 minutes.

## Scenario A — Single database restored alongside the others

When one DB is corrupted but MySQL is otherwise fine.

```bash
ROOT_PWD=$(kubectl -n dbaas get secret cluster-secret -o jsonpath='{.data.ROOT_PASSWORD}' | base64 -d)

# List per-db dumps for the affected database. The mysql-v26-0 pod does not
# mount the backup share; read it on the PVE host.
ssh root@192.168.1.127 'ls -lt /srv/nfs/mysql-backup/per-db/<dbname>/'

# Pipe a chosen dump into MySQL (REPLACE existing data in <dbname>):
ssh root@192.168.1.127 'zcat /srv/nfs/mysql-backup/per-db/<dbname>/dump_YYYY_MM_DD_HH_MM.sql.gz' \
  | kubectl -n dbaas exec -i mysql-v26-0 -- sh -c "mysql -uroot -p\"$ROOT_PWD\" <dbname>"

# Restart consumers
kubectl -n <ns> rollout restart deployment
```

## Scenario B — Full disaster: data dictionary corrupt or PVC unsalvageable

This is the path executed on 2026-05-18 when a Keel-driven bump to
`mysql:8.4.9` left the data dictionary half-upgraded and 8.4.8 refused
to start (`Server upgrade of version 80408 is still pending` —
MY-013379). Wipes the PVC and rehydrates from the daily dump.

**Estimated downtime: 25 minutes.** Plan accordingly — Forgejo +
registry + every MySQL app go offline during this.

### B.1 Stop the failing MySQL pod

```bash
kubectl -n dbaas scale statefulset mysql-v26 --replicas=0
```

### B.2 Verify the dump you intend to restore is healthy

```bash
# Pick a run: its grants file and one per-db dump per database share the timestamp
ssh root@192.168.1.127 'ls -la /srv/nfs/mysql-backup/grants_*.sql.gz | tail -5'
ssh root@192.168.1.127 'ls /srv/nfs/mysql-backup/per-db/*/dump_YYYY_MM_DD_HH_MM.sql.gz'
# Sanity-check a header
ssh root@192.168.1.127 'zcat /srv/nfs/mysql-backup/per-db/<dbname>/dump_YYYY_MM_DD_HH_MM.sql.gz | head -20'
# Should show "MySQL dump ... Server version 26.X"
```

### B.3 Pin MySQL image in Terraform (if it auto-bumped)

If the upgrade was triggered by a Keel bump on a floating tag
(`mysql:8.4`), edit `stacks/dbaas/modules/dbaas/main.tf` to pin to a
known-good exact version (`mysql:26.10.0` on `mysql-v26` today).
Commit but don't apply yet.

### B.4 Wipe the corrupted PVC

The PV reclaim policy defaults to **Retain** on
`proxmox-lvm-encrypted` — `kubectl delete pvc` alone leaves the PV
attached to the (corrupted) disk. Flip to `Delete` first so the CSI
driver actually cleans up the underlying LV.

```bash
PV=$(kubectl -n dbaas get pvc data-mysql-v26-0 -o jsonpath='{.spec.volumeName}')
kubectl patch pv "$PV" -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'
kubectl -n dbaas delete pvc data-mysql-v26-0
```

The PV transitions to `Released` then gets cleaned up by the CSI
controller; confirm with `kubectl get pv | grep <PV>` (eventually
disappears).

### B.5 Scale MySQL back up via Terraform

```bash
cd stacks/dbaas && /home/wizard/code/infra/scripts/tg apply
```

This recreates the PVC fresh (5Gi initial; pvc-autoresizer grows it
on demand) and starts a brand-new MySQL pod. The pod initializes an
empty datadir using `MYSQL_ROOT_PASSWORD` from the `cluster-secret`
K8s Secret — ~30s to ready.

### B.6 Restore the full dump via a one-shot Job

```bash
cat <<'YAML' | kubectl apply -f -
apiVersion: batch/v1
kind: Job
metadata:
  name: mysql-restore-$(date +%Y-%m-%d)
  namespace: dbaas
spec:
  ttlSecondsAfterFinished: 3600
  template:
    spec:
      restartPolicy: Never
      containers:
      - name: restore
        image: docker.io/library/mysql:26.10.0
        command: ["bash","-c"]
        args:
        - |
          set -euo pipefail
          # Since 2026-11-03: users and grants first, then every per-DB dump of
          # the same run. (For a dump from before then, pipe the single
          # /backup/dump_<ts>.sql.gz instead.)
          TS=YYYY_MM_DD_HH_MM
          gunzip -c /backup/grants_$TS.sql.gz | \
            mysql -h mysql.dbaas.svc.cluster.local -uroot -p"$MYSQL_ROOT_PASSWORD" --force
          for f in /backup/per-db/*/dump_$TS.sql.gz; do
            db=$(basename "$(dirname "$f")")
            mysql -h mysql.dbaas.svc.cluster.local -uroot -p"$MYSQL_ROOT_PASSWORD" -e "CREATE DATABASE IF NOT EXISTS \`$db\`"
            gunzip -c "$f" | mysql -h mysql.dbaas.svc.cluster.local -uroot -p"$MYSQL_ROOT_PASSWORD" "$db"
          done
          mysql -h mysql.dbaas.svc.cluster.local -uroot -p"$MYSQL_ROOT_PASSWORD" -e 'SHOW DATABASES;'
        env:
        - name: MYSQL_ROOT_PASSWORD
          valueFrom:
            secretKeyRef: { name: cluster-secret, key: ROOT_PASSWORD }
        volumeMounts:
        - { name: backup, mountPath: /backup, readOnly: true }
      volumes:
      - name: backup
        persistentVolumeClaim: { claimName: dbaas-mysql-backup-host, readOnly: true }
YAML
```

Watch progress: `kubectl -n dbaas logs -f job/<name>`. Takes ~3 min
for a 230MB compressed dump.

### B.7 Reset static MySQL users with passwords from Vault

**This step is mandatory.** `mysqldump` restores rows in `mysql.user`
verbatim, including password hashes. But `null_resource.mysql_static_user`
in Terraform writes the **current Vault password** to `forgejo` and
`roundcubemail` — and that current password rarely matches the dump's
hash. The apps will fail auth (forgejo logs `Error 1045 (28000): Access
denied for user 'forgejo'@'...'`) until you reset them.

```bash
FORGEJO_PW=$(vault kv get -field=mysql_forgejo_password secret/viktor)
RC_PW=$(vault kv get -field=mysql_roundcubemail_password secret/viktor)

kubectl -n dbaas exec -i mysql-v26-0 -- bash -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD"' <<SQL
DROP USER IF EXISTS 'forgejo'@'%';
DROP USER IF EXISTS 'roundcubemail'@'%';
CREATE USER 'forgejo'@'%' IDENTIFIED WITH caching_sha2_password BY '$FORGEJO_PW';
CREATE USER 'roundcubemail'@'%' IDENTIFIED WITH caching_sha2_password BY '$RC_PW';
GRANT ALL PRIVILEGES ON \`forgejo\`.* TO 'forgejo'@'%';
GRANT ALL PRIVILEGES ON \`roundcubemail\`.* TO 'roundcubemail'@'%';
FLUSH PRIVILEGES;
SQL
```

`ALTER USER` sometimes hits `ERROR 1396 Operation ALTER USER failed`
on freshly-restored DBs (stale grant-table cache); `DROP USER` +
`CREATE USER` is the reliable form.

Vault-rotated app users (nextcloud, grafana, phpipam, shlink,
speedtest, uptimekuma, etc.) are managed by Vault DB engine and their dump password
already matches the live K8s secret, so they need no manual fixup.

### B.8 Restart MySQL-dependent apps

The dump restore brings MySQL up, but app pods still hold stale
connections (and forgejo has been crash-looping). Roll the
deployments to force fresh connections:

```bash
for ns_app in \
    "forgejo:deploy/forgejo" \
    "nextcloud:deploy/nextcloud" \
    "hackmd:deploy/hackmd" \
    "monitoring:deploy/grafana" \
    "paperless-ngx:deploy/paperless-ngx" \
    "uptime-kuma:deploy/uptime-kuma" \
    "url:deploy/shlink"; do
  ns=${ns_app%%:*}; app=${ns_app##*:}
  kubectl -n "$ns" rollout restart "$app" &
done
wait
```

If any deployments stay stuck in `ImagePullBackOff` (e.g.
`chrome-service`, `freedify`), those rely on the
Forgejo registry — once forgejo is back, just delete their pods to
force a fresh pull:

```bash
kubectl -n chrome-service delete pod --all
kubectl -n freedify delete pod --all
```

### B.9 Verify recovery

```bash
# All workloads ready
kubectl get deploy,sts -A -o json | jq -r '.items[] | select(.spec.replicas != .status.readyReplicas and .spec.replicas > 0) | "\(.metadata.namespace)/\(.metadata.name)"'
# (empty output = healthy)

# Database integrity — table counts per schema
kubectl -n dbaas exec mysql-v26-0 -- mysql -uroot -p"$ROOT_PWD" \
    -e "SELECT table_schema, COUNT(*) FROM information_schema.tables \
        WHERE table_schema NOT IN ('information_schema','performance_schema','sys') \
        GROUP BY table_schema;"

# Forgejo's registry catalog (catches the cascade alert)
kubectl -n monitoring create job --from=cronjob/forgejo-integrity-probe manual-postrestore-$(date +%s)
kubectl -n monitoring logs job/manual-postrestore-<timestamp> --tail=10
# Expect "Probe complete: 0 failures across N repos / M tags / K indexes"

# Cluster-health re-run
bash /home/wizard/code/infra/scripts/cluster_healthcheck.sh --quiet
```

### B.10 Clean up failed CronJob pods from the outage window

```bash
kubectl delete pods -A --field-selector=status.phase=Failed
```

## Why the 8.4.9 upgrade got us — and the version pin

The MySQL 8.4.9 data-dictionary upgrade from 80408 → 80409 stalls
reliably on this hardware. ~24s of writes to `mysql.ibd` and the redo
log, then no further progress, no CPU, no completion. We bumped the
liveness probe to 600s (`initial_delay_seconds`) and still no
progress. Hypothesised root cause: `innodb_io_capacity=100` combined
with `innodb_page_cleaners=1` — the upgrade's spatial-reference-system
flush phase is IO-starved. **Don't retry 8.4.9 without first bumping
IO capacity and pinning a proper maintenance window.**

The 8.4 instance stayed pinned to `mysql:8.4.8` exactly, not the
floating `mysql:8.4` tag, until it became the read-only rollback copy on
2026-10-15; it was deleted on 2026-12-26. The active `mysql-v26` is pinned to `mysql:26.10.0` the same way. Keel no longer manages it; version bumps
arrive as Renovate commits through the CI rails, which run the dbaas
backup CronJobs first (Renovate holds MySQL majors).

## See also
- `docs/runbooks/forgejo-registry-breakglass.md` — companion runbook
  for when the cascade has reached the registry layer.
- Beads `code-eme8` / `code-k40p` — incident tracker entries (closed
  in commit ea475c3d).
