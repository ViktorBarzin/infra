# Windows linked environments (the shared Windows machine)

Each devvm user's T3 is linked to their own T3 server on the shared Windows machine at `192.168.1.230`, so their agents can build, test and drive Windows apps there like on any other machine. In T3, a delegated task or `t3_thread_launch` with the Windows `environmentId` runs on Windows. Decision and trade-offs: ADR-0054. Plan: `docs/plans/2026-12-22-t3-windows-linked-environments.md`.

The machine is VM 301, Windows Server 2025 with RD Session Host (`WINSRV`, `stacks/winsrv`; it was `WINSRV-EVAL` until 2026-12-29), since it took over VM 300's network card on 2026-12-29 (`docs/plans/2026-12-26-vm300-to-server-2025.md`). Names that say `vm300` (the playbook, the alerts, `homelab vm300`) keep that name and mean this machine. VM 300 (Windows 10 Pro) is stopped and kept as the fallback; the plan's Rollback section brings it back.

## How it fits together

| Part | Where | What |
|---|---|---|
| Route | `stacks/t3code/windows.tf` | `t3-windows.viktorbarzin.me` (wizard) and `t3-windows-emo.viktorbarzin.me` (emo): `dns_type = "internal"`, `auth = "app"`, Middleware `t3-windows-devvm-only` (`10.0.10.10/32`), Service + Endpoints to `192.168.1.230:3773` / `:3774` |
| Windows T3 | Windows machine | `C:\ProgramData\t3-windows\current\t3.exe serve --host 0.0.0.0 --port <p> --base-dir C:\Users\<u>\.t3`, from the logon task `\t3-windows\t3-serve-<u>`. The task runs elevated in the user's own session, so it runs only while that user is signed in. |
| Firewall | Windows machine | rule `t3-windows`: TCP 3773-3774 from `10.0.20.0/24` (Traefik's backend traffic leaves from the node IPs) |
| Claude | per Windows user | native Claude Code in `%USERPROFILE%\.local\bin`, signed in to the Pool with the user's Client key (`settings.json` `env.ANTHROPIC_BASE_URL` + `ANTHROPIC_AUTH_TOKEN`), Windows-MCP (`uv tool install --python 3.14 windows-mcp`, run as `windows-mcp.exe serve`, `MCP_TIMEOUT=120000`), instructions in `%USERPROFILE%\.claude\CLAUDE.md` (from `scripts/windows-t3/CLAUDE.md`) |
| Git | per Windows user | the devvm user's git name/email and the first Forgejo and GitHub lines of their `~/.git-credentials`, in `credential.helper store`. The `gh` token stays on the devvm. |
| Versions | Windows machine | the hourly SYSTEM task `\t3-windows\update` runs `update.ps1`: it reads the devvm's `serverVersion` from `https://t3.viktorbarzin.me/.well-known/t3/environment`, fetches that `win32-x64` build from the T3 GitHub release and switches the `current` junction. It defers while any T3 user has a `claude.exe` running, and rolls back if a server does not answer with the new version within 90 s. Log: `C:\ProgramData\t3-windows\update.log`. |
| Machine tools | Windows machine | Node 24 LTS (system-wide MSI) and Git for Windows |

Links last 30 days from their last use: each call over a link renews its session (T3's `PeerMcpClient` records the peer's new expiry), so only a link left unused for 30 days expires; `windows-t3-deploy.py link` relinks it.

Accounts: devvm `wizard` → Windows `wizard` (Pool key `client_key_wizard`), devvm `emo` → Windows `Emo` (`client_key_emo`). A link runs the linker's agents as the Windows account, so no devvm user links to another user's Windows T3.

## The screen

Windows Server gives each RDP session its own desktop (below). GUI work still takes a screen lock first: `C:\ProgramData\t3-windows\console.ps1 take|release|status -Owner <name>`. On Windows 10 (VM 300, the fallback) there is one desktop: `take` waits up to 10 minutes, refuses while Emo has used his session in the last 30 minutes, and moves the caller's session to the console through the SYSTEM task `\t3-windows\console-switch` (`tscon` to another user's session needs SYSTEM); `release` hands the console back. The console lock is `C:\ProgramData\t3-windows\console\lock.json`, with a 30-minute lease; a lock whose holder's session no longer exists is stale and taken over.

