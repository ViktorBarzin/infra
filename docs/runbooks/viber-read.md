# Viber read (`homelab message --via viber`)

Read-only access to Viktor's own Viber messages for agents. Viber has no web
client and its Desktop database is encrypted, so this does not drive a browser
like WhatsApp/Messenger/Instagram. Instead a Windows host keeps Viber Desktop
signed in, a frida live-export copies Viber's own already-unlocked database to a
plaintext SQLite file, and that file is synced to the devvm and parsed there.

There is **no send** on Viber. It carries the highest, least-reversible ban
exposure of the four messaging platforms and has no supported automation path,
so homelab only ever copies the database out.

## Commands

```
homelab message contacts --via viber [--search <q>] [--cached]
homelab message read --via viber --to "<chat name>" [--limit N] [--cached]
homelab message viber-sync        # refresh the local copy without reading
```

- `--to` is the chat name as `contacts` prints it: a 1:1 shows the contact, a
  group shows the group name. A unique substring also matches.
- By default `read`/`contacts` first refresh from the host (a few seconds).
  `--cached` skips that and reads the last sync at
  `~/.local/share/homelab/viber/viber_export.db` (mode 600), with the account's
  own number in `self_number.txt` beside it.

## How it works

```
devvm (homelab message)                     VM 300 (Windows, 192.168.1.230)
  message_viber_sync.py                        Viber Desktop  (signed in as wizard)
    │  Proxmox guest agent (token: Vault         │  frida live-export:
    │  secret/viktor proxmox_pm_api_token_*)      │  ATTACH DATABASE '' KEY ''
    ├─ schtasks /Run claude-viber-exp ───────────┤  CREATE TABLE vplain.X AS SELECT * FROM X
    ├─ poll exp_log.txt for DONE/DBSIZE          │  → vtool\export\viber_export.db (plaintext)
    ├─ split on host, pull chunks, verify SHA    │
    └─ write viber_export.db + self_number.txt   │
  message_viber.py  → parse + print
```

- The guest agent runs as SYSTEM and cannot attach frida to Viber in the
  interactive session, so the export runs as a **scheduled task as `wizard`,
  interactive** (`/IT`). The sync only triggers it and pulls the result.
- The export reads Viber's own unlocked SQLCipher connection. It needs **no
  key**. Offline decryption of a copied `viber.db` does not work on modern Viber
  (29.x): the key is transformed internally (confirmed 2026-12-21; a page-1
  AES-256-OFB attempt from the Windows SID produced no valid SQLite page).
- Guest-agent `file-read` times out on multi-MB files, so the DB is split into
  350 KB chunks on the host and reassembled here, checked against a SHA-256.

## Host prerequisites (VM 300)

State as built 2026-12-21, under `C:\ProgramData\claude-viber`:

- `vtool\` — [ViberPC-Export](https://github.com/r0073rr0r/ViberPC-Export)
  (GPL-3.0, `viber.py` + `viberkit\`) plus `uv.exe`, a venv at `vtool\venv`, and
  its base Python under `C:\ProgramData\claude-viber\py` (shared path, readable
  by the wizard account — it must not live under a per-user profile). frida
  17.32.1.
- `run_export.ps1` — runs `venv\Scripts\python viber.py export`, writing
  `vtool\export\viber_export.db` and `exp_log.txt` with `DONE` and `DBSIZE`
  markers.
- Scheduled task `claude-viber-exp` → `wscript run5.vbs` → `run_export.ps1`,
  registered `/RU wizard /IT /RL LIMITED`. Persists across reboot.

Rebuild from scratch:

```powershell
# as wizard on VM 300, in C:\ProgramData\claude-viber
Invoke-WebRequest https://github.com/astral-sh/uv/releases/latest/download/uv-x86_64-pc-windows-msvc.zip -OutFile vtool\uv.zip
Expand-Archive vtool\uv.zip vtool -Force
$env:UV_PYTHON_INSTALL_DIR="C:\ProgramData\claude-viber\py"
vtool\uv.exe python install 3.12
vtool\uv.exe venv vtool\venv --python 3.12 --python-preference only-managed
vtool\uv.exe pip install --python vtool\venv\Scripts\python.exe frida frida-tools
git clone https://github.com/r0073rr0r/ViberPC-Export vtool   # viber.py + viberkit\
```

`run_export.ps1` (write to `C:\ProgramData\claude-viber\run_export.ps1`):

```powershell
$d='C:\ProgramData\claude-viber'; $t="$d\vtool"; $py="$t\venv\Scripts\python.exe"
Set-Location $t
Remove-Item "$t\export\viber_export.db" -ErrorAction SilentlyContinue
& $py viber.py export --timeout 150 *>&1 | Out-File -Encoding utf8 "$d\exp_log.txt"
"EXIT $LASTEXITCODE" | Add-Content "$d\exp_log.txt"
if (Test-Path "$t\export\viber_export.db") { "DBSIZE " + (Get-Item "$t\export\viber_export.db").Length | Add-Content "$d\exp_log.txt" }
"DONE" | Add-Content "$d\exp_log.txt"
```

Register the on-demand task (runs as the interactive wizard so frida can attach):

```powershell
Set-Content -Encoding ASCII "$d\run5.vbs" 'CreateObject("WScript.Shell").Run "powershell -NoProfile -ExecutionPolicy Bypass -File C:\ProgramData\claude-viber\run_export.ps1", 0, False'
schtasks /Create /TN claude-viber-exp /TR "wscript.exe C:\ProgramData\claude-viber\run5.vbs" /SC ONCE /ST 23:59 /RU wizard /IT /RL LIMITED /F
```

The devvm `homelab message viber-sync` triggers this task, waits for its `DONE`
marker, then splits and pulls `export\viber_export.db`.

## Operational notes

- The export needs **Viber running and signed in** and the **wizard session
  active** (console) on VM 300. If the session is disconnected, reconnect it to
  the console first; `run_export.ps1`/the sync reconnect a disconnected wizard
  session automatically before launching.
- One attempt per run; the sync fails with a clear message if the export does
  not finish in ~210 s (Viber not running, not signed in, or no active session).
- VM 300 is shared with Viktor (iVMS, Bambu, BabyWare). The tool is confined to
  `C:\ProgramData\claude-viber` and the `claude-viber-exp` task.

## Consent and scope

These are Viktor's own Viber messages on his own account and host. Group chats
(e.g. "Колеви и Барзини") contain family members' messages; treat their contents
as private, the same as any other personal data this account can read.

## Why not the alternatives

- **Viber bot API** — new bots since 2024-02-05 need a commercial contract
  (~EUR 100/mo per bot) and a bot sees only its own chat, never personal chats.
- **Offline DB decryption** — the key is transformed on modern Viber; a copied
  `viber.db` will not open with SQLCipher or a captured hexkey.
- **Re-linking Viber Desktop as a new device** — Viber refused new-device
  activation for the account under test (2026-12-20, server-side
  "contact support" error), so the live-export on an already-linked desktop is
  the reliable path.

Design context: `docs/plans/2026-07-20-homelab-message-personal-messaging-design.md`.
