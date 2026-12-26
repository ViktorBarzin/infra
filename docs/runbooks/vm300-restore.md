# Restore VM 300's app data from restic

VM 300 (the shared Windows machine, 192.168.1.230) backs up its app data every night with restic (ADR-0056, `playbooks/vm300.yml`). This runbook restores files from that backup, onto VM 300 or onto a rebuilt Windows. Its last section copies the user profiles from VM 300 to a new Windows machine.

## What is in the backup

| Path on VM 300 | What |
|---|---|
| `C:\Program Files (x86)\iVMS-4200 Site` | iVMS-4200's program files |
| `C:\Users\Public\iVMS-4200 Site\UserData` | iVMS-4200's database: devices, persons, users, events. `Log`, `Dump` and `Temp` are left out (since 2026-12-26) |
| `C:\Users\Public\Documents\Paradox Security Systems` | BabyWare: the alarm panel configuration |
| `C:\Program Files (x86)\Paradox Security Systems\BabyWare\Data.cfg` | BabyWare: which data folder it opens (since 2026-12-26) |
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

## iVMS-4200 and BabyWare on another Windows

These steps moved both apps to VM 301 on 2026-12-26 with their data. Copy data into place with `robocopy /E /COPY:DAT /DCOPY:DAT`, so the files take their permissions from the target folder and no SIDs from the old machine come along.

**iVMS-4200**

1. In Emo's session, run `C:\ProgramData\vm300-installers\iVMS-4200V3.14.1.4_E.exe` and keep the default features. The installer also installs LocalServiceComponents 1.0.0.82 and Web Components 3.0.8.34, and starts `LocalServiceControl.exe`.
2. Stop iVMS before you copy data: `WatchDog.exe` first, then the `iVMS-4200.*` processes and `nginx.exe`.
3. Copy `C:\Users\Public\iVMS-4200 Site\UserData` from the old machine to the same path. `UserData\Log` (1.4 GB on VM 300) can stay behind. The program files from the backup are not needed.
4. Start iVMS as `scripts/vm300/ivms-start.ps1` does: the server first, then the client. The client shows its login page once, because Auto-Login does not carry over to another machine. Sign in as `admin` with Vault `secret/emo/ivms-vm300-admin` (not `secret/emo/ivms-admin`, which was the cluster copy) and tick Auto-Login. Later starts log in by themselves.

**BabyWare**

1. In Emo's session, run `C:\ProgramData\vm300-installers\Babyware_v5.6.68_Setup.exe`. Choose the Standalone database and clear "Run Babyware" on the last page. Do not use `/S`: it skips the uninstall entry, names the Start menu shortcuts wrongly and installs the `NEWare_Database_16001` service, which VM 300 does not have.
2. Copy `C:\Users\Public\Documents\Paradox Security Systems` from the backup to the same path.
3. Copy `C:\Program Files (x86)\Paradox Security Systems\BabyWare\Data.cfg` from the old machine. Each install writes a new data folder GUID there, and BabyWare opens the database of the GUID it names; VM 300's is `{BB20520F-D031-466C-8209-8BCA9C0FD136}`. This file is not in the backup. Delete the empty data folder of the new GUID, and point the Start menu shortcut "vBabyWare Data folder" at the restored one.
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

