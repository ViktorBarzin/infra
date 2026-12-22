#!/usr/bin/env python3
"""Install the Windows linked environments on VM 300 (ADR-0054).

  windows-t3-deploy.py setup  [--account wizard|emo|all]   # machine + per-user install, start T3
  windows-t3-deploy.py link   [--account wizard|emo|all]   # link the devvm user's T3 to its Windows T3
  windows-t3-deploy.py status                              # each Windows T3's descriptor, via its route
  windows-t3-deploy.py before-restart                      # set VM 300's RAM (pending), record each user's apps
  windows-t3-deploy.py after-restart                       # sign Emo back in, restart missing apps, check T3

A VM 300 restart must be a Proxmox stop/start (`qm reboot 300` or the API's
status/reboot): a restart from inside Windows does not apply pending changes.
After it only wizard signs in by itself (the Viber relay's autologon), so
after-restart signs the other accounts in over RDP (xvfb-run xfreerdp3, the
password on stdin), hands the console back to wizard, and starts any app that
ran in a user's session before the restart and is missing now.

Each devvm user gets their own T3 server on VM 300 under their own Windows
account, reached from the devvm at https://<host> (stacks/t3code/windows.tf).
`setup` is safe to re-run: it installs what is missing and rewrites the config.

Machine-wide (as SYSTEM): Node 24 LTS, Git for Windows, the firewall rule, the
console lock (scripts/windows-t3/console*.ps1), the hourly self-update task
(update.ps1, which keeps T3 on the devvm's version) and one T3 logon task per
account. Per account (as that Windows user): Claude Code with the user's Pool
Client key, uv, Windows-MCP, the agent instructions, and the user's devvm git
identity and Forgejo/GitHub credentials (never the gh CLI token).

Talks to the VM only through the Proxmox guest agent (scripts/pve_guest.py).
Secrets come from Vault and the devvm user's ~/.git-credentials; they reach the
VM as a file in the user's own profile that the user-side step reads and deletes.
"""
import argparse, hashlib, json, os, subprocess, sys, time, urllib.error, urllib.parse, urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pve_guest import CTX, PVE_API, Guest, vault

HERE = os.path.dirname(os.path.abspath(__file__))
ASSETS = os.path.join(HERE, "windows-t3")
NODE, VMID = "pve", 300
ROOT = r"C:\ProgramData\t3-windows"
CLUSTER_NODES = "10.0.20.0/24"  # Traefik's backend traffic leaves from the node IPs

ACCOUNTS = {
    "wizard": {"winuser": "wizard", "port": 3773, "host": "t3-windows.viktorbarzin.me",
               "pool_key": "client_key_wizard", "vault_winpw": None},  # autologon signs wizard in
    "emo": {"winuser": "Emo", "port": 3774, "host": "t3-windows-emo.viktorbarzin.me",
            "pool_key": "client_key_emo", "vault_winpw": "secret/emo/vm300-windows-emo"},
}
CONSOLE_USER = "wizard"   # holds the console after a restart (autologon)
VM_MEMORY_MB = 12288
VM_IP = "192.168.1.230"
POOL_URL = "https://ai.viktorbarzin.me"
GIT_HOSTS = ("forgejo.viktorbarzin.me", "github.com")


def ps_str(s):
    """A PowerShell single-quoted string literal."""
    return "'" + s.replace("'", "''") + "'"


def check(g, script, what, timeout=600):
    if len(script) > 1500:
        # The guest agent refuses long command lines ("Failed to execute helper
        # program"), so a long script goes to a file and runs from there.
        path = rf"{ROOT}\run-{time.time_ns()}.ps1"
        g.write(script.encode("utf-8-sig"), path)
        script = f"try {{ & '{path}' }} finally {{ Remove-Item '{path}' -Force -ErrorAction SilentlyContinue }}"
    rc, out, err = g.exec_ps(script, timeout)
    if rc != 0:
        sys.exit(f"{what} failed (rc {rc}):\n{out}\n{err}")
    return out


def as_devvm_user(user, cmd, **kw):
    """Run a command as a devvm OS user (wizard runs directly, others via sudo)."""
    if user != os.environ.get("USER"):
        cmd = ["sudo", "-n", "-u", user, "-H", "--"] + cmd
    return subprocess.run(cmd, capture_output=True, text=True, cwd="/tmp", **kw)


