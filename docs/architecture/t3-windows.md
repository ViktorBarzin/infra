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

Accounts: devvm `wizard` → Windows `wizard` (Pool key `client_key_wizard`), devvm `emo` → Windows `Emo` (`client_key_emo`). A link runs the linker's agents as the Windows account, so no devvm user links to another user's Windows T3.

## The screen

Win10 Pro shows one desktop at a time. GUI work takes the console lock first: `C:\ProgramData\t3-windows\console.ps1 take|release|status -Owner <name>`. `take` waits up to 10 minutes, refuses while Emo has used his session in the last 30 minutes, and moves the caller's session to the console through the SYSTEM task `\t3-windows\console-switch` (`tscon` to another user's session needs SYSTEM). `release` hands the console back to the session that had it before. The lock is `C:\ProgramData\t3-windows\console\lock.json`, with a 30-minute lease.

The Viber relay does not take the lock yet. It still needs `wizard` on the console when it sends.

## Operate

| Task | Command |
|---|---|
| Install or repair, re-runnable | `python3 scripts/windows-t3-deploy.py setup [--account wizard\|emo]` |
| Link a devvm user's T3 (once) | `python3 scripts/windows-t3-deploy.py link --account <name>` |
| Is each server up, which version | `python3 scripts/windows-t3-deploy.py status` |
| Who holds the screen | on VM 300: `powershell -File C:\ProgramData\t3-windows\console.ps1 status` |
| Unlink | in the devvm user's T3: Settings, Sharing & access, or on Windows under Authorized clients |

After a VM 300 restart only `wizard` signs in automatically (the Viber relay's autologon), so Emo's T3 stays down until Emo signs in.
