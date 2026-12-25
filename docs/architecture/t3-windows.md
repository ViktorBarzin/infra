# Windows linked environments (VM 300)

Each devvm user's T3 is linked to their own T3 server on VM 300, so their agents can build, test and drive Windows apps there like on any other machine. In T3, a delegated task or `t3_thread_launch` with the Windows `environmentId` runs on Windows. Decision and trade-offs: ADR-0054. Plan: `docs/plans/2026-12-22-t3-windows-linked-environments.md`.

## How it fits together

| Part | Where | What |
|---|---|---|
| Route | `stacks/t3code/windows.tf` | `t3-windows.viktorbarzin.me` (wizard) and `t3-windows-emo.viktorbarzin.me` (emo): `dns_type = "internal"`, `auth = "app"`, Middleware `t3-windows-devvm-only` (`10.0.10.10/32`), Service + Endpoints to `192.168.1.230:3773` / `:3774` |
| Windows T3 | VM 300 | `C:\ProgramData\t3-windows\current\t3.exe serve --host 0.0.0.0 --port <p> --base-dir C:\Users\<u>\.t3`, from the logon task `\t3-windows\t3-serve-<u>`. The task runs elevated in the user's own session, so it runs only while that user is signed in. |
| Firewall | VM 300 | rule `t3-windows`: TCP 3773-3774 from `10.0.20.0/24` (Traefik's backend traffic leaves from the node IPs) |
| Claude | per Windows user | native Claude Code in `%USERPROFILE%\.local\bin`, signed in to the Pool with the user's Client key (`settings.json` `env.ANTHROPIC_BASE_URL` + `ANTHROPIC_AUTH_TOKEN`), Windows-MCP (`uv tool install --python 3.14 windows-mcp`, run as `windows-mcp.exe serve`, `MCP_TIMEOUT=120000`), instructions in `%USERPROFILE%\.claude\CLAUDE.md` (from `scripts/windows-t3/CLAUDE.md`) |
| Git | per Windows user | the devvm user's git name/email and the first Forgejo and GitHub lines of their `~/.git-credentials`, in `credential.helper store`. The `gh` token stays on the devvm. |
| Versions | VM 300 | the hourly SYSTEM task `\t3-windows\update` runs `update.ps1`: it reads the devvm's `serverVersion` from `https://t3.viktorbarzin.me/.well-known/t3/environment`, fetches that `win32-x64` build from the T3 GitHub release and switches the `current` junction. It defers while any T3 user has a `claude.exe` running, and rolls back if a server does not answer with the new version within 90 s. Log: `C:\ProgramData\t3-windows\update.log`. |
| Machine tools | VM 300 | Node 24 LTS (system-wide MSI) and Git for Windows |

Links last 30 days from their last use: each call over a link renews its session (T3's `PeerMcpClient` records the peer's new expiry), so only a link left unused for 30 days expires; `windows-t3-deploy.py link` relinks it.

Accounts: devvm `wizard` → Windows `wizard` (Pool key `client_key_wizard`), devvm `emo` → Windows `Emo` (`client_key_emo`). A link runs the linker's agents as the Windows account, so no devvm user links to another user's Windows T3.

## The screen

Win10 Pro shows one desktop at a time. GUI work takes the console lock first: `C:\ProgramData\t3-windows\console.ps1 take|release|status -Owner <name>`. `take` waits up to 10 minutes, refuses while Emo has used his session in the last 30 minutes, and moves the caller's session to the console through the SYSTEM task `\t3-windows\console-switch` (`tscon` to another user's session needs SYSTEM). `release` hands the console back to the session that had it before. The lock is `C:\ProgramData\t3-windows\console\lock.json`, with a 30-minute lease; a lock whose holder's session no longer exists is stale and taken over.

### Windows-MCP for devvm agents

A Claude session on the devvm can drive its user's own Windows desktop directly, without a Windows T3 thread. Each user's Windows-MCP also runs as an HTTP server in that user's session:

| User | Port | Token (Vault) | Logon task | On the devvm |
|---|---|---|---|---|
| wizard | 8767 | `secret/vm300-windows-mcp` | `\t3-windows\windows-mcp-wizard` | `vm300-windows` in `~wizard/.agents/mcp.json`, synced to his Claude, Codex and Pi |
| Emo | 8768 | `secret/emo/vm300-windows-mcp` (his own tree) | `\t3-windows\windows-mcp-Emo` | `vm300-windows` in `~emo/.agents/mcp.json`, synced to his Claude, Codex and Pi |