UA = {"User-Agent": "T3Code/1 (windows-t3-deploy)"}  # the edge refuses Python's default UA


def devvm_version():
    req = urllib.request.Request("https://t3.viktorbarzin.me/.well-known/t3/environment", headers=UA)
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.load(r)["serverVersion"]


def node24_msi_url():
    with urllib.request.urlopen(urllib.request.Request("https://nodejs.org/dist/index.json", headers=UA), timeout=20) as r:
        rel = next(x for x in json.load(r) if x["version"].startswith("v24.") and x["lts"])
    v = rel["version"]
    return v, f"https://nodejs.org/dist/{v}/node-{v}-x64.msi"


def git_installer_url():
    r = subprocess.run(["gh", "api", "repos/git-for-windows/git/releases/latest", "--jq",
                        '.assets[] | select(.name | test("^Git-[0-9.]+-64-bit\\\\.exe$")) | .browser_download_url'],
                       capture_output=True, text=True)
    url = r.stdout.strip().splitlines()[0] if r.stdout.strip() else ""
    if not url:
        sys.exit(f"could not find the Git for Windows installer: {r.stderr.strip()}")
    return url


# --- machine-wide ------------------------------------------------------------

def machine(g):
    print("machine: files")
    check(g, f"""
$ErrorActionPreference='Stop'
New-Item -ItemType Directory -Force -Path '{ROOT}','{ROOT}\\console','{ROOT}\\versions' | Out-Null
icacls '{ROOT}\\console' /grant '*S-1-5-32-545:(OI)(CI)M' | Out-Null   # Users may take the lock
""", "create dirs")
    files = {name: open(os.path.join(ASSETS, name), "rb").read()
             for name in ("console.ps1", "console-switch.ps1", "update.ps1", "CLAUDE.md")}
    accounts = [{"winuser": a["winuser"], "port": a["port"], "task": f"t3-serve-{a['winuser']}"} for a in ACCOUNTS.values()]
    files["accounts.json"] = json.dumps(accounts, indent=1).encode()
    have = json.loads(check(g, f"""
# a shared read: Get-FileHash fails silently on a file another process holds open for writing
$sha = [Security.Cryptography.SHA256]::Create(); $h = @{{}}
Get-ChildItem '{ROOT}' -File | ForEach-Object {{
  $fs = [IO.File]::Open($_.FullName, 'Open', 'Read', 'ReadWrite,Delete')
  try {{ $h[$_.Name] = -join ($sha.ComputeHash($fs) | ForEach-Object {{ $_.ToString('x2') }}) }} finally {{ $fs.Close() }}
}}
$h | ConvertTo-Json -Compress
""", "hash files").strip() or "{}")
    for name, data in files.items():  # rewrite only what changed
        if have.get(name) != hashlib.sha256(data).hexdigest():
            g.write(data, f"{ROOT}\\{name}")
            print(f"  wrote {name}")

    v, msi = node24_msi_url()
    print(f"machine: Node {v}")
    check(g, f"""
$ErrorActionPreference='Stop'; $ProgressPreference='SilentlyContinue'
$have = try {{ & 'C:\\Program Files\\nodejs\\node.exe' -v }} catch {{ '' }}
if ($have -ne '{v}') {{
  $f = "$env:TEMP\\node-{v}-x64.msi"
  Invoke-WebRequest -UseBasicParsing -Uri '{msi}' -OutFile $f
  $p = Start-Process msiexec.exe -ArgumentList '/i',$f,'/qn','/norestart' -Wait -PassThru
  Remove-Item $f -Force
  if ($p.ExitCode -notin 0,3010) {{ throw "msiexec exit $($p.ExitCode)" }}
}}
& 'C:\\Program Files\\nodejs\\node.exe' -v
""", "install Node", 900)

    print("machine: Git for Windows")
    url = git_installer_url()
    check(g, f"""
$ErrorActionPreference='Stop'; $ProgressPreference='SilentlyContinue'
if (-not (Test-Path 'C:\\Program Files\\Git\\cmd\\git.exe')) {{
  $f = "$env:TEMP\\git-setup.exe"
  Invoke-WebRequest -UseBasicParsing -Uri '{url}' -OutFile $f
  $p = Start-Process $f -ArgumentList '/VERYSILENT','/NORESTART','/NOCANCEL','/SP-','/SUPPRESSMSGBOXES' -Wait -PassThru
  Remove-Item $f -Force
  if ($p.ExitCode -ne 0) {{ throw "git setup exit $($p.ExitCode)" }}
}}
& 'C:\\Program Files\\Git\\cmd\\git.exe' --version
""", "install Git", 900)

    print("machine: firewall and tasks")
    ports = ",".join(str(a["port"]) for a in ACCOUNTS.values())
    serve_tasks = "\n".join(f"""
$a = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument '--headless "{ROOT}\\current\\t3.exe" serve --host 0.0.0.0 --port {a['port']} --base-dir "C:\\Users\\{a['winuser']}\\.t3"'
$p = New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\\{a['winuser']}" -LogonType Interactive -RunLevel Highest
$t = New-ScheduledTaskTrigger -AtLogOn -User "$env:COMPUTERNAME\\{a['winuser']}"
Register-ScheduledTask -Force -TaskPath '\\t3-windows\\' -TaskName 't3-serve-{a['winuser']}' -Action $a -Principal $p -Trigger $t -Settings $serveSet | Out-Null
""" for a in ACCOUNTS.values())
    check(g, f"""
$ErrorActionPreference='Stop'
Get-NetFirewallRule -DisplayName 't3-windows' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName 't3-windows' -Direction Inbound -Protocol TCP -LocalPort {ports} -RemoteAddress {CLUSTER_NODES} -Action Allow | Out-Null

$sys = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$ps = 'powershell.exe'
$set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
$a = New-ScheduledTaskAction -Execute $ps -Argument '-NoProfile -ExecutionPolicy Bypass -File "{ROOT}\\console-switch.ps1"'
Register-ScheduledTask -Force -TaskPath '\\t3-windows\\' -TaskName 'console-switch' -Action $a -Principal $sys -Settings $set | Out-Null
$svc = New-Object -ComObject Schedule.Service; $svc.Connect()
$svc.GetFolder('\\t3-windows').GetTask('console-switch').SetSecurityDescriptor('D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;GRGX;;;AU)', 0)

$a = New-ScheduledTaskAction -Execute $ps -Argument '-NoProfile -ExecutionPolicy Bypass -File "{ROOT}\\update.ps1"'
$t = New-ScheduledTaskTrigger -Once -At (Get-Date).Date.AddMinutes(17) -RepetitionInterval (New-TimeSpan -Hours 1)
Register-ScheduledTask -Force -TaskPath '\\t3-windows\\' -TaskName 'update' -Action $a -Principal $sys -Trigger $t -Settings $set | Out-Null

$serveSet = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
{serve_tasks}
'ok'
""", "firewall and tasks")