### On Windows Server

VM 301 runs RD Session Host, so each RDP session has its own desktop. A session has an input desktop only while a client is connected to it (an RDP client, or the console); a disconnected session has none. `playbooks/vm300.yml` installs the Server versions of `console.ps1`, `session.ps1` and the Windows agent instructions where `vm300_own_desktops` is on (`group_vars/vm300.yml`).

| Case | What `console.ps1 take` does |
|---|---|
| Caller's session is connected | Takes only that session's lock, `console\session-<id>.json` (30-minute lease; stale when the lease runs out or the session is gone or now belongs to another user), so two agents in one desktop do not fight. Nothing moves. |
| A person uses it | Waits when the session is Emo's or Valia's, connected from anywhere but the devvm (`10.0.10.10`), with input in the last 30 minutes. Other users' sessions never make it wait. |
| Caller's session is disconnected | Also takes the console lock, `console\lock.json`, and moves the session to the console, one session at a time, as on Windows 10. It waits while Emo or Valia uses the console. `release` gives the console back to the session that had it, or disconnects the caller's session, which leaves the console at the sign-in screen. This keeps the Viber relays' sends and Windows T3 agents working with nobody connected and without the devvm. |

Every take and release writes `console\session-<id>.used`. `-NoSwitch` takes or frees only the console lock.

`homelab vm300 screen <wizard|emo|valia>` on the devvm connects a session so agents can drive several desktops at once. It runs `xfreerdp3` under `xvfb-run -a` (a free display with its own X cookie, so other devvm users cannot attach) in the transient systemd user unit `homelab-vm300-screen-<user>-<host>`. The password comes from the account's Vault path (`vm300_accounts` in `playbooks/vm300.yml`) on the client's stdin. The client pins the RDP certificate to the sha256 that `session.ps1 who` reports over SSH. Connecting a user who is signed out signs them in. The verb never connects over another client, because that would throw the client off. When a person uses the session (the rule above) it refuses and exits non-zero; when the other client is idle, or the session is on the console, it says the desktop is there and exits 0. The connection ends after 30 minutes with no take or release in that session (`--idle`, read from `session.ps1 who` every minute), when another client takes the session, or with `--off`. The session stays signed in.

### Windows-MCP for devvm agents

A Claude session on the devvm can drive its user's own Windows desktop directly, without a Windows T3 thread. Each user's Windows-MCP also runs as an HTTP server in that user's session:

| User | Port | Token (Vault) | Logon task | On the devvm |
|---|---|---|---|---|
| wizard | 8767 | `secret/vm300-windows-mcp` | `\t3-windows\windows-mcp-wizard` | `vm300-windows` in `~wizard/.agents/mcp.json`, synced to his Claude, Codex and Pi |
| Emo | 8768 | `secret/emo/vm300-windows-mcp` (his own tree) | `\t3-windows\windows-mcp-Emo` | `vm300-windows` in `~emo/.agents/mcp.json`, synced to his Claude, Codex and Pi |

