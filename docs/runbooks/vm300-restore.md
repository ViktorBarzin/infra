# Restore the shared Windows machine's app data from restic

The shared Windows machine at 192.168.1.230 backs up its app data every night with restic (ADR-0056, `playbooks/vm300.yml`). The machine is VM 301 (Windows Server 2025, `WINSRV`, called `WINSRV-EVAL` until the evening of 2026-12-29) since 2026-12-29; before that it was VM 300 (Windows 10, `WIN10Pro-DS32`), whose snapshots stay in the same repository under that host name. This runbook restores files from that backup, onto the machine or onto a rebuilt Windows. Its last sections copy the user profiles and Viber to a new Windows machine, as done at the switch from VM 300 to VM 301.

## Roll back a change with a snapshot

Every change made by code to VM 301 takes a Proxmox snapshot before and after it (`scripts/pve-vm-snapshot`): a `stacks/winsrv` apply that changes something (hooks in its `terragrunt.hcl`) and every run of `playbooks/vm300.yml` that is not `--check`. They are named `auto-before-<UTC time>` and `auto-after-<UTC time>`, the description says which change and commit (`unknown` when the playbook runs from an export with no `.git`), and the newest 6 are kept. Snapshots taken by hand are never pruned. A failed snapshot stops the change.

A snapshot is on the VM's own disk. It undoes a change that broke the machine in place, such as an update that stops it booting. It does not survive a destroy of the VM, which `destroy = false` in `stacks/winsrv/main.tf` guards against, and it is not a backup: for lost files use the restic backup below.

On the Proxmox host, as root:

```sh
qm listsnapshot 301                   # pick the auto-before-* of the change to undo
qm rollback 301 auto-before-<time>    # the VM goes back to that moment, RAM state excluded
qm start 301                          # a rollback leaves the VM stopped
```

A rollback discards everything written since the snapshot, including people's files and Viber messages on the machine, so tell its users first.

## What is in the backup

| Path on the machine | What |
|---|---|
| `C:\Program Files (x86)\iVMS-4200 Site` | iVMS-4200's program files |
| `C:\Users\Public\iVMS-4200 Site\UserData` | iVMS-4200's database: devices, persons, users, events. `Log`, `Dump` and `Temp` are left out (since 2026-12-26) |
| `C:\Users\Public\Documents\Paradox Security Systems` | BabyWare: the alarm panel configuration |
| `C:\Program Files (x86)\Paradox Security Systems\BabyWare\Data.cfg` | BabyWare: which data folder it opens (since 2026-12-26) |
| `C:\Program Files\Microsoft SQL Server\MSSQL12.MSSQLSERVER\MSSQL\DATA` | VM 300's snapshots only (to 2026-12-29): SQL Server data files (Microinvest databases, TRZ), consistent through SQL Server's VSS writer. SQL Server did not move to VM 301 |
| `C:\Users\Emo\AppData\Roaming`, `C:\Users\Valia\AppData\Roaming` | App settings and profiles, Emo's Viber profile included |
| `C:\Users\wizard\AppData\Roaming\ViberPC` | wizard's Viber profile |
| `C:\Users\Emo\.t3` | Emo's Windows T3 state |
| Emo's and Valia's Desktop, Documents, Downloads | Their files |

The lists are `scripts/vm300/backup-include.txt` and `backup-exclude.txt`. Retention: 7 daily, 4 weekly, 12 monthly snapshots.

## Where it is

- **Repository:** `/mnt/backup/vm300-restic/vm300` on the Proxmox host, served by `vm300-rest-server` (restic rest-server, `https://192.168.1.127:8443`, append-only). The nightly chain copies it to the Synology through the sync manifest.
- **Secrets:** Vault `secret/vm300-backup` (`repo_password`, `rest_user`, `rest_password`).
- **On the machine:** `C:\ProgramData\vm300-backup` holds `restic.exe`, `repository.txt`, `password.txt` and `rest-server.pem`. Only SYSTEM and Administrators can read the folder.

## Restore on the machine

Run in an elevated PowerShell on the machine (`ssh wizard@192.168.1.230` from the devvm).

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

   Use a snapshot ID in place of `latest` for an older copy; `--host WIN10Pro-DS32` picks VM 300's last snapshot, `1921c1bd` of 2026-12-29. The files land under `C:\ProgramData\vm300-restore\C\...`.

3. Stop the app that owns the files (for SQL Server: `Stop-Service MSSQLSERVER`), copy the files to their place, start the app again.

4. Delete `C:\ProgramData\vm300-restore`.

## Restore onto a rebuilt Windows

1. Bootstrap SSH: `python3 scripts/vm300-bootstrap.py --vmid 301`. It also creates the `wizard` admin account, with its Vault password, when the account is missing.
2. Apply the playbook. It installs restic and writes the repository files: `ansible-playbook -i playbooks/inventory.ini playbooks/vm300.yml`.
3. Install the apps, then restore as above. Restore an app's data before its first start, so the app does not make a fresh profile.
4. Restart Windows once. The playbook sets the language for non-Unicode programs to Bulgarian (code page 1251), which BabyWare and other non-Unicode programs read only at boot. Until the restart, `--check` reports `Machine | language for non-Unicode programs (Bulgarian)` as changed, because `win_region` compares the locale Windows booted with, and the nightly drift check raises `VM300Drift`.
5. Run the backup once, `Start-ScheduledTask -TaskPath '\vm300\' -TaskName backup`, so `VM300BackupStale` does not fire. This first run has no parent snapshot, so restic reads every backed-up file (3.8 GiB, 15 minutes on 2026-12-30), and on the host's HDD mirror the Windows T3 servers stopped answering until it ended. Later runs read only changed files.

### Create the Windows VM in Terraform

A new Windows VM on the Proxmox host (as VM 301, `stacks/winsrv`) uses the `proxmoxbpg` provider. Copy the disk and agent settings below, not those of a Linux VM stack such as `stacks/ha-fleet-sim`. Windows Setup has no fault in these settings; the Linux ones made it hang.