# --- per account ---------------------------------------------------------------

def git_payload(devvm_user):
    r = as_devvm_user(devvm_user, ["cat", f"/home/{devvm_user}/.git-credentials"])
    creds = []
    for host in GIT_HOSTS:  # the first line per host is the one git uses on the devvm
        line = next((l for l in r.stdout.splitlines() if l.rstrip("/").endswith("@" + host)), None)
        if line:
            creds.append(line.strip())
    ident = {k: as_devvm_user(devvm_user, ["git", "config", "--global", "--get", f"user.{k}"]).stdout.strip()
             for k in ("name", "email")}
    return creds, ident


USER_SCRIPT = r"""
$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
$home_ = $env:USERPROFILE
$payloadPath = "$home_\AppData\Local\t3-windows\payload.json"
$p = Get-Content $payloadPath -Raw | ConvertFrom-Json
Remove-Item $payloadPath -Force
$bin = "$home_\.local\bin"
$env:Path = "$bin;C:\Program Files\Git\cmd;C:\Program Files\nodejs;$env:Path"

function Merge-Json($path, [scriptblock]$edit) {
  $o = if (Test-Path $path) { Get-Content $path -Raw | ConvertFrom-Json } else { [pscustomobject]@{} }
  $o = & $edit $o
  New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
  [IO.File]::WriteAllText($path, ($o | ConvertTo-Json -Depth 20), (New-Object Text.UTF8Encoding $false))
}
function Set-Prop($o, $name, $value) { $o | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force; $o }
# Windows PowerShell turns a native command's stderr into an error under 'Stop'; judge natives by exit code
function Native([string]$what, [scriptblock]$cmd) {
  $ErrorActionPreference = 'Continue'
  $o = & $cmd 2>&1 | ForEach-Object { "$_" }
  if ($LASTEXITCODE) { throw "$what failed ($LASTEXITCODE): $($o -join ' | ')" }
}

# Claude Code (native) and uv
# each installer runs in a child shell: the uv one ends with `exit`, which would end this script
if (-not (Test-Path "$bin\claude.exe")) { Native 'claude install' { powershell -NoProfile -ExecutionPolicy Bypass -Command 'irm https://claude.ai/install.ps1 | iex' } }
if (-not (Test-Path "$bin\uv.exe")) { $env:UV_INSTALL_DIR = $bin; Native 'uv install' { powershell -NoProfile -ExecutionPolicy Bypass -Command 'irm https://astral.sh/uv/install.ps1 | iex' } }
if (-not (Test-Path "$bin\claude.exe") -or -not (Test-Path "$bin\uvx.exe")) { throw 'claude or uv did not install' }
Native 'python 3.14' { & "$bin\uv.exe" python install 3.14 }
# installed as a uv tool, so a session start runs it at once instead of resolving it (uvx timed out at 30 s)
Native 'windows-mcp' { & "$bin\uv.exe" tool install --python 3.14 --upgrade windows-mcp }
if (-not (Test-Path "$bin\windows-mcp.exe")) { throw 'windows-mcp.exe missing after uv tool install' }

# Claude: Pool sign-in, Windows-MCP, agent instructions
Merge-Json "$home_\.claude\settings.json" {
  param($o)
  $envs = if ($o.env) { $o.env } else { [pscustomobject]@{} }
  $envs = Set-Prop $envs 'ANTHROPIC_BASE_URL' $p.pool_url
  $envs = Set-Prop $envs 'ANTHROPIC_AUTH_TOKEN' $p.pool_key
  $envs = Set-Prop $envs 'MCP_TIMEOUT' '120000'   # Windows-MCP's first start on this VM is slow
  Set-Prop $o 'env' $envs
}
Merge-Json "$home_\.claude.json" {
  param($o)
  $o = Set-Prop $o 'hasCompletedOnboarding' $true
  $m = if ($o.mcpServers) { $o.mcpServers } else { [pscustomobject]@{} }
  $m = Set-Prop $m 'windows-mcp' ([pscustomobject]@{ type = 'stdio'; command = "$bin\windows-mcp.exe"; args = @('serve') })
  Set-Prop $o 'mcpServers' $m
}
$md = "$home_\.claude\CLAUDE.md"
$ours = Get-Content 'C:\ProgramData\t3-windows\CLAUDE.md' -Raw
if (-not (Test-Path $md) -or (Get-Content $md -TotalCount 1) -eq '# Windows agent instructions (VM 300)') {
  [IO.File]::WriteAllText($md, $ours, (New-Object Text.UTF8Encoding $false))
}

# git identity and credentials
$git = 'C:\Program Files\Git\cmd\git.exe'
Native 'git config' { & $git config --global user.name $p.git_name; & $git config --global user.email $p.git_email }
Native 'git config' { & $git config --global --replace-all credential.helper '' ; & $git config --global --add credential.helper store }
[IO.File]::WriteAllText("$home_\.git-credentials", (($p.git_creds -join "`n") + "`n"), (New-Object Text.UTF8Encoding $false))

# T3: use this Claude, no Codex
Merge-Json "$home_\.t3\userdata\settings.json" {
  param($o)
  $pi = if ($o.providerInstances) { $o.providerInstances } else { [pscustomobject]@{} }
  $pi = Set-Prop $pi 'claudeAgent' ([pscustomobject]@{ driver = 'claudeAgent'; displayName = 'Claude'; config = [pscustomobject]@{ binaryPath = "$bin\claude.exe" } })
  $pi = Set-Prop $pi 'codex' ([pscustomobject]@{ driver = 'codex'; enabled = $false; config = [pscustomobject]@{} })
  Set-Prop $o 'providerInstances' $pi
}
"claude $(& "$bin\claude.exe" --version)"
"uv $(& "$bin\uv.exe" --version)"
"git creds for: $(($p.git_creds | ForEach-Object { ($_ -split '@')[-1] }) -join ', ')"
"""