The task runs `windows-mcp.exe serve --transport streamable-http --stateless-http --no-control --port <port> --ip-allowlist 10.0.10.10`, elevated, through `cmd /c`, which first reads the token from `C:\ProgramData\windows-mcp\<user>.key` (SYSTEM and Administrators only) into `WINDOWS_MCP_AUTH_KEY`. A request without the user's token gets 401; another user's token also gets 401. The firewall rules `windows-mcp-<user>` are meant to admit only the devvm, but they filter nothing today: the Windows Firewall Private and Public profiles are off and the VM's network is Private (checked 2026-12-25). What limits access is the token and `--ip-allowlist`. The same holds for every other rule in `playbooks/vm300.yml`, SSH included. On VM 301 the firewall is on, so there these rules do filter (`vm300_firewall_on`). To stop a server for real, stop its process, not only the task: `Stop-ScheduledTask` ends the `cmd` wrapper and leaves the uv `python` serving the port. Use `Get-Process windows-mcp,python -IncludeUserName | ? UserName -like '*<User>' | Stop-Process -Force`, then `Start-ScheduledTask` to bring it back. To rotate a token, write a new one to its Vault path, run the playbook with `--tags windows-mcp` (it restarts the server whose token file changed), and put the new value in that user's `~/.agents/mcp.json`. `--no-control` is required: Windows-MCP's control mode exits at start when the session is not on the console ("No active interactive desktop for physical input control"), and a disconnected session is normal here. All of this is in `playbooks/vm300.yml` (tag `windows-mcp`). New sessions see the tools (Screenshot, Snapshot, Click, Type, Shortcut, PowerShell and more); `homelab how "drive the windows vm desktop"` gives agents the rules below.

The lock rules still apply. Take the screen through the server's own `PowerShell` tool (`powershell -NoProfile -File C:\ProgramData\t3-windows\console.ps1 take -Owner <name> -WaitSeconds 60`): that process runs in wizard's session, so `take` moves that session to the console. Over SSH, `take` would act on the SSH session instead. Release the same way when done. On Windows Server, run `homelab vm300 screen <user>` first, so the session has its own desktop without the console, and `homelab vm300 screen <user> --off` when done.

