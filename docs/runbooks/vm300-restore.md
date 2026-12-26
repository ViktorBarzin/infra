# Restore VM 300's app data from restic

VM 300 (the shared Windows machine, 192.168.1.230) backs up its app data every night with restic (ADR-0056, `playbooks/vm300.yml`). This runbook restores files from that backup, onto VM 300 or onto a rebuilt Windows.

## What is in the backup

| Path on VM 300 | What |
|---|---|
| `C:\Program Files (x86)\iVMS-4200 Site` | iVMS-4200: devices, users, settings, its own database |
| `C:\Users\Public\Documents\Paradox Security Systems` | BabyWare: the alarm panel configuration |
| `C:\Program Files\Microsoft SQL Server\MSSQL12.MSSQLSERVER\MSSQL\DATA` | SQL Server data files (Microinvest databases, TRZ), consistent through SQL Server's VSS writer |
| `C:\Users\Emo\AppData\Roaming`, `C:\Users\Valia\AppData\Roaming` | App settings and profiles, Emo's Viber profile included |
| `C:\Users\wizard\AppData\Roaming\ViberPC` | wizard's Viber profile |
| `C:\Users\Emo\.t3` | Emo's Windows T3 state |
| Emo's and Valia's Desktop, Documents, Downloads | Their files |

The lists are `scripts/vm300/backup-include.txt` and `backup-exclude.txt`. Retention: 7 daily, 4 weekly, 12 monthly snapshots.

## Where it is

- **Repository:** `/mnt/backup/vm300-restic/vm300` on the Proxmox host, served by `vm300-rest-server` (restic rest-server, `https://192.168.1.127:8443`, append-only). The nightly chain copies it to the Synology through the sync manifest.
- **Secrets:** Vault `secret/vm300-backup` (`repo_password`, `rest_user`, `rest_password`).
- **On VM 300:** `C:\ProgramData\vm300-backup` holds `restic.exe`, `repository.txt`, `password.txt` and `rest-server.pem`. Only SYSTEM and Administrators can read the folder.

## Restore on VM 300

Run in an elevated PowerShell on VM 300 (`ssh wizard@192.168.1.230` from the devvm).

1. Set up the arguments:

   ```powershell
   $d = 'C:\ProgramData\vm300-backup'
   $r = @('--repository-file', "$d\repository.txt", '--password-file', "$d\password.txt", '--cacert', "$d\rest-server.pem")
   & "$d\restic.exe" @r snapshots
   ```

2. Restore into a scratch folder, never over the live files. Include patterns use restic's path form, `/C/...` with forward slashes:

   ```powershell
   & "$d\restic.exe" @r restore latest --target C:\ProgramData\vm300-restore `
       --include '/C/Users/Public/Documents/Paradox Security Systems'
   ```

   Use a snapshot ID in place of `latest` for an older copy. The files land under `C:\ProgramData\vm300-restore\C\...`.

3. Stop the app that owns the files (for SQL Server: `Stop-Service MSSQLSERVER`), copy the files to their place, start the app again.

4. Delete `C:\ProgramData\vm300-restore`.

## Restore onto a rebuilt Windows

1. Bootstrap SSH: `python3 scripts/vm300-bootstrap.py`. It also creates the `wizard` admin account, with its Vault password, when the account is missing.
2. Apply the playbook. It installs restic and writes the repository files: `ansible-playbook -i playbooks/inventory.ini playbooks/vm300.yml`.
3. Install the apps, then restore as above. Restore an app's data before its first start, so the app does not make a fresh profile.

## Restore from the Proxmox host

From the host, as the repository's owner, with no VM involved:

```sh
runuser -u vm300-rest -- restic -r /mnt/backup/vm300-restic/vm300 \
    --password-file /etc/vm300-rest-server/repo-password snapshots
runuser -u vm300-rest -- restic -r /mnt/backup/vm300-restic/vm300 \
    --password-file /etc/vm300-rest-server/repo-password restore latest --target /tmp/vm300-restore \
    --include '/C/Users/Public/Documents/Paradox Security Systems'
```

## Checks

- Last run: `C:\ProgramData\vm300-backup\backup.log` on VM 300, or the `vm300_backup_*` series in Prometheus (job `vm300`).
- Alerts: `VM300BackupFailing`, `VM300BackupStale`, `VM300ResticPruneFailing`, `VM300ResticPruneStale` (group "VM 300" in `stacks/monitoring`).
- VM 300 cannot delete snapshots: a `restic forget` from it gets HTTP 403. Pruning runs on the host (`vm300-restic-prune.timer`, daily 10:00 UTC).

The first backup, on 2026-12-23, read 13,063 files (3.6 GiB) and stored 1.27 GiB in 16 minutes. A test restore of BabyWare, the SQL data and the iVMS client the same day matched the live files.