def run_as_user(g, winuser, script, timeout=1800):
    """Run a PowerShell script as a Windows user through a one-shot task in
    that user's signed-in session (no password needed; SYSTEM may not register
    an S4U task here), hidden by conhost --headless, and return its output."""
    nonce = str(int(time.time()))
    local = rf"C:\Users\{winuser}\AppData\Local\t3-windows"
    sp, op = rf"{local}\run-{nonce}.ps1", rf"{local}\run-{nonce}.out"
    check(g, f"New-Item -ItemType Directory -Force -Path {ps_str(local)} | Out-Null", "user dir")
    wrapped = (f"$ErrorActionPreference = 'Stop'\n$out = {ps_str(op)}\n"
               "try {\n  & {\n" + script + "\n  } *>&1 | ForEach-Object { \"$_\" } | Out-File -FilePath $out -Encoding utf8\n  exit 0\n"
               "} catch {\n  \"ERROR: $($_.Exception.Message)`n$($_.InvocationInfo.PositionMessage)\" | "
               "Out-File -FilePath $out -Append -Encoding utf8\n  exit 1\n}\n")
    g.write(wrapped.encode("utf-8-sig"), sp)
    out = check(g, f"""
$ErrorActionPreference='Stop'
$n = 'run-{nonce}'
$a = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument '--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{sp}"'
$p = New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\\{winuser}" -LogonType Interactive -RunLevel Highest
$s = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -Force -TaskPath '\\t3-windows\\' -TaskName $n -Action $a -Principal $p -Settings $s | Out-Null
Start-ScheduledTask -TaskPath '\\t3-windows\\' -TaskName $n
Start-Sleep 3
while ((Get-ScheduledTask -TaskPath '\\t3-windows\\' -TaskName $n).State -eq 'Running') {{ Start-Sleep 3 }}
$r = (Get-ScheduledTaskInfo -TaskPath '\\t3-windows\\' -TaskName $n).LastTaskResult
Unregister-ScheduledTask -TaskPath '\\t3-windows\\' -TaskName $n -Confirm:$false
$o = if (Test-Path '{op}') {{ Get-Content '{op}' -Raw }} else {{ '' }}
Remove-Item '{sp}','{op}' -Force -ErrorAction SilentlyContinue
"exit=$r"; $o
""", f"run as {winuser}", timeout)
    first, _, rest = out.partition("\n")
    # conhost --headless does not pass the script's exit code on, so the
    # wrapper's ERROR line is the failure signal.
    if first.strip() != "exit=0" or "\nERROR: " in "\n" + rest:
        sys.exit(f"user step for {winuser} failed ({first.strip()}):\n{rest}")
    return rest