- **System disk:** a plain SATA disk, as on VM 300 and VM 301: `interface = "sata3"`, `datastore_id = "local-lvm"`, a `size`, and nothing else. Setup has the SATA driver built in. Do not set `discard`, `ssd` or a `speed {}` block (I/O caps). With them, Setup writes the partition table and then stays at "Searching for disks"; `diskpart` hangs too. This happens on virtio-scsi as well. Setting the I/O limit to 0 on the running VM does not release it.
- **Install media:** the provider allows one `cdrom` block, the Windows ISO. Give extra media through `kvm_arguments`: VM 301 puts the answer file and the guest tools on a FAT image attached as `usb-storage` on its own `qemu-xhci` controller. Do not add more CDs on the SATA controller; Setup hangs the same way. `kvm_arguments` needs the provider to sign in as `root@pam` (password in `secret/ha-fleet-sim`, `pve_root_password`); an API token cannot set QEMU args.
- **Boot:** `bios = "seabios"`. On an empty disk the CD then boots with no "press any key" prompt, which OVMF shows.
- **Answer file:** `/IMAGE/NAME` in `autounattend.xml` is the WIM image name, such as `Windows Server 2025 SERVERSTANDARD` (Desktop Experience), not the name Setup shows.
- **Guest agent off at create.** With `agent { enabled = true }` the provider waits for the agent on create and on every refresh, and the agent exists only after Windows installs the guest tools at first logon, 20 to 30 minutes later. The apply holds the state lock all that time. It ignores Ctrl-C until `agent.timeout`, and a second Ctrl-C drops the VM from the state. Create the VM with `agent { enabled = false }`. After the install, check the agent from the Proxmox host with `qm guest cmd <vmid> ping` (no output and exit code 0 means it answers). Then set `enabled = true` and apply again. Proxmox adds the agent channel only when the VM starts again, so plan a restart (see the last point). VM 301 was created with the agent on and a 45-minute timeout, before this was known.
- **Watching the install:** read the screen with `screendump /tmp/<name>.ppm` in `qm monitor <vmid>` on the Proxmox host (wait about 6 seconds before you close the monitor), or use the guest agent once it answers. Do not type with `qm sendkey`: it drops characters.
- **Changes that restart the VM:** the provider shuts the VM down to apply a change of cores or memory. If Windows has a staged update (`C:\Windows\WinSxS\pending.xml` exists), it installs the update during that shutdown, which can take 30 minutes or more. Let Windows finish its update restart before such an apply, and never kill a Proxmox shutdown task: Proxmox then stops QEMU hard, and an update cut off halfway left VM 301 unable to boot.

## iVMS-4200 and BabyWare on another Windows

These steps moved both apps to VM 301 on 2026-12-26 with their data. Copy data into place with `robocopy /E /COPY:DAT /DCOPY:DAT`, so the files take their permissions from the target folder and no SIDs from the old machine come along.

**iVMS-4200**

1. In Emo's session, run `C:\ProgramData\vm300-installers\iVMS-4200V3.14.1.4_E.exe` and keep the default features. Clear "Launch Client" on the last page. The installer also installs Web Components 3.0.8.34 and starts the iVMS server. Web Components need the 32-bit Visual C++ 2010 runtime, which the playbook installs first; without it their setup stops with "RegSvr32 failed with exit code 0x3" on `WebVideoActiveX.ocx` (install the runtime, then Retry). It does not install LocalServiceComponents, Hikvision's browser plugin. VM 300 has 1.0.0.82 from a separate install of 2026-10-19 whose installer was not kept; the playbook unpacks VM 300's installed folder from `LocalServiceComponents-1.0.0.82.zip` in the installer cache.
2. Stop iVMS before you copy data: `WatchDog.exe` first, then the `iVMS-4200.*` processes and `nginx.exe`.
3. Copy `C:\Users\Public\iVMS-4200 Site\UserData` from the backup, or from the old machine, to the same path. The backup has it since 2026-12-26, without `Log` (1.4 GB on VM 300), `Dump` and `Temp`, which can stay behind. The program files from the backup are not needed.
4. Start iVMS as `scripts/vm300/ivms-start.ps1` does: the server first, then the client. The client shows its login page once, because Auto-Login does not carry over to another machine. Sign in as `admin` with Vault `secret/emo/ivms-vm300-admin` (not `secret/emo/ivms-admin`, which was the cluster copy) and tick Auto-Login. Later starts log in by themselves. The first sign-in after the client starts can fail with `Login error!` (code `1-3` in `UserData\Log\Framework.S\Framework.S.txt`) although the password is right. Sign in again: the client fetches a new sign-in key (`users/preinfo`) after each failure, and the second attempt signed in on both VM 300 and VM 301. A wrong password returns code `1-452` instead. Do not reset the password for a `1-3`.

**BabyWare**

1. In Emo's session, run `C:\ProgramData\vm300-installers\Babyware_v5.6.68_Setup.exe`. Choose the Standalone database and clear "Run Babyware" on the last page. Do not use `/S`: it skips the uninstall entry, names the Start menu shortcuts wrongly and installs the `NEWare_Database_16001` service, which VM 300 does not have.
2. Copy `C:\Users\Public\Documents\Paradox Security Systems` from the backup to the same path.
3. Copy `C:\Program Files (x86)\Paradox Security Systems\BabyWare\Data.cfg` from the backup (in it since 2026-12-26) or from the old machine. Each install writes a new data folder GUID there, and BabyWare opens the database of the GUID it names; VM 300's is `{BB20520F-D031-466C-8209-8BCA9C0FD136}`. Delete the empty data folder of the new GUID, and point the Start menu shortcut "vBabyWare Data folder" at the restored one.
4. BabyWare asks for its operator login (user `Admin`) at every start, on VM 300 too.

## Restore from the Proxmox host

From the host, as the repository's owner, with no VM involved:

```sh
runuser -u vm300-rest -- restic -r /mnt/backup/vm300-restic/vm300 \
    --password-file /etc/vm300-rest-server/repo-password snapshots
runuser -u vm300-rest -- restic -r /mnt/backup/vm300-restic/vm300 \
    --password-file /etc/vm300-rest-server/repo-password restore latest --target /tmp/vm300-restore \
    --include '/C/Users/Public/Documents/Paradox Security Systems'
```

## SQL Server and TRZ Pro