`-NoSwitch` takes or frees only the lock and leaves the console alone. SYSTEM callers that move the console themselves use it: the `second-signin` task (`scripts/vm300/second-signin.ps1`, which goes ahead after 5 minutes so Emo's apps start) and `viber-relay-deploy.py`'s relay restart (which leaves `wizard` detached when the lock is busy). The Viber relays take the lock around each send (owner `viber-relay-<user>`).

## Operate

| Task | Command |
|---|---|
| Install or repair the machine side, re-runnable | `ansible-playbook -i playbooks/inventory.ini playbooks/vm300.yml` |
| Install or repair one user's T3, re-runnable | `python3 scripts/windows-t3-deploy.py setup [--account wizard\|emo]` |
| Link a devvm user's T3 (once) | `python3 scripts/windows-t3-deploy.py link --account <name>` |
| Is each server up, which version | `python3 scripts/windows-t3-deploy.py status` |
| Who holds the screen | on the Windows machine: `powershell -File C:\ProgramData\t3-windows\console.ps1 status` |
| Unlink | in the devvm user's T3: Settings, Sharing & access, or on Windows under Authorized clients |
| Before a restart | `python3 scripts/windows-t3-deploy.py before-restart`: sets the RAM (`VM_MEMORY_MB`) as a pending change and records the apps in each user's session to `C:\ProgramData\t3-windows\session-apps.json` |
| Restart | a Proxmox stop/start: `qm reboot 301` or `POST /nodes/pve/qemu/301/status/reboot`. A restart from inside Windows does not apply pending changes |
| After the restart | `python3 scripts/windows-t3-deploy.py after-restart`: waits for the guest agent, leaves Emo signed out (he is signed in on demand), starts his recorded apps that are missing if he is signed in, then checks both T3 servers. A check, not a required step |
| Sign Emo in, see his session, sign him out | `homelab vm300 signin`, `homelab vm300 status`, `homelab vm300 signout` (wizard and emo on the devvm) |
| Windows Server: connect a user's session for an agent, and disconnect it | `homelab vm300 screen <wizard\|emo\|valia> [--off]` |

After a restart Windows signs only `wizard` in by itself (autologon). Emo is signed in on demand (below). Several people can be signed in over RDP at once, each in their own session. `ForceAutoLogon` stays `0`: with `1`, Winlogon signs `wizard` back in on the console about 3 s after an RDP client takes his session, and the client gets "another connection was made" (0x5). On Windows 10 an RDP sign-in for Emo does not work (it asks the console user to give way and refuses the newcomer after 30 s), which is why `second-signin` exists there.

### Emo's session on demand

Since 2026-12-25 Emo is not signed in at boot (Viktor: his session should not hold the VM all the time; specs/003-viber `host.signin-on-demand`, `host.idle-signout`). Three ways sign him in, all through `scripts/vm300/session.ps1 signin`:

- `homelab vm300 signin`, run by wizard or emo on the devvm. It signs him in over RDP from the devvm and waits until his desktop is up (1 to 5 minutes).
- `homelab message ... --via viber` as emo: when the connection to his relay (`:8766`) is refused, the CLI signs him in, waits up to 10 minutes for the relay to listen, and makes the call once more.
- An agent whose Emo Windows-MCP (`:8768`) or Windows T3 (`:3774`) does not answer runs `homelab vm300 signin` (the `homelab how` entry says so).

On Windows 10 (the fallback) `session.ps1 signin` starts the SYSTEM task `second-signin` (no trigger) instead: `second-signin.ps1` moves `wizard` to the console if it is elsewhere, points autologon at Emo, disconnects `wizard` so a new console session starts and autologon signs Emo in, then points autologon back at `wizard` and gives it the console. A `wizard` signed in over RDP loses the connection and can reconnect. It takes the console lock first (`-NoSwitch`, goes ahead after 5 minutes).

The SYSTEM task `emo-idle-signout` runs `session.ps1 idle` every 5 minutes. For 4.5 minutes it samples every 15 s and records use in `C:\ProgramData\second-signin\emo.last-use`: a connection from the devvm to `:8766`, `:3774` or `:8768`, a connection from elsewhere (Traefik, for Windows T3) that lasts two samples, or Emo's session on the console with input in the last 30 minutes. A sign-in request and a successful hand-over also count. Then, when the session is disconnected, unused for 4 hours, no hand-over is running and no one holds the console lock, it signs him out. Its log is `C:\ProgramData\second-signin\session.log`.

SSH access: emo's devvm key is in `administrators_authorized_keys` as `restrict,command="& '...\session.ps1'"`, so it runs only that script, which reads the verb (`signin`, `status`, `signout`, and on Windows Server `who <user>`) from `SSH_ORIGINAL_COMMAND`. `homelab vm300` logs in as `wizard` with the caller's own key and sends the same command line for both users.

On Windows Server there is no `second-signin`. `session.ps1 signin` records a use and answers `signed-in` or `signed-out`; on `signed-out`, `homelab vm300 signin` connects as Emo with the same headless RDP client as `screen`, waits until his desktop is up, and disconnects. His session stays signed in and his logon tasks run. `emo-idle-signout` works as above; it never signs out a connected session or one whose screen lock is held. The CLI knows which kind of Windows answers at each address from a table in `cli/cmd_vm300.go` (`vm300Machines`); the switch flips the 192.168.1.230 row.

At Emo's logon his apps start by themselves: Viber from his startup list, his Viber relay and his Windows T3 from their logon tasks, and his iVMS-4200 and Hikvision's `LocalServiceControl.exe` from the logon tasks `\vm300-apps\ivms-Emo` and `\vm300-apps\localservicecontrol-Emo` (`playbooks/vm300.yml`). Those run elevated (RunLevel Highest), so no UAC prompt waits on the screen. The iVMS task runs `scripts/vm300/ivms-start.ps1`, which starts the iVMS server (`Framework.S`, port 8080) first and the client once the server listens: on a cold boot the server took 3.5 minutes, and a client started alone gave up and waited on its "Connect Server" dialog. iVMS then logs itself in. `LocalServiceControl.exe` (the browser plugin for the Hikvision web pages) runs one copy per machine and relaunches itself elevated, which left a UAC prompt at every logon; its `HKLM` Run entry is switched off with Windows' own startup toggle (Explorer `StartupApproved\Run32`, as Task Manager's "Disable" does), and Emo's logon task starts it instead. A sign-in brings his iVMS, Viber, relay, Windows T3 and Windows-MCP up with nobody touching the VM.

## Ansible, backup and alerts