def setup_account(g, name):
    a = ACCOUNTS[name]
    print(f"{name}: user install as Windows user {a['winuser']}")
    creds, ident = git_payload(name)
    payload = {"pool_url": POOL_URL, "pool_key": vault("secret/agent-pool", a["pool_key"]),
               "git_creds": creds, "git_name": ident["name"], "git_email": ident["email"]}
    local = rf"C:\Users\{a['winuser']}\AppData\Local\t3-windows"
    check(g, f"New-Item -ItemType Directory -Force -Path {ps_str(local)} | Out-Null", "user dir")
    g.write(json.dumps(payload).encode(), rf"{local}\payload.json")
    print(run_as_user(g, a["winuser"], USER_SCRIPT).strip())


def start(g):
    v = devvm_version()
    print(f"T3: switching VM 300 to the devvm's {v}")
    print(check(g, f"& '{ROOT}\\update.ps1' -Version '{v}'", "update.ps1", 1200).strip())


# --- link and status -------------------------------------------------------------

def link(g, name):
    a = ACCOUNTS[name]
    out = check(g, f"""
$ErrorActionPreference='Stop'
& '{ROOT}\\current\\t3.exe' auth pairing create --base-dir 'C:\\Users\\{a['winuser']}\\.t3' --ttl 5m --label 'devvm {name}' --json
""", "mint pairing code")
    js = json.loads(out[out.index("{"):])
    code = js.get("credential") or js.get("token") or js.get("code")
    if not code:
        sys.exit(f"no pairing code in: {sorted(js)}")
    r = as_devvm_user(name, ["t3", "environment", "link", f"https://{a['host']}", "--pairing-code", code,
                             "--access", "full-access", "--base-dir", f"/home/{name}/.t3"])
    print(r.stdout.strip() or r.stderr.strip())
    if r.returncode != 0:
        sys.exit(f"link for {name} failed (rc {r.returncode})")