The task runs `windows-mcp.exe serve --transport streamable-http --stateless-http --no-control --port <port> --ip-allowlist 10.0.10.10`, elevated, through `cmd /c`, which first reads the token from `C:\ProgramData\windows-mcp\<user>.key` (SYSTEM and Administrators only) into `WINDOWS_MCP_AUTH_KEY`. A request without the user's token gets 401; another user's token also gets 401. The firewall rules `windows-mcp-<user>` are meant to admit only the devvm, but they filter nothing today: the Windows Firewall Private and Public profiles are off and the VM's network is Private (checked 2026-12-25). What limits access is the token and `--ip-allowlist`. The same holds for every other rule in `playbooks/vm300.yml`, SSH included. To stop a server for real, stop its process, not only the task: `Stop-ScheduledTask` ends the `cmd` wrapper and leaves the uv `python` serving the port. Use `Get-Process windows-mcp,python -IncludeUserName | ? UserName -like '*<User>' | Stop-Process -Force`, then `Start-ScheduledTask` to bring it back. To rotate a token, write a new one to its Vault path, run the playbook with `--tags windows-mcp` (it restarts the server whose token file changed), and put the new value in that user's `~/.agents/mcp.json`. `--no-control` is required: Windows-MCP's control mode exits at start when the session is not on the console ("No active interactive desktop for physical input control"), and a disconnected session is normal here. All of this is in `playbooks/vm300.yml` (tag `windows-mcp`). New sessions see the tools (Screenshot, Snapshot, Click, Type, Shortcut, PowerShell and more); `homelab how "drive the windows vm desktop"` gives agents the rules below.

The lock rules still apply. Take the screen through the server's own `PowerShell` tool (`powershell -NoProfile -File C:\ProgramData\t3-windows\console.ps1 take -Owner <name> -WaitSeconds 60`): that process runs in wizard's session, so `take` moves that session to the console. Over SSH, `take` would act on the SSH session instead. Release the same way when done.

`-NoSwitch` takes or frees only the lock and leaves the console alone. SYSTEM callers that move the console themselves use it: the `second-signin` boot task (`scripts/vm300/second-signin.ps1`, which goes ahead after 5 minutes so Emo's apps start) and `viber-relay-deploy.py`'s relay restart (which leaves `wizard` detached when the lock is busy). The Viber relays take the lock around each send (owner `viber-relay-<user>`).

## Operate

| Task | Command |
|---|---|
| Install or repair the machine side, re-runnable | `ansible-playbook -i playbooks/inventory.ini playbooks/vm300.yml` |
| Install or repair one user's T3, re-runnable | `python3 scripts/windows-t3-deploy.py setup [--account wizard\|emo]` |
| Link a devvm user's T3 (once) | `python3 scripts/windows-t3-deploy.py link --account <name>` |
| Is each server up, which version | `python3 scripts/windows-t3-deploy.py status` |
| Who holds the screen | on VM 300: `powershell -File C:\ProgramData\t3-windows\console.ps1 status` |
| Unlink | in the devvm user's T3: Settings, Sharing & access, or on Windows under Authorized clients |
| Before a VM 300 restart | `python3 scripts/windows-t3-deploy.py before-restart`: sets the RAM (`VM_MEMORY_MB`) as a pending change and records the apps in each user's session to `C:\ProgramData\t3-windows\session-apps.json` |
| Restart | a Proxmox stop/start: `qm reboot 300` or `POST /nodes/pve/qemu/300/status/reboot`. A restart from inside Windows does not apply pending changes |
| After the restart | `python3 scripts/windows-t3-deploy.py after-restart`: waits for the guest agent, waits for the `second-signin` boot task to sign Emo in (and runs it once more if he is still missing after 12 minutes), starts Emo's recorded apps that are still missing (his logon tasks normally start them), then checks both T3 servers. A check, not a required step |

After a VM 300 restart Windows signs only `wizard` in by itself (autologon); the `second-signin` boot task signs Emo in (`docs/architecture/viber.md`, "After a VM 300 reboot"). An RDP sign-in for Emo does not work: Win10 Pro asks the console user to give way and, with no answer within 30 s, refuses the newcomer. `wizard` can RDP in and take over its own session because `ForceAutoLogon` is `0`. With `1`, Winlogon signs `wizard` back in on the console about 3 s after the RDP client takes the session, and the client gets "another connection was made" (0x5). `second-signin` sets it to `1` only during its hand-over.

At Emo's logon his apps start by themselves: Viber from his startup list, his Viber relay and his Windows T3 from their logon tasks, and his iVMS-4200 and Hikvision's `LocalServiceControl.exe` from the logon tasks `\vm300-apps\ivms-Emo` and `\vm300-apps\localservicecontrol-Emo` (`playbooks/vm300.yml`). Those run elevated (RunLevel Highest), so no UAC prompt waits on the screen. The iVMS task runs `scripts/vm300/ivms-start.ps1`, which starts the iVMS server (`Framework.S`, port 8080) first and the client once the server listens: on a cold boot the server took 3.5 minutes, and a client started alone gave up and waited on its "Connect Server" dialog. iVMS then logs itself in. `LocalServiceControl.exe` (the browser plugin for the Hikvision web pages) runs one copy per machine and relaunches itself elevated, which left a UAC prompt at every logon; its `HKLM` Run entry is switched off with Windows' own startup toggle (Explorer `StartupApproved\Run32`, as Task Manager's "Disable" does), and Emo's logon task starts it instead. Two cold boots on 2026-12-23 brought Emo, his iVMS, Viber, relay and Windows T3 back with nobody touching the VM, about 12 minutes after the reboot.

