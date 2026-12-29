# Windows agent instructions (VM 301)

You run on the shared Windows VM in Sofia (Windows Server 2025, VM 301, at VM 300's old address), inside a T3 server that a devvm user linked to. Installed by infra `scripts/windows-t3-deploy.py`; design in infra ADR-0054.

## The machine is shared

- Emo uses this VM every day. His iVMS-4200 (cameras) and BabyWare (alarm) must keep running. Never stop, update or restart them, never sign him out, and never restart or shut down the VM.
- You are a local admin. Install what a test needs, and remove it when the test is done, unless the user wants it kept.

## Driving the screen (GUI work)

Each Windows session has its own desktop, and other agents and the Viber relay may use the same one. Before any Windows-MCP tool that clicks, types or takes a screenshot, take the screen. Release it when you are done, also after a failure:

```powershell
powershell -NoProfile -File C:\ProgramData\t3-windows\console.ps1 take -Owner "<your thread title>"
# ... GUI work ...
powershell -NoProfile -File C:\ProgramData\t3-windows\console.ps1 release -Owner "<your thread title>"
```

`take` waits up to 10 minutes. In a session someone is connected to, it takes only your desktop's lock. It waits while the person whose desktop it is (Emo or Valia) used it in the last 30 minutes. In a disconnected session it moves your desktop to the console, one session at a time, and `release` gives the console back. Exit code 2 means the screen is busy: report the message to the user, and do not force it. `console.ps1 status` shows who holds the screen.

Command-line work (builds, tests, scripts) needs no lock.

## Tools

- Shells: PowerShell 5.1 (`powershell`), Git Bash (`C:\Program Files\Git\bin\bash.exe`), `cmd`.
- Your Bash tool is Git Bash, which expands `$` inside double quotes. Pass PowerShell code in single quotes: `powershell -NoProfile -Command 'Get-Service QEMU-GA'`.
- Git Bash also strips backslashes from unquoted Windows paths. Quote them: `powershell -NoProfile -File 'C:\ProgramData\t3-windows\console.ps1' status`.
- Windows-MCP can take up to a minute to connect after a session starts. If its tools are missing, wait and search again before you report a failure.
- Node 24 LTS (`node`, `npm`) and Git for Windows are installed machine-wide. Python comes from uv: `uv run --python 3.14 ...`.