def status():
    for name, a in ACCOUNTS.items():
        try:
            req = urllib.request.Request(f"https://{a['host']}/.well-known/t3/environment", headers=UA)
            with urllib.request.urlopen(req, timeout=10) as r:
                d = json.load(r)
            print(f"{name}: {a['host']} up, {d.get('serverVersion')}, {d.get('platform', {}).get('os')}, env {d.get('environmentId')}")
        except Exception as e:  # report every account, whatever failed
            print(f"{name}: {a['host']} DOWN ({e})")


# --- restarts --------------------------------------------------------------------

SESSIONS_PS = r"""
function Get-Sessions {
  foreach ($line in ((& query.exe user 2>$null) | Select-Object -Skip 1)) {
    $t = $line.Substring(1).Trim() -split '\s+'
    if ($t[1] -match '^\d+$') { $id = $t[1] } else { $id = $t[2] }
    [pscustomobject]@{ User = $t[0].ToLower(); Id = [int]$id; Console = ($line -match '\sconsole\s') }
  }
}
"""


def pve(g, method, path, data=None):
    body = urllib.parse.urlencode(data).encode() if data else None
    req = urllib.request.Request(f"{PVE_API}/nodes/{NODE}/qemu/{VMID}{path}", data=body, method=method, headers=g.h)
    return json.load(urllib.request.urlopen(req, context=CTX, timeout=30))["data"]


def before_restart(g):
    cfg = pve(g, "GET", "/config")
    if int(cfg.get("memory", 0)) != VM_MEMORY_MB:
        pve(g, "PUT", "/config", {"memory": VM_MEMORY_MB})
    pending = {p["key"]: p.get("pending") for p in pve(g, "GET", "/pending") if "pending" in p}
    print(f"VM 300 memory: {cfg.get('memory')} MB now, pending {pending.get('memory', 'none')}")
    # The apps each user launched or auto-started: processes in their session whose
    # parent is explorer.exe, outside Windows and our own tooling.
    out = check(g, SESSIONS_PS + f"""
$users = @({", ".join(ps_str(a["winuser"].lower()) for a in ACCOUNTS.values())})
$procs = Get-CimInstance Win32_Process
$explorer = @($procs | Where-Object Name -eq 'explorer.exe' | ForEach-Object ProcessId)
$apps = @{{}}
foreach ($s in Get-Sessions | Where-Object {{ $users -contains $_.User }}) {{
  $apps[$s.User] = @($procs | Where-Object {{ $_.SessionId -eq $s.Id -and $explorer -contains $_.ParentProcessId -and $_.ExecutablePath -and
      $_.ExecutablePath -notlike 'C:\\Windows\\*' -and $_.ExecutablePath -notlike '{ROOT}\\*' -and $_.ExecutablePath -notlike '*\\.local\\*' }} |
    ForEach-Object ExecutablePath | Sort-Object -Unique)
}}
$json = $apps | ConvertTo-Json -Depth 3
[IO.File]::WriteAllText('{ROOT}\\session-apps.json', $json)
$json
""", "record session apps")
    print("recorded apps per user (started again by after-restart if missing):")
    print(out.strip())
    print("Next: restart with a Proxmox stop/start (qm reboot 300), then run after-restart.")


def sessions(g):
    out = check(g, SESSIONS_PS + "@(Get-Sessions) | ConvertTo-Json -Compress", "list sessions")
    js = json.loads(out.strip() or "[]")
    return js if isinstance(js, list) else [js]