Microinvest TRZ Pro 2.00.051 (Valia's payroll program) keeps its data in SQL Server. VM 300 runs SQL Server 2014 Express, which TRZ's installer put there. VM 301 runs SQL Server 2022 Express, which `playbooks/vm300.yml` installs and sets up as VM 300's: default instance `MSSQLSERVER`, collation `Cyrillic_General_CI_AS`, TCP 1433, no SQL Browser, mixed-mode sign-in, `sa` disabled. On VM 301 the Administrators group is sysadmin.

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
- VM 300 cannot delete snapshots: a `restic forget` from it gets HTTP 403. Pruning runs on the host (`vm300-restic-prune.timer`, daily 10:00 UTC).

The first backup, on 2026-12-23, read 13,063 files (3.6 GiB) and stored 1.27 GiB in 16 minutes. A test restore of BabyWare, the SQL data and the iVMS client the same day matched the live files.

## Copy the user profiles to a new Windows

This copies `C:\Users\wizard`, `C:\Users\Emo` and `C:\Users\Valia` from VM 300 to the new machine (VM 301, `WINSRV-EVAL`), with each user's own registry settings, so apps open with the same files and settings. The accounts must already exist there and each must have signed in once, so it has its own profile folder and `NTUSER.DAT`. It was rehearsed on 2026-12-26 and runs again at the switch (plan `docs/plans/2026-12-26-vm300-to-server-2025.md`, step 9). A second run copies only what changed and deletes what VM 300 deleted.

### What moves

| Part | How | Left out, and why |
|---|---|---|
| Files | robocopy on VM 300 reads a VSS shadow copy and writes to `\\10.0.10.102\C$\Users\<user>` with `/MIR /COPY:DAT /DCOPY:DAT /XJ /B`. Files get the new account's inherited permissions, not VM 300's | registry hive files; `AppData\Local\Temp`; Viber (`ViberPC`, `AppData\Local\Viber*`, `viber-relay`); `OneDrive` (Emo's holds cloud placeholders, which OneDrive downloads again after sign-in); `AppData\Local\Packages` and `Comms` (Store app state, bound to the OS's own app packages); Windows caches bound to the machine (`WebCache`, `INetCache`, `Explorer`, `Notifications`, `Caches`, `Shell`, `WinX`, `WindowsApps` and the rest of the script's list); DPAPI key material (`Protect`, `Credentials`, `Vault`, `Crypto`, `TokenBroker`), which cannot work under a new account SID and would overwrite the new account's own keys; six Windows default shortcuts such as `File Explorer.lnk`, so each OS keeps its own set |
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
| adb and the Android emulator | wizard | yes | plain `.android\adbkey` and `.emulator_console_auth_token` |
| Bambu Studio | wizard | unknown | `BambuNetworkEngine.conf` is encrypted by Bambu's network plugin, not by DPAPI; test it once Bambu Studio is installed |
| Claude Code | wizard, Emo | nothing to carry | neither profile has a credentials file |
| iVMS-4200, BabyWare, Microinvest TRZ | Emo, Valia | not in the profile | their logins and settings are in their install folders, `C:\Users\Public`, `C:\ProgramData` and SQL Server |
| Viber | wizard, Emo | left out | its key is bound to the hardware; each account links again at the switch |

### Steps

Run from the devvm. A pull from VM 301 cannot read other users' files: over the network Windows takes admin rights away from a local account (remote UAC; `LocalAccountTokenFilterPolicy` is unset on both machines). So VM 300 pushes, signed in to the share as VM 301's built-in `Administrator` (Vault `secret/windows-server-eval`, `administrator_password`), which keeps its admin rights.

1. `presence claim vm301:profiles --purpose "..."`. Sign everyone out of VM 301: `quser` must list none of the three. A signed-in user's apps hold files open, the T3 logon task among them, and a loaded hive cannot be loaded again.
2. On VM 300, take one shadow copy and link it. Write down its ID for step 7:

   ```powershell
   $r = Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{Volume='C:\'; Context='ClientAccessible'}
   $s = Get-CimInstance Win32_ShadowCopy | ? ID -eq $r.ShadowID
   cmd /c mklink /d C:\Windows\Temp\p300vss "$($s.DeviceObject)\"
   $s.ID
   ```

3. Save the copy script below as `C:\Windows\Temp\profile-copy.ps1` on VM 300 and run it per user. The password goes in on stdin, so it is in no command line. On a second run, run `-Mode List` first: its `*EXTRA` lines are what `/MIR` will delete on VM 301.

   ```sh
   vault kv get -field=administrator_password secret/windows-server-eval | ssh wizard@192.168.1.230 \
     'powershell -NoProfile -ExecutionPolicy Bypass -File C:\Windows\Temp\profile-copy.ps1 -Src C:\Windows\Temp\p300vss\Users\Emo -Dst \\10.0.10.102\C$\Users\Emo -Mode Copy'
   ```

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
param([Parameter(Mandatory)][string]$Src, [string]$Dst = 'C:\Windows\Temp\p300-nonexistent', [ValidateSet('List','Copy','Measure')][string]$Mode = 'List')
$ErrorActionPreference = 'Stop'
if ($Dst -like '\\*') {
  $share = ($Dst -split '\\')[0..3] -join '\'
  $pw = [Console]::In.ReadLine()
  try { New-SmbMapping -RemotePath $share -UserName 'WINSRV-EVAL\Administrator' -Password $pw -Persistent $false -ea Stop | Out-Null } catch { "smb mapping: $_" }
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
  'AppData\Roaming\Microsoft\Protect', 'AppData\Roaming\Microsoft\Credentials', 'AppData\Roaming\Microsoft\Vault', 'AppData\Roaming\Microsoft\Crypto'
) | % { "$Src\$_" }
$xf = @('NTUSER.DAT*', 'ntuser.ini', 'ntuser.pol', 'UsrClass.dat*', "$Src\AppData\Local\IconCache.db",
  'File Explorer.lnk', 'Administrative Tools.lnk', 'Control Panel.lnk', 'Server Manager.lnk', 'LiveCaptions.lnk', 'VoiceAccess.lnk')
$log = "C:\Windows\Temp\p300-$Mode-$(Split-Path $Src -Leaf).log"
$common = @('/COPY:DAT', '/DCOPY:DAT', '/XJ', '/B', '/R:1', '/W:1', '/NP', "/UNILOG:$log", '/XD') + $xd + @('/XF') + $xf
$extra = @{ List = @('/MIR', '/L', '/X', '/NDL'); Copy = @('/MIR', '/MT:16', '/NFL', '/NDL'); Measure = @('/E', '/L', '/NFL', '/NDL', '/BYTES') }[$Mode]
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