Microinvest TRZ Pro 2.00.051 (Valia's payroll program) keeps its data in SQL Server. VM 300 runs SQL Server 2014 Express, which TRZ's installer put there. `playbooks/vm300.yml` can install SQL Server 2022 Express on a new machine and set it up as VM 300's: default instance `MSSQLSERVER`, collation `Cyrillic_General_CI_AS`, TCP 1433, no SQL Browser, mixed-mode sign-in, `sa` disabled, the Administrators group sysadmin. VM 301 skips SQL Server and TRZ (`vm300_installs_skip` in `playbooks/group_vars/vm301.yml`).

What TRZ reads:

| What | Where |
|---|---|
| Server `localhost`, SQL login `Micro`, its password (encrypted), database `TRZPro_default` | `C:\ProgramData\Microinvest\TRZ Pro\TRZ Pro.config` |
| The list of company databases (name, company, version; no server name) | database `MicroinvestDatabasesCatalog`, table `MicroinvestDatabases` |
| Payroll data, TRZ's own users and settings | database `TRZPro_default` |
| Install path and values bound to the machine (DPAPI) | `HKLM\SOFTWARE\WOW6432Node\Microinvest\TRZ Pro`, written by the installer; do not copy them |

`Micro` is a SQL login and a sysadmin. Its password is TRZ's built-in default; Vault `secret/vm300-trz` has it (`sql_password`) with the login's SID (`sql_sid`). Both databases belong to `Micro`.

To move the databases to a new SQL Server:

1. Restore the data files to a scratch folder on the Proxmox host (as in "Restore from the Proxmox host", with `--include '/C/Program Files/Microsoft SQL Server/MSSQL12.MSSQLSERVER/MSSQL/DATA'`). Copy `MicroinvestDatabasesCatalog.mdf`, `MicroinvestDatabasesCatalog_log.ldf`, `TRZPro_default.mdf` and `TRZPro_default_log.ldf` to the new machine.
2. Copy them into `C:\Program Files\Microsoft SQL Server\MSSQL16.MSSQLSERVER\MSSQL\DATA` with `Copy-Item`, so they take that folder's permissions.
3. Create the login with its old SID, so the databases' `dbo` maps to it, then attach. In `sqlcmd -S lpc:. -E` on the new machine:

   ```sql
   CREATE LOGIN [Micro] WITH PASSWORD = N'<sql_password>', SID = <sql_sid>,
       DEFAULT_DATABASE = [master], CHECK_POLICY = OFF, CHECK_EXPIRATION = OFF;
   ALTER SERVER ROLE [sysadmin] ADD MEMBER [Micro];
   CREATE DATABASE [MicroinvestDatabasesCatalog] ON
       (FILENAME = N'<DATA>\MicroinvestDatabasesCatalog.mdf'), (FILENAME = N'<DATA>\MicroinvestDatabasesCatalog_log.ldf') FOR ATTACH;
   CREATE DATABASE [TRZPro_default] ON
       (FILENAME = N'<DATA>\TRZPro_default.mdf'), (FILENAME = N'<DATA>\TRZPro_default_log.ldf') FOR ATTACH;
   ALTER AUTHORIZATION ON DATABASE::[MicroinvestDatabasesCatalog] TO [Micro];
   ALTER AUTHORIZATION ON DATABASE::[TRZPro_default] TO [Micro];
   ```

   The attach upgrades the files to SQL Server 2022's format. SQL Server 2014 cannot open them after that. The compatibility level stays 120. SQL Server 2022 setup creates the `BUILTIN\Users` login itself.
4. Check: `EXEC sp_change_users_login 'Report'` in each database returns no rows.
5. Install TRZ Pro: run `Setup_TRZPro_x64.exe` (in `/mnt/backup/vm300-installers`) as an administrator in a Remote Desktop session. Choose Bulgarian and "workstation", which does not install SQL Server, and clear the firewall box (the playbook owns the 1433 rule). The installer adds the SAP Crystal Reports runtime and SQL Server Native Client. At the type page, "Инсталиране" takes the defaults: `C:\Program Files (x86)\Microinvest\TRZ Pro`, the `Micro` login. Do not start TRZ from the last page.
6. Copy `TRZ Pro.config` and `ControlsState.xml` from the old machine's `C:\ProgramData\Microinvest\TRZ Pro` to the same folder. TRZ then opens `TRZPro_default` with no setup questions.

TRZ checks for updates when it starts, and it offers newer versions on a "Нови версии" tab. Its licence agreement ties a registration to the computer's configuration. On VM 301 TRZ starts with the notice that this copy is not officially registered; Help, Licensing ("Помощ", "Лицензиране") registers it with a key from Microinvest.

## Checks

- Last run: `C:\ProgramData\vm300-backup\backup.log` on VM 300, or the `vm300_backup_*` series in Prometheus (job `vm300`).
- Alerts: `VM300BackupFailing`, `VM300BackupStale`, `VM300ResticPruneFailing`, `VM300ResticPruneStale` (group "VM 300" in `stacks/monitoring`).
- VM 300 cannot delete snapshots: a `restic forget` from it gets HTTP 403. Pruning runs on the host (`vm300-restic-prune.timer`, daily 10:00 UTC). It removes stale locks first (`restic unlock`, never `--remove-all`), so a restic run on the VM that was killed or cut off by a shutdown no longer blocks it.

The first backup, on 2026-12-23, read 13,063 files (3.6 GiB) and stored 1.27 GiB in 16 minutes. A test restore of BabyWare, the SQL data and the iVMS client the same day matched the live files.

## Copy the user profiles to a new Windows

This copies `C:\Users\wizard`, `C:\Users\Emo` and `C:\Users\Valia` from an old Windows machine to a new one, with each user's own registry settings, so apps open with the same files and settings. It moved them from VM 300 to VM 301 (then `WINSRV-EVAL` at `10.0.10.100` on VLAN 10): rehearsed on 2026-12-26, run again at the switch on 2026-12-29 (plan `docs/plans/2026-12-26-vm300-to-server-2025.md`, step 9). The accounts must already exist on the new machine and each must have signed in once, so it has its own profile folder and `NTUSER.DAT`. A second run copies only what changed and deletes what the old machine deleted. Below, VM 300 is the old machine and VM 301 the new one.

### What moves

| Part | How | Left out, and why |
|---|---|---|
| Files | robocopy on VM 300 reads a VSS shadow copy and writes to `\\<new machine>\C$\Users\<user>` with `/MIR /COPY:DAT /DCOPY:DAT /XJ /B`. Files get the new account's inherited permissions, not VM 300's | registry hive files; `AppData\Local\Temp`; Viber (`ViberPC`, `AppData\Local\Viber*`, `viber-relay`); `OneDrive` (Emo's holds cloud placeholders, which OneDrive downloads again after sign-in); `AppData\Local\Packages` and `Comms` (Store app state, bound to the OS's own app packages); Windows caches bound to the machine (`WebCache`, `INetCache`, `Explorer`, `Notifications`, `Caches`, `Shell`, `WinX`, `WindowsApps` and the rest of the script's list); DPAPI key material (`Protect`, `Credentials`, `Vault`, `Crypto`, `TokenBroker`), which cannot work under a new account SID and would overwrite the new account's own keys; six Windows default shortcuts such as `File Explorer.lnk`, so each OS keeps its own set; caches that apps rebuild (`Cache`, `Code Cache`, `GPUCache`, `Service Worker` and the other names in the script, wherever they are) and `AppData\Local\uv`; the Android SDK and emulator (`AppData\Local\Android`, `.android`, `AndroidStudio*`, unused since January 2024); uv's tools and Python and the Claude Code binary (`AppData\Roaming\uv`, `.local\bin`, `.local\share\claude`), which `scripts/windows-t3-deploy.py setup` installs fresh; and each user's own leftovers given with `-Skip` (wizard's old installers on the Desktop and in Downloads, Viktor 2026-12-29) |
| Registry | `reg export` of the user's `Software`, `Environment`, `Control Panel`, `Keyboard Layout`, `Console`, `Network`, `AppEvents` and `EUDC`, filtered, then `reg import` into the new user's hive | `Software\Classes` (a separate hive); policies; Active Setup and Windows Installer state; sign-in token stores (`IdentityCRL`, `AuthCookies`, `NGC`); certificate stores; OneDrive; Start and taskbar layout (`CloudStore`, `Taskband`, `StuckRects3`, `StartPage*`); file and browser defaults (`UserChoice`: the hash includes the SID, so Windows would reset them); printers; `Winlogon` (it records the OS build); mounted volume GUIDs; every key or value that mentions Viber. `Printers`, `System` and `Volatile Environment` are not exported |

### Sign-ins after the copy

DPAPI binds a Windows secret to the account SID and its password-derived master key. The new accounts have new SIDs, so every DPAPI secret stays behind, even where the password is the same. Plain files move and keep working.

| App | Users | Survives | Why |
|---|---|---|---|
| Chrome and Edge saved passwords and cookies | all | no | `Local State` keys are DPAPI and app-bound encrypted |
| Chrome Google sign-in | Emo | no; one sign-in restores it | the token is in the same encrypted store; sync is on, so passwords and bookmarks come back |
| Edge Microsoft sign-in | Emo, Valia | no; one sign-in restores it | as above; sync is on for both |
| Windows Credential Manager | all | no | DPAPI blobs, left out |
| OneDrive | wizard, Emo | no | token in Credential Manager; OneDrive downloads the folder again after sign-in |
| Git (`credential.helper store`) | wizard, Emo | yes | plain `.git-credentials` |
| Windows T3 (`.t3`) | wizard, Emo | yes | plain files, no DPAPI header. The new machine's T3 then has VM 300's identity; that is harmless while the `t3-windows` routes point at 192.168.1.230 |
| immich-go | wizard | yes | plain `immich-go.json` with the API key |
| adb and the Android emulator | wizard | left out | not used since January 2024; Viktor chose not to move them (2026-12-29) |
| Bambu Studio | wizard | unknown | `BambuNetworkEngine.conf` is encrypted by Bambu's network plugin, not by DPAPI; test it once Bambu Studio is installed |
| Claude Code | wizard, Emo | nothing to carry | neither profile has a credentials file |
| iVMS-4200, BabyWare, Microinvest TRZ | Emo, Valia | not in the profile | their logins and settings are in their install folders, `C:\Users\Public`, `C:\ProgramData` and SQL Server |
| Viber | wizard, Emo | left out of this copy | it moves separately, with "Move Viber to a new Windows" below |

### Steps

Run from the devvm. A pull from VM 301 cannot read other users' files: over the network Windows takes admin rights away from a local account (remote UAC; `LocalAccountTokenFilterPolicy` is unset on both machines). So VM 300 pushes, signed in to the share as VM 301's built-in `Administrator` (Vault `secret/winsrv`, `administrator_password`), which keeps its admin rights.

1. `presence claim vm301:profiles --purpose "..."`. Sign everyone out of VM 301: `quser` must list none of the three. A signed-in user's apps hold files open, the T3 logon task among them, and a loaded hive cannot be loaded again.
2. On VM 300, take one shadow copy and link it. Write down its ID for step 7:

   ```powershell
   $r = Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{Volume='C:\'; Context='ClientAccessible'}
   $s = Get-CimInstance Win32_ShadowCopy | ? ID -eq $r.ShadowID
   cmd /c mklink /d C:\Windows\Temp\p300vss "$($s.DeviceObject)\"
   $s.ID
   ```

3. Save the copy script below as `C:\Windows\Temp\profile-copy.ps1` on VM 300 and run it per user. For wizard add `-Skip` with his leftovers, separated by `;`: `Desktop\android-studio-2023.1.1.27-windows.exe;Desktop\telstory-converter.exe;Desktop\USBip-0.9.7.4-x64-release.exe;Desktop\storytel-audiobooks-and-ebooks.apk;Desktop\meshagent64-sofia.exe;Desktop\immich-go_Windows_x86_64.zip;Downloads\virtio-win-0.1.285.iso;Downloads\ffmpeg-6.1.1-essentials_build;Downloads\ffmpeg-6.1.1-essentials_build.zip;Downloads\node-v21.2.0-x64.msi`. With these exclusions his copy is 11,800 files and 3.2 GB, down from 69,000 files and 15.8 GB. The password goes in on stdin, so it is in no command line. On a second run, run `-Mode List` first: its `*EXTRA` lines are what `/MIR` will delete on VM 301.

   ```sh
   vault kv get -field=administrator_password secret/winsrv | ssh wizard@192.168.1.230 \
     'powershell -NoProfile -ExecutionPolicy Bypass -File C:\Windows\Temp\profile-copy.ps1 -Src C:\Windows\Temp\p300vss\Users\Emo -Dst \\10.0.10.100\C$\Users\Emo -Mode Copy'
   ```

   VM 300, VM 301 and the devvm share the host's `pve` disk. On 2026-12-27, 4 threads pushed the disk to 35 MB/s read and 47 MB/s write and raised an etcd slow-commit alert. Use `-Ipg 8` for a gentle copy: robocopy then runs one thread (it refuses `/IPG` with `/MT`) and waits 8 ms after each 64 KB block, which caps a big file at about 7 MB/s. `-Threads` (default 16) sets the threads when there is no `-Ipg`. Small files are bound by latency anyway: with 2 threads, Emo's 3.2 GB took 26 minutes.

   SMB credentials belong to one logon session, and each SSH login is a new session, so the script maps the share every time. `Get-SmbConnection` also lists other sessions' connections; testing it instead of mapping leads to "Access is denied".

4. On VM 301, run the owner script below per user. The copy creates files owned by `BUILTIN\Administrators`; on VM 300 the user owned them. The script changes only those, because Windows gives a few profile files to `SYSTEM` on purpose.
5. Registry, per user:
   - Export on VM 300: `reg export "HKU\<old SID>\<subtree>" C:\Windows\Temp\p300reg\<user>-<subtree>.reg /y` for each subtree in the table, while the user is signed in there. For a signed-out user, copy `NTUSER.DAT`, `ntuser.dat.LOG1` and `ntuser.dat.LOG2` from the shadow to VM 301, `reg load HKU\p300_<user>` the copy there and export from it, so VM 300's registry is not touched.
   - Filter on the devvm with the filter script below: `regfilter.py import-<user>.reg <old root> <new root> <old SID> <new SID> <user>-*.reg`. The new root is `p301_<user>`, or the new SID for a user whose hive is loaded.
   - Import on VM 301. Signed out: copy `C:\Users\<user>\NTUSER.DAT` aside as a backup, `reg load HKU\p301_<user> C:\Users\<user>\NTUSER.DAT`, `reg import import-<user>.reg`, `reg unload HKU\p301_<user>`. A hive already loaded by an SSH login (wizard's) cannot be loaded twice: `reg save` it as the backup and import into `HKU\<new SID>` directly. `reg import` must end with exit code 0.
6. Check, per user:
   - robocopy `/L` manifests of both sides with the same exclusions: file count, bytes and every file's size must match, apart from files Windows rewrites at sign-in.
   - SHA-256 of a few files on both sides, big ones and ones with Cyrillic names among them.
   - `reg query` of `Environment`, `Keyboard Layout\Preload` and one app key.
   - Sign the user in over RDP once. The desktop must show their files and wallpaper, and `Win32_UserProfile.Status` must be 0 (not a temporary profile). The first sign-in after the import took about two minutes before the taskbar appeared.
7. Clean up on VM 300: `cmd /c rmdir C:\Windows\Temp\p300vss` first (it removes only the link; `Remove-Item -Recurse` would walk into the shadow), then `Get-CimInstance Win32_ShadowCopy | ? ID -eq '<ID>' | Remove-CimInstance`, then the temporary files on both machines.

### Rehearsal, 2026-12-26

| User | Files | Size | Copy time | Registry keys imported |
|---|---|---|---|---|
| wizard | 69,086 | 39.0 GiB | 94 min | 3,278 |
| Emo | 33,872 | 3.2 GiB | 7 min | 3,051 |
| Valia | 5,687 | 1.9 GiB | 4 min | 2,255 |

The copy ran at 11 to 20 MB/s, limited by the disks: both VMs' disks are on the same `local-lvm` pool, and VM 300's is an emulated SATA disk. wizard's `Downloads\Eli.zip` (23 GiB) took most of his 94 minutes. A second run copies only changed files, but robocopy still compares every file: Valia's 5,700 files took 15 seconds, so expect about 3 minutes for wizard and 2 for Emo, plus the changed files. The registry export, filter and import take under a minute per user. After the copy the two sides matched file for file; the only differences were files that Windows, Edge and T3 rewrote at the check sign-in. No profile has a path longer than 260 characters; the longest is 256.

### Scripts

The copy script, `profile-copy.ps1`. `-Mode Measure` counts the files and bytes the copy covers, on either machine:

```powershell
param([Parameter(Mandatory)][string]$Src, [string]$Dst = 'C:\Windows\Temp\p300-nonexistent', [ValidateSet('List','Copy','Measure')][string]$Mode = 'List', [int]$Threads = 16, [int]$Ipg = 0, [string[]]$Skip = @())
$ErrorActionPreference = 'Stop'
if ($Dst -like '\\*') {
  $share = ($Dst -split '\\')[0..3] -join '\'
  $pw = [Console]::In.ReadLine()
  try { New-SmbMapping -RemotePath $share -UserName 'WINSRV\Administrator' -Password $pw -Persistent $false -ea Stop | Out-Null } catch { "smb mapping: $_" }
  Remove-Variable pw
}
$xd = @('OneDrive', 'AppData\Local\Temp',
  'AppData\Local\Viber', 'AppData\Local\Viber Media S.à r.l', 'AppData\Local\ViberInstaller', 'AppData\Local\viber-relay', 'AppData\Roaming\ViberPC',
  'AppData\Local\Packages', 'AppData\Local\Comms', 'AppData\Local\ConnectedDevicesPlatform', 'AppData\Local\D3DSCache',
  'AppData\Local\PeerDistRepub', 'AppData\Local\PlaceholderTileLogoFolder',
  'AppData\Local\Microsoft\WindowsApps', 'AppData\Local\Microsoft\OneDrive', 'AppData\Local\Microsoft\TokenBroker',
  'AppData\Local\Microsoft\Credentials', 'AppData\Local\Microsoft\Vault',
  'AppData\Local\Microsoft\Windows\WebCache', 'AppData\Local\Microsoft\Windows\INetCache', 'AppData\Local\Microsoft\Windows\INetCookies',
  'AppData\Local\Microsoft\Windows\History', 'AppData\Local\Microsoft\Windows\Explorer', 'AppData\Local\Microsoft\Windows\Caches',
  'AppData\Local\Microsoft\Windows\Notifications', 'AppData\Local\Microsoft\Windows\ActionCenterCache', 'AppData\Local\Microsoft\Windows\Shell',
  'AppData\Local\Microsoft\Windows\WinX', 'AppData\Local\Microsoft\Windows\Application Shortcuts', 'AppData\Local\Microsoft\Windows\CloudStore',
  'AppData\Local\Microsoft\Windows\IECompatCache', 'AppData\Local\Microsoft\Windows\IECompatUaCache', 'AppData\Local\Microsoft\Windows\AppCache',
  'AppData\Local\Microsoft\Windows\Burn', 'AppData\Local\Microsoft\Windows\SettingSync', 'AppData\Local\Microsoft\Windows\CloudAPCache',
  'AppData\Roaming\Microsoft\Protect', 'AppData\Roaming\Microsoft\Credentials', 'AppData\Roaming\Microsoft\Vault', 'AppData\Roaming\Microsoft\Crypto',
  'AppData\Local\Android', '.android', 'AppData\Local\uv', 'AppData\Roaming\uv', '.local\bin', '.local\share\claude'
) | % { "$Src\$_" }
# Rebuilt caches, by folder name wherever they are (Chrome, Edge, WebView2 and Electron apps).
$xd += @('Cache', 'Code Cache', 'GPUCache', 'GrShaderCache', 'ShaderCache', 'DawnGraphiteCache', 'DawnWebGPUCache', 'Service Worker', 'AndroidStudio*')
$xf = @('NTUSER.DAT*', 'ntuser.ini', 'ntuser.pol', 'UsrClass.dat*', "$Src\AppData\Local\IconCache.db",
  'File Explorer.lnk', 'Administrative Tools.lnk', 'Control Panel.lnk', 'Server Manager.lnk', 'LiveCaptions.lnk', 'VoiceAccess.lnk')
# -Skip: one user's own leftovers, relative to the user's root; a folder goes to /XD, a file to /XF.
foreach ($p in ($Skip -split ';' | ? { $_ })) { if (Test-Path -LiteralPath "$Src\$p" -PathType Container) { $xd += "$Src\$p" } else { $xf += "$Src\$p" } }
$log = "C:\Windows\Temp\p300-$Mode-$(Split-Path $Src -Leaf).log"
$common = @('/COPY:DAT', '/DCOPY:DAT', '/XJ', '/B', '/R:1', '/W:1', '/NP', "/UNILOG:$log", '/XD') + $xd + @('/XF') + $xf
$extra = @{ List = @('/MIR', '/L', '/X', '/NDL'); Copy = @('/MIR', $(if ($Ipg -gt 0) { "/IPG:$Ipg" } else { "/MT:$Threads" }), '/NFL', '/NDL'); Measure = @('/E', '/L', '/NFL', '/NDL', '/BYTES') }[$Mode]
& robocopy.exe $Src $Dst @common @extra | Out-Null
"robocopy exit=$LASTEXITCODE (0 to 7 is success) log=$log"
Get-Content -Encoding Unicode $log | Select-String '^\s+(Dirs|Files|Bytes|Times) :\s+\d|ERROR \d+|\*EXTRA' | % Line
```

The owner script, run elevated on VM 301 with `-User <name>`:

```powershell
param([Parameter(Mandatory)][string]$User)
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class Priv {
  [DllImport("advapi32.dll", SetLastError=true)] static extern bool OpenProcessToken(IntPtr h, int acc, out IntPtr tok);
  [DllImport("advapi32.dll", SetLastError=true)] static extern bool LookupPrivilegeValue(string s, string n, out long luid);
  [DllImport("advapi32.dll", SetLastError=true)] static extern bool AdjustTokenPrivileges(IntPtr tok, bool all, ref TP n, int len, IntPtr p, IntPtr r);
  [StructLayout(LayoutKind.Sequential, Pack=1)] struct TP { public int Count; public long Luid; public int Attr; }
  public static bool Enable(string name) { IntPtr t; if (!OpenProcessToken(System.Diagnostics.Process.GetCurrentProcess().Handle, 0x28, out t)) return false;
    TP tp = new TP(); tp.Count = 1; tp.Attr = 2; if (!LookupPrivilegeValue(null, name, out tp.Luid)) return false;
    return AdjustTokenPrivileges(t, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero) && Marshal.GetLastWin32Error() == 0; }
}
'@
if (-not [Priv]::Enable('SeRestorePrivilege')) { throw 'could not enable SeRestorePrivilege' }
$owner = New-Object Security.Principal.NTAccount("$env:COMPUTERNAME\$User")
Get-ChildItem -Force -Recurse -Attributes !ReparsePoint "C:\Users\$User" -ea 0 | % {
  $acl = if ($_.PSIsContainer) { [IO.Directory]::GetAccessControl($_.FullName, 'Owner') } else { [IO.File]::GetAccessControl($_.FullName, 'Owner') }
  if ($acl.GetOwner([Security.Principal.NTAccount]).Value -eq 'BUILTIN\Administrators') {
    $acl.SetOwner($owner)
    if ($_.PSIsContainer) { [IO.Directory]::SetAccessControl($_.FullName, $acl) } else { [IO.File]::SetAccessControl($_.FullName, $acl) }
  }
}
```

The registry filter, `regfilter.py`, run on the devvm with `python3 -I`:

```python
import re, sys
EXCLUDE = [  # key paths relative to the user's root; a match drops the key and its subtree
    r'Software\\Classes', r'Software\\Policies', r'Software\\Microsoft\\Windows\\CurrentVersion\\Policies',
    r'Software\\Microsoft\\(Active Setup|Installer|IdentityCRL|AuthCookies|SystemCertificates|Protected Storage System Provider|NGC|XboxLive|OneDrive|SkyDrive)',
    r'Software\\SyncEngines', r'Software\\Microsoft\\Office\\[^\\]+\\Common\\(Identity|Licensing)',
    r'Software\\Microsoft\\Windows\\CurrentVersion\\(CloudStore|Group Policy|RunOnce|Authentication|PushNotifications|BackgroundAccessApplications|AppModel|SettingSync|CDP)',
    r'Software\\Microsoft\\Windows\\CurrentVersion\\Shell Extensions\\Cached', r'Software\\Microsoft\\Windows\\CurrentVersion\\Notifications\\Data',
    r'Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\(SessionInfo|MountPoints2|Taskband|StuckRects2|StuckRects3|MMStuckRects3|StartPage|StartPage2|Discardable|VirtualDesktops)',
    r'Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Desktop\\NameSpace',
    r'Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FileExts\\[^\\]+\\UserChoice[^\\]*',
    r'Software\\Microsoft\\Windows\\Shell\\Associations\\UrlAssociations\\[^\\]+\\UserChoice[^\\]*',
    r'Software\\Microsoft\\Windows NT\\CurrentVersion\\(Windows|Devices|PrinterPorts|Winlogon|TileDataModel)',
    r'Control Panel\\Desktop\\(MuiCached|LanguageConfigurationPending)',
    r'Software\\Google\\Chrome\\NativeMessagingHosts\\com\.microsoft\.browsercore',  # Windows owns it; its ACL refuses the write
]
EXCL = re.compile(r'^(' + '|'.join(EXCLUDE) + r')(\\|$)', re.I)
VIBER = re.compile('viber', re.I)
out, old_root, new_root, old_sid, new_sid, *ins = sys.argv[1:]
prefix = 'HKEY_USERS\\' + old_root
res = ['Windows Registry Editor Version 5.00', '']
for path in ins:
    key, vals = None, []
    lines = open(path, 'rb').read().decode('utf-16').lstrip('\ufeff').splitlines() + ['[END]']
    for line in lines:
        if line.startswith('[') and line.rstrip().endswith(']'):
            if key is not None:
                rel = key[len(prefix):].lstrip('\\')
                if not EXCL.match(rel) and not VIBER.search(rel):
                    res.append('[HKEY_USERS\\' + new_root + ('\\' + rel if rel else '') + ']')
                    res += [v.replace(old_sid, new_sid) for v in ('\n'.join(x) for x in vals) if not VIBER.search(v)]
                    res.append('')
            key, vals = line.rstrip()[1:-1], []
        elif line.strip():
            if line.startswith(('"', '@=')) or not vals: vals.append([line])
            else: vals[-1].append(line)  # continuation of a long value
open(out, 'wb').write(('\ufeff' + '\r\n'.join(res) + '\r\n').encode('utf-16-le'))
```

## Move Viber to a new Windows

Viber encrypts its store with a key that it makes from a platform ID: the Windows MachineGuid without dashes. Viber keeps that ID in Windows Credential Manager as the generic credential `ViberPC/PlatformUniqueId`, which DPAPI binds to the old account, so a file copy loses it and Viber on the new machine makes a different key from the new MachineGuid.

The procedure copies Viber's files, then starts Viber once with a frida hook that shows it the old MachineGuid. Viber then stores the old platform ID on the new machine. After that, a plain Viber opens the copied store.

| Symptom of a plain copy | Cause |
|---|---|
| Viber shows "Something went wrong" with **Fix now**. Its log says `CRYPT: No suitable key found for "viber.db"` | no `ViberPC/PlatformUniqueId` credential on the new machine, or one that holds the new machine's ID |

Evidence: in `ViberPC\config.db`, table `CommonSettings`, the value `DbKeyFingerprints_<number>_viber.db` has `hw` equal to the first 8 hex digits of the SHA-256 of the old MachineGuid without dashes. For VM 300 that is `36767b77`, for both accounts. On 2026-12-27 this procedure opened the copied stores of wizard and Emo on VM 301 with outbound traffic blocked, and both chat lists showed. At the switch on 2026-12-29 Viber's servers accepted the copied device for both accounts: each came online on VM 301 with its chats and needed no new link.

Never press **Fix now**, **Activate**, **Link**, **Log out** or **Deactivate** in Viber, and never scan a QR code during this procedure.

### Preconditions

- Viber on the old machine is stopped and stays stopped. Never let the old and the new machine run the same Viber account online at the same time. At the switch, VM 300 is off (plan step 10) before Viber on VM 301 goes online.
- Viber is linked and works on the old machine: `DbKeyFingerprints` shows `"version":"v3"`.
- The user exists on the new machine and has signed in once.
- Copy the program folder. Do not install with `ViberSetup.exe`: it is a web installer and needs the network.
- frida-inject 17.32.1, SHA-256 `ba6e3dd09ffebe30fc46ac03c40341bcb2691e16ba7de43030d8c2e100619c24`. It is in `C:\ProgramData\viktor-viber\relay\frida-inject.exe` on VM 300, and the `viber-relay` release zip has the same file. Defender does not remove it.
- The old machine's MachineGuid: `(Get-ItemProperty HKLM:\SOFTWARE\Microsoft\Cryptography).MachineGuid`. VM 300: `ead3b379-e622-48e9-aece-64f66a3d6036`.

### Steps

1. `presence claim vm301:viber --purpose "..."`.
2. On the new machine, write down the outbound default, block outbound and prove it. All three tests must fail. SSH, RDP and the Proxmox guest agent keep working: replies to inbound connections pass, and the guest agent uses virtio serial.

   ```powershell
   Get-NetFirewallProfile -PolicyStore PersistentStore | Select Name,DefaultOutboundAction   # VM 301: NotConfigured
   Set-NetFirewallProfile -All -DefaultOutboundAction Block
   Test-NetConnection www.viber.com -Port 443
   Test-NetConnection 1.1.1.1 -Port 443
   Test-NetConnection 2606:4700:4700::1111 -Port 443
   ```

   Then add one outbound block rule for each Viber program of each user. These rules stay until the switch:

   ```powershell
   foreach ($u in 'wizard','Emo') { foreach ($e in 'Viber.exe','QtWebEngineProcess.exe','sentry-crash.exe') {
     $n = "viber-offline-until-switch-$u-$e"
     if (-not (Get-NetFirewallRule -Name $n -ea 0)) {
       New-NetFirewallRule -Name $n -DisplayName viber-offline-until-switch -Group viber-offline-until-switch `
         -Direction Outbound -Action Block -Program "C:\Users\$u\AppData\Local\Viber\$e" -Profile Any | Out-Null } } }
   ```

3. Copy, per user. On the old machine, take a shadow copy and link it as in "Copy the user profiles to a new Windows", step 2, with the link `C:\Windows\Temp\vbshadow`. Then:

   ```powershell
   tar -cf C:\Windows\Temp\vb-<user>-prog.tar -C C:\Windows\Temp\vbshadow\Users\<user>\AppData\Local Viber
   tar -cf C:\Windows\Temp\vb-<user>-prof.tar -C C:\Windows\Temp\vbshadow\Users\<user>\AppData\Roaming ViberPC
   ```

   Remove the link and the shadow copy as in step 7 of that section. Move the two files through the devvm with `scp`, for example `scp wizard@192.168.1.230:C:/Windows/Temp/vb-emo-prof.tar .` and then `scp vb-emo-prof.tar wizard@10.0.10.100:C:/Windows/Temp/`. On the new machine, make sure no Viber process runs, remove an older copy, and unpack:

   ```powershell
   Remove-Item C:\Users\<user>\AppData\Local\Viber, C:\Users\<user>\AppData\Roaming\ViberPC -Recurse -Force -ea 0
   tar -xf C:\Windows\Temp\vb-<user>-prog.tar -C C:\Users\<user>\AppData\Local
   tar -xf C:\Windows\Temp\vb-<user>-prof.tar -C C:\Users\<user>\AppData\Roaming
   foreach ($p in "C:\Users\<user>\AppData\Local\Viber", "C:\Users\<user>\AppData\Roaming\ViberPC") {
     icacls $p /setowner <user> /T /C /Q; icacls $p /reset /T /C /Q }
   ```

   Delete the `.tar` files on both machines and on the devvm. They hold the encrypted store.
4. Open an RDP session for the user. Run each program below in that session with a scheduled task, as in the RDP recipe: `schtasks /Create /TN viber-seed /TR "cmd.exe /c <file>.cmd" /SC ONCE /ST 23:59 /RU <user> /IT /F`, then `schtasks /Run /TN viber-seed`. Delete the task after.
5. Seed the platform ID, per user:
   - Run `cmdkey /delete:ViberPC/PlatformUniqueId` in the user's session. "Element not found" is fine. A credential that holds the new machine's ID wins over the hook, so it must go first.
   - Save the hook below as `C:\Windows\Temp\viber-seed\seed.js`, with the old MachineGuid in `OLD_GUID`. Copy `frida-inject.exe` to the same folder and give the user write access to it.
   - In the user's session, run `C:\Windows\Temp\viber-seed\frida-inject.exe -f C:\Users\<user>\AppData\Local\Viber\Viber.exe -s C:\Windows\Temp\viber-seed\seed.js > C:\Windows\Temp\viber-seed\seed-<user>.out 2>&1`.
   - Pass: `seed-<user>.out` shows `MachineGuid SPOOFED` and then exactly one `PRAGMA hexkey` line, and `cmdkey /list` in the user's session shows `LegacyGeneric:target=ViberPC/PlatformUniqueId`. Emo's Viber took 42 s to reach the store. Two `PRAGMA hexkey` lines mean that the first key failed and Viber tried an older scheme: check `OLD_GUID` and the credential.
   - Stop `frida-inject` and `Viber` in that session. Stopping frida-inject also stops Viber.

   The hook prints the length of the key statement, never the key:

   ```javascript
   // Viber reads the MachineGuid through Qt's QSysInfo::machineUniqueId, which calls RegQueryValueExW.
   // This makes this one Viber process read OLD_GUID. Nothing else on the machine changes.
   var OLD_GUID = "ead3b379-e622-48e9-aece-64f66a3d6036"; var t0 = Date.now();
   function ws(p){ try { return p.isNull() ? '' : p.readUtf16String(); } catch(e){ return '?'; } }
   function readQString(ref){ try { var p = ref.add(Process.pointerSize).readPointer(); var n = ref.add(Process.pointerSize*2).readU64().toNumber(); if (n<=0||n>8000||p.isNull()) return null; return p.readUtf16String(n); } catch(e){ return null; } }
   var kb = Process.getModuleByName('kernelbase.dll');
   Interceptor.attach(kb.getExportByName('RegQueryValueExW'), { onEnter: function(a){ this.v=a[1]; this.d=a[4]; },
     onLeave: function(rv){ if (rv.toInt32()===0 && !this.d.isNull() && !this.v.isNull() && ws(this.v) === 'MachineGuid') { this.d.writeUtf16String(OLD_GUID); console.log('+' + (Date.now()-t0) + 'ms MachineGuid SPOOFED'); } } });
   var sqlSet = false;
   Process.attachModuleObserver({ onAdded: function(m){ if (sqlSet || m.name.toLowerCase() !== 'qt6sql.dll') return; sqlSet = true;
     Interceptor.attach(m.getExportByName('?exec@QSqlQuery@@QEAA_NAEBVQString@@@Z'), { onEnter: function(a){ var s = readQString(a[1]); if (s && s.indexOf('hexkey') >= 0) console.log('+' + (Date.now()-t0) + 'ms PRAGMA hexkey <redacted len ' + s.length + '>'); } }); } });
   console.log('SEED_READY');
   ```

6. Check that the chats open offline, per user. Start `C:\Users\<user>\AppData\Local\Viber\Viber.exe` in the user's session with no hook and wait 60 s. Viber starts in the tray, so start `Viber.exe` a second time to show its window. Pass: the chat list shows, with the "No internet connection" banner. The newest `ViberPC\<id>.run\__sentry-breadcrumb1` has "Platform ID: the current one changed, the stored one is used" and no `CRYPT` line. Stop Viber.
7. Set the outbound default back to the value from step 2, for example `Set-NetFirewallProfile -All -DefaultOutboundAction NotConfigured`. `Test-NetConnection 1.1.1.1 -Port 443` must pass. The rules from step 2 keep Viber offline. Make sure that no user has a Viber entry in `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` or in the Startup folder. Delete `C:\Windows\Temp\viber-seed` and the `frida-*` folders in each user's `%TEMP%`. Sign out the RDP sessions and release the presence claim.
8. At the switch, after the old machine is off: remove the rules with `Get-NetFirewallRule -Group viber-offline-until-switch | Remove-NetFirewallRule`, start Viber in each user's session and check that it connects: the banner goes and a new message arrives. Then deploy the relay. If an account shows a QR code, an activation screen or "logged out", link it with `homelab message link --via viber`. Make one QR attempt per account only, because Viber's activation limit blocked Emo's number for two days in December 2026.

This procedure moved both accounts from VM 300 to VM 301 at the switch on 2026-12-29: one hook run each, both stores opened offline, and both came online once VM 300 was off and the rules were gone.