def rdp_sign_in(g, name):
    a = ACCOUNTS[name]
    user = vault(a["vault_winpw"], "username") or a["winuser"]
    pw = vault(a["vault_winpw"], "password")
    print(f"{name}: signing {user} in over RDP")
    args = "\n".join([f"/v:{VM_IP}", f"/u:{user}", f"/p:{pw}", "/cert:ignore", "/size:1280x800", "/log-level:ERROR"]) + "\n"
    rdp = subprocess.Popen(["xvfb-run", "-a", "xfreerdp3", "/args-from:stdin"], stdin=subprocess.PIPE,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, text=True)
    rdp.stdin.write(args); rdp.stdin.close()
    try:
        # Win10 Pro shows one desktop: the console user is asked to give way and is
        # disconnected after 30 s, then the new session starts its explorer.
        for _ in range(60):
            time.sleep(5)
            mine = [s for s in sessions(g) if s["User"] == a["winuser"].lower()]
            if mine and check(g, f"@(Get-Process explorer -ErrorAction SilentlyContinue | Where-Object SessionId -eq {mine[0]['Id']}).Count",
                              "explorer check").strip() not in ("", "0"):
                break
        else:
            sys.exit(f"{name}: no session after 5 minutes of RDP sign-in")
        time.sleep(60)  # let the session's startup apps start
    finally:
        rdp.terminate()   # leaves the session signed in, disconnected
        try:
            rdp.wait(15)
        except subprocess.TimeoutExpired:
            rdp.kill()


def console_back(g):
    time.sleep(5)
    cons = [s for s in sessions(g) if s["User"] == CONSOLE_USER]
    if cons and not cons[0]["Console"]:
        check(g, f"tscon.exe {cons[0]['Id']} /dest:console", "console back to wizard")
    print(f"console: {CONSOLE_USER}")


def start_missing_apps(g):
    out = check(g, f"""
$want = Get-Content '{ROOT}\\session-apps.json' -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json
$sess = @{{}}; (& query.exe user 2>$null) | Select-Object -Skip 1 | ForEach-Object {{
  $t = $_.Substring(1).Trim() -split '\\s+'; $sess[$t[0].ToLower()] = [int]$(if ($t[1] -match '^\\d+$') {{ $t[1] }} else {{ $t[2] }}) }}
$procs = Get-CimInstance Win32_Process
$miss = @{{}}
if ($want) {{ foreach ($u in $want.PSObject.Properties.Name) {{
  $have = @($procs | Where-Object SessionId -eq $sess[$u] | ForEach-Object ExecutablePath)
  $miss[$u] = @($want.$u | Where-Object {{ $have -notcontains $_ }})
}} }}
$miss | ConvertTo-Json -Compress -Depth 3
""", "missing apps")
    miss = json.loads(out.strip() or "{}")
    for name, a in ACCOUNTS.items():
        if not a["vault_winpw"]:
            continue  # the autologon account starts its own apps
        paths = miss.get(a["winuser"].lower()) or []
        if isinstance(paths, str):
            paths = [paths]
        if paths:
            print(f"{name}: starting {', '.join(os.path.basename(p) for p in paths)}")
            run_as_user(g, a["winuser"], "\n".join(f"Start-Process {ps_str(p)}" for p in paths))
        else:
            print(f"{name}: every recorded app is running")


def after_restart(g):
    for _ in range(120):
        try:
            pve(g, "POST", "/agent/ping")
            break
        except urllib.error.HTTPError:
            time.sleep(5)
    else:
        sys.exit("guest agent did not answer within 10 minutes")
    mem = check(g, "[math]::Round((Get-CimInstance Win32_OperatingSystem).TotalVisibleMemorySize/1MB,1)", "memory").strip()
    print(f"VM 300 memory: {mem} GB")
    present = {s["User"] for s in sessions(g)}
    for name, a in ACCOUNTS.items():
        if a["vault_winpw"] and a["winuser"].lower() not in present:
            rdp_sign_in(g, name)
    console_back(g)
    start_missing_apps(g)
    start(g)
    status()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=["setup", "link", "status", "before-restart", "after-restart"])
    ap.add_argument("--account", default="all", choices=["all", *ACCOUNTS])
    args = ap.parse_args()
    names = list(ACCOUNTS) if args.account == "all" else [args.account]
    if args.cmd == "status":
        return status()
    g = Guest(NODE, VMID)
    if args.cmd == "before-restart":
        return before_restart(g)
    if args.cmd == "after-restart":
        return after_restart(g)
    if args.cmd == "setup":
        machine(g)
        for n in names:
            setup_account(g, n)
        start(g)
        status()
    else:
        for n in names:
            link(g, n)


if __name__ == "__main__":
    main()