## Ansible, backup and alerts

Since 2026-12-23 VM 300 is an Ansible host (ADR-0056, `docs/plans/2026-12-23-vm300-as-code.md`). `playbooks/vm300.yml` reaches it over Windows' own OpenSSH Server, as `wizard` with the devvm's key; its firewall rule admits `10.0.10.10` only and password logins are off. A blank or rebuilt Windows gets SSH first through the guest agent: `python3 scripts/vm300-bootstrap.py`. The playbook owns SSH access, the nightly restic backup (`docs/runbooks/vm300-restore.md`), windows_exporter 0.32.2 on `:9182`, the accounts, machine settings (pagefile, power, RDP, KMS, Windows Update on Sundays 04:00, no Copilot, Storage Sense), app installs (Bambu Studio among them), start-up (autologon, `second-signin`, the logon tasks) and the machine side of T3 and the Viber relays. Installs are present-only: the playbook installs a missing app from `/mnt/backup/vm300-installers` on the PVE host and never upgrades one. iVMS-4200, Hikvision's LocalServiceComponents, BabyWare and Viber have no silent install; on a rebuild the playbook stops and lists them as manual steps. The Python deployers ship releases (`update`) and do per-user T3 setup and linking.

Prometheus scrapes the exporter (job `vm300`) and probes the relay and T3 ports (job `vm300-endpoints`). The rules in group "VM 300" (`stacks/monitoring`, all `warning`, 25 minutes to cover a cold boot) fire when Emo has no session, when his iVMS server, a relay, a Windows T3 or a user's Windows-MCP server is not running, when a port does not answer, when SQL Server, the guest agent, sshd or Mesh Agent is stopped, when C: has under 10 GB free, and when the backup, the prune or the drift check fails or goes stale. Viber Desktop is not watched: the relay quits it after 30 idle minutes by design. `vm300-drift-check.timer` on the devvm runs the playbook with `--check --skip-tags secrets` at 05:30 UTC and pushes the verdict; `VM300Drift` means the machine changed outside the playbook.

Bambu Studio in wizard's session is signed in to emo's Bambu account (user folder 287058190) and sends prints to the Sofia P2S through the Bambu cloud; the lithophane skill (`.agents/skills/lithophane`) drives it through `vm300-windows`. VM 300 has no GPU: `bambu-studio.exe` loads the Mesa `opengl32.dll` from its own `mesa` folder, so it starts with no extra setup, but loads and slices slowly (about 2 minutes each for a lithophane). The sign-in and the synced presets live in `C:\Users\wizard\AppData\Roaming\BambuStudio`, outside the nightly backup; after a rebuild, signing in again (a code goes to emo's email) brings both back.

Never restart the QEMU guest agent through a guest exec: the restart runs as the agent's child and dies with it, which leaves the agent stopped.