The machine is an Ansible host (ADR-0056, `docs/plans/2026-12-23-vm300-as-code.md`; VM 300 from 2026-12-23, VM 301 since 2026-12-29). `playbooks/vm300.yml` reaches it at `192.168.1.230` over Windows' own OpenSSH Server, as `wizard` with the devvm's key; its firewall rule admits `10.0.10.10` only and password logins are off. A blank or rebuilt Windows gets SSH first through the guest agent: `python3 scripts/vm300-bootstrap.py`, which also creates the `wizard` admin account when it is missing. The playbook owns SSH access, the nightly restic backup (`docs/runbooks/vm300-restore.md`), windows_exporter 0.32.2 on `:9182`, the accounts, machine settings (pagefile, power, RDP, KMS where `vm300_kms_on` is not off, Windows Update on Sundays 04:00, no Copilot, Storage Sense, the Vermont camera route `10.77.1.0/24` via rpi-sofia), app installs (Bambu Studio among them), start-up (autologon, `emo-idle-signout`, the logon tasks, and `second-signin` on Windows 10) and the machine side of T3 and the Viber relays. Installs are present-only: the playbook installs a missing app from `/mnt/backup/vm300-installers` on the PVE host and never upgrades one. iVMS-4200, BabyWare and Viber have no tested silent install (LocalServiceComponents is unpacked from a zip); on a rebuild the playbook stops and lists them as manual steps (`docs/runbooks/vm300-restore.md`). The VM itself (`stacks/winsrv`) carries `prevent_destroy`: no apply can destroy and reinstall it, and a deliberate rebuild first removes that line in its own commit. The Python deployers ship releases (`update`) and do per-user T3 setup and linking.

`playbooks/group_vars/vm300.yml` holds the machine's switches: its name `WINSRV` (`stacks/winsrv/rds-licensing.tf` points the RD Licensing server list at it, so the two change together), KMS off (`stacks/winsrv` activates it), no SQL Server or TRZ Pro (they stayed on VM 300, Viktor 2026-12-27), `vm300_own_desktops` (the Server screen rules above) and `vm300_firewall_on`. Windows Firewall stays on for every profile, and the playbook's rules, which name no profile, admit SSH and Windows-MCP from the devvm, windows_exporter and Windows T3 from the cluster nodes, the relays, Remote Desktop and ping from anywhere. The RD Session Host role's own rules also admit SMB (445) and RPC (135). The playbook's defaults are VM 300's, for the rollback. SSH on a rebuilt machine comes from `python3 scripts/vm300-bootstrap.py --vmid 301`. Office LTSC 2024 and Project 2024 are installed without activation; Viktor activates them.

Prometheus scrapes the exporter (job `vm300`) and probes the relay and T3 ports (job `vm300-endpoints`). The rules in group "VM 300" (`stacks/monitoring`, matching process owners as `WINSRV\<user>`, all `warning`, 25 minutes to cover a cold boot) fire when Emo has no session, when his iVMS server, a relay, a Windows T3 or a user's Windows-MCP server is not running, when a port does not answer, when the guest agent, sshd or Mesh Agent is stopped, when C: has under 10 GB free, and when the backup, the prune or the drift check fails or goes stale. Viber Desktop is not watched: the relay quits it after 30 idle minutes by design. `vm300-drift-check.timer` on the devvm runs the playbook with `--check --skip-tags secrets` at 05:30 UTC and pushes the verdict; `VM300Drift` means the machine changed outside the playbook.

Bambu Studio in wizard's session is signed in to emo's Bambu account (user folder 287058190) and sends prints to the Sofia P2S through the Bambu cloud; the lithophane skill (`.agents/skills/lithophane`) drives it through `vm300-windows`. The machine has no GPU: `bambu-studio.exe` loads the Mesa `opengl32.dll` from its own `mesa` folder, so it starts with no extra setup, but loads and slices slowly (about 2 minutes each for a lithophane). The sign-in and the synced presets live in `C:\Users\wizard\AppData\Roaming\BambuStudio`, outside the nightly backup; after a rebuild, signing in again (a code goes to emo's email) brings both back.

Never restart the QEMU guest agent through a guest exec: the restart runs as the agent's child and dies with it, which leaves the agent stopped.
