#!/usr/bin/env python3
"""Deploy the Viber bridge to its Windows host over the Proxmox guest agent.

  viber-relay-deploy.py update                 # push the latest release, restart serve
  viber-relay-deploy.py update --zip <path>    # push a local release zip instead
  viber-relay-deploy.py setup                  # first-time: config, URL ACL, firewall, autologon, serve task
  viber-relay-deploy.py status                 # curl the relay /status from here

The relay source and CI live in the viber-relay repo (canonical on Forgejo
viktor/viber-relay, mirrored to GitHub ViktorBarzin/viber-relay, which runs the
Windows build and publishes the release zip). This deployer pulls that release
and pushes it to the account's Windows host; it is infra-side on purpose, since
it carries this homelab's hosts, Proxmox node and Vault paths.

Reads the Proxmox API token from Vault (secret/viktor proxmox_pm_api_token_*),
the relay bearer token from Vault (secret/viber/<account>), and the Windows
account password (setup only) from Vault (secret/vm300-windows). Nothing secret
is written to disk on the host: the Windows password is piped to the installer's
stdin, and only the token's sha256 goes into the host config.

Two accounts share VM 300, each in its own Windows user with its own relay
dir, port, scheduled task, firewall rule and Vault token. Only the account that
owns the console (wizard) gets Windows auto sign-in and the console: Windows
signs in one user by itself, and sends need the active console.
"""
import argparse, base64, hashlib, http.server, io, json, os, socket, ssl, subprocess, sys, tempfile, threading, time, urllib.request, urllib.parse, zipfile

ACCOUNTS = {
    "wizard": {
        "node": "pve", "vmid": 300, "winuser": "wizard",
        "relaydir": r"C:\ProgramData\viktor-viber\relay",
        "cfgdir":   r"C:\Users\wizard\AppData\Local\viber-relay",
        "host": "192.168.1.230", "port": 8765, "tz": "Europe/London",
        "vault_token": "secret/viber/viktor", "vault_winpw": "secret/vm300-windows",
        "task": "viber-relay", "console": True,
    },
    "emo": {
        "node": "pve", "vmid": 300, "winuser": "emo",
        "relaydir": r"C:\ProgramData\emo-viber\relay",
        "cfgdir":   r"C:\Users\emo\AppData\Local\viber-relay",
        "host": "192.168.1.230", "port": 8766, "tz": "Europe/Sofia",
        "vault_token": "secret/emo/viber", "vault_winpw": "secret/emo/vm300-windows-emo",
        "task": "viber-relay-emo", "console": False,
    },
}
TESTED_VERSIONS = ["29.9.2"]
FRIDA_SHA = "ba6e3dd09ffebe30fc46ac03c40341bcb2691e16ba7de43030d8c2e100619c24"
DEVVM_IP = "10.0.10.10"  # reachable from the VM; used to serve frida-inject
PVE_API = "https://192.168.1.127:8006/api2/json"
REPO = "ViktorBarzin/viber-relay"
CTX = ssl.create_default_context(); CTX.check_hostname = False; CTX.verify_mode = ssl.CERT_NONE


def vault(path, field):
    r = subprocess.run(["vault", "kv", "get", "-field=" + field, path], capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"vault read {path}#{field} failed: {r.stderr.strip()}")
    return r.stdout.strip()


class Guest:
    def __init__(self, node, vmid):
        tid = vault("secret/viktor", "proxmox_pm_api_token_id")
        sec = vault("secret/viktor", "proxmox_pm_api_token_secret")
        self.h = {"Authorization": f"PVEAPIToken={tid}={sec}"}
        self.base = f"{PVE_API}/nodes/{node}/qemu/{vmid}/agent"

    def _req(self, method, path, data=None):
        body = urllib.parse.urlencode(data, doseq=True).encode() if data is not None else None
        for i in range(5):
            try:
                req = urllib.request.Request(self.base + path, data=body, method=method, headers=self.h)
                return json.load(urllib.request.urlopen(req, context=CTX, timeout=90))["data"]
            except urllib.error.HTTPError as e:
                if e.code != 500 or i == 4:
                    raise
                time.sleep(2)

    def exec_ps(self, script, timeout=120):
        enc = base64.b64encode(script.encode("utf-16-le")).decode()
        pid = self._req("POST", "/exec", {"command": ["powershell.exe", "-NoProfile", "-NonInteractive",
                                                       "-ExecutionPolicy", "Bypass", "-EncodedCommand", enc]})["pid"]
        return self._wait(pid, timeout)

    def exec_cmd(self, cmdline, timeout=120):
        pid = self._req("POST", "/exec", {"command": ["cmd.exe", "/c", cmdline]})["pid"]
        return self._wait(pid, timeout)

    def _wait(self, pid, timeout):
        for _ in range(timeout):
            s = self._req("GET", f"/exec-status?pid={pid}")
            if s.get("exited"):
                return s.get("exitcode", 0), s.get("out-data", ""), s.get("err-data", "")
            time.sleep(1)
        raise TimeoutError("guest exec timed out")

    def _write_once(self, file, content):
        for attempt in range(6):
            try:
                self._req("POST", "/file-write", {"file": file, "content": content, "encode": 0})
                return
            except urllib.error.HTTPError as e:
                if e.code == 500 and attempt < 5:
                    time.sleep(1.5); continue
                raise

    def write(self, data: bytes, dst: str):
        """Write a file, splitting large ones through base64 text parts + certutil.
        Real-time AV can briefly lock a freshly written part, so each write retries."""
        N = 40000
        if len(data) <= N:
            self._write_once(dst, base64.b64encode(data).decode())
            return
        b64 = base64.b64encode(data).decode()
        nonce = int(time.time())
        parts = []
        for k, i in enumerate(range(0, len(b64), N)):
            pp = f"{dst}.{nonce}.b{k}.txt"
            parts.append(pp)
            self._write_once(pp, base64.b64encode(b64[i:i + N].encode()).decode())
        joined = f"{dst}.{nonce}.all.txt"
        cmd = (f'copy /b /y {"+".join(parts)} {joined} >nul && '
               f'certutil -f -decode {joined} {dst} >nul && del {" ".join(parts)} {joined}')
        for attempt in range(6):
            rc, out, err = self.exec_cmd(cmd, 90)
            if rc == 0:
                return
            time.sleep(1.5)
        sys.exit(f"host join failed for {dst}: {out} {err}")


def latest_release_zip():
    """Fetch the latest release zip via gh (the repo is private)."""
    env = {k: v for k, v in os.environ.items() if k != "GH_TOKEN"}
    tag = subprocess.run(["gh", "release", "view", "--repo", REPO, "--json", "tagName", "-q", ".tagName"],
                         capture_output=True, text=True, env=env).stdout.strip()
    if not tag:
        sys.exit("could not find the latest release via gh")
    d = tempfile.mkdtemp()
    r = subprocess.run(["gh", "release", "download", tag, "--repo", REPO, "--pattern", "*.zip", "-D", d],
                       capture_output=True, text=True, env=env)
    if r.returncode != 0:
        sys.exit(f"gh release download failed: {r.stderr.strip()}")
    zp = next(f for f in os.listdir(d) if f.endswith(".zip"))
    print(f"release {tag}: {zp}")
    return open(os.path.join(d, zp), "rb").read()


def _own(acct, names):
    """PowerShell that lists the named processes of this account's Windows user only."""
    return (f"Get-Process {names} -IncludeUserName -ErrorAction SilentlyContinue"
            f" | ? {{ $_.UserName -like '*\\{acct['winuser']}' }}")


def push_release(g, acct, zip_bytes):
    rd = acct["relaydir"]
    # Stop only this account's processes: other accounts share the VM.
    g.exec_ps(f"{_own(acct, 'viber-relay,frida-inject,Viber')} | Stop-Process -Force; "
              f"New-Item -ItemType Directory -Force -Path '{rd}' | Out-Null;"
              f"Remove-Item '{rd}\\*.txt','{rd}\\*.part*' -Force -ErrorAction SilentlyContinue", 30)
    time.sleep(2)
    with zipfile.ZipFile(io.BytesIO(zip_bytes)) as z:
        for name in z.namelist():
            base = os.path.basename(name)
            if base == "frida-inject.exe":
                continue  # 100 MB: fetched by the VM over HTTP, not pushed
            data = z.read(name)
            if not data:
                continue
            print(f"  push {base} ({len(data)} B)")
            g.write(data, rd + "\\" + base)


def _vm_has_frida(g, acct):
    rc, out, err = g.exec_cmd(f'certutil -hashfile {acct["relaydir"]}\\frida-inject.exe SHA256', 30)
    return FRIDA_SHA in (out or "").lower().replace(" ", "")


def ensure_frida(g, acct, zip_bytes):
    """frida-inject.exe is 100 MB; have the VM download it from a short-lived
    HTTP server on the devvm instead of pushing it through the guest agent."""
    if _vm_has_frida(g, acct):
        print("  frida-inject.exe already present")
        return
    with zipfile.ZipFile(io.BytesIO(zip_bytes)) as z:
        fi = z.read("frida-inject.exe")
    if hashlib.sha256(fi).hexdigest() != FRIDA_SHA:
        sys.exit("frida-inject.exe in the release zip fails its checksum")

    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200); self.send_header("Content-Length", str(len(fi))); self.end_headers()
            self.wfile.write(fi)
        def log_message(self, *a): pass

    srv = http.server.HTTPServer((DEVVM_IP, 0), H)
    port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True); t.start()
    try:
        print(f"  VM downloading frida-inject.exe from {DEVVM_IP}:{port}")
        rc, out, err = g.exec_ps(
            "$ProgressPreference='SilentlyContinue';"
            f"Invoke-WebRequest -UseBasicParsing -Uri http://{DEVVM_IP}:{port}/frida-inject.exe "
            f"-OutFile '{acct['relaydir']}\\frida-inject.exe';"
            f"(Get-FileHash '{acct['relaydir']}\\frida-inject.exe' -Algorithm SHA256).Hash.ToLower()", 180)
        if FRIDA_SHA not in (out or "").lower():
            sys.exit(f"frida-inject download failed on the VM: {out} {err}")
        print("  frida-inject.exe verified on the VM")
    finally:
        srv.shutdown()


def write_config(g, acct):
    token = vault(acct["vault_token"], "token")
    sha = hashlib.sha256(token.encode()).hexdigest()
    cfg = json.dumps({"port": acct["port"], "token_sha256": sha,
                      "time_zone": acct["tz"], "tested_versions": TESTED_VERSIONS}, indent=2)
    g.exec_ps(f"New-Item -ItemType Directory -Force -Path '{acct['cfgdir']}' | Out-Null", 20)
    g.write(cfg.encode(), acct["cfgdir"] + r"\config.json")
    print("  config.json written (token sha256 only)")


def setup(g, acct):
    write_config(g, acct)
    p = acct["port"]
    g.exec_ps(
        f"netsh http delete urlacl url=http://+:{p}/ 2>&1 | Out-Null;"
        f"netsh http add urlacl url=http://+:{p}/ user={acct['winuser']} | Out-Null;"
        f"netsh advfirewall firewall delete rule name='{acct['task']}' 2>&1 | Out-Null;"
        f"netsh advfirewall firewall add rule name='{acct['task']}' dir=in action=allow protocol=TCP localport={p} | Out-Null;"
        "'url-acl + firewall set'", 40)
    serve_task(g, acct)
    if not acct["console"]:
        print("  serve task installed (no autologon: another account owns the console)")
        return
    # autologon: password piped to the installer's stdin, never on disk
    pw = vault(acct["vault_winpw"], "password")
    g.exec_ps(
        "$psi = New-Object System.Diagnostics.ProcessStartInfo;"
        f"$psi.FileName='{acct['relaydir']}\\viber-relay.exe'; $psi.Arguments='install-autologon {acct['winuser']}';"
        "$psi.RedirectStandardInput=$true; $psi.UseShellExecute=$false;"
        "$p=[System.Diagnostics.Process]::Start($psi);"
        f"$p.StandardInput.Write('{pw}'); $p.StandardInput.Close(); $p.WaitForExit()", 40)
    print("  autologon + serve task installed")


def serve_task(g, acct):
    g.exec_ps(
        f"schtasks /Delete /TN {acct['task']} /F 2>&1 | Out-Null;"
        f"schtasks /Create /TN {acct['task']} /TR '{acct['relaydir']}\\viber-relay.exe serve' "
        f"/SC ONLOGON /RU {acct['winuser']} /IT /RL HIGHEST /F | Out-Null; 'serve task set'", 30)


def start_serve(g, acct):
    # The relay needs an active input desktop for sends; reconnect the account's
    # session to the console if it is detached (autologon does this after a boot).
    console = (
        "$q = qwinsta 2>&1 | Out-String;"
        f"if($q -notmatch 'console\\s+{acct['winuser']}\\s+\\d+\\s+Active'){{"
        f" $id = ($q -split \"`n\" | ? {{ $_ -match '\\s{acct['winuser']}\\s+(\\d+)\\s' }} | % {{ $Matches[1] }} | Select -First 1);"
        " tscon $id /dest:console 2>&1 | Out-Null; Start-Sleep 2 };") if acct["console"] else ""
    rc, out, err = g.exec_ps(
        console +
        f"{_own(acct, 'viber-relay')} | Stop-Process -Force;"
        f"schtasks /Run /TN {acct['task']} | Out-Null; Start-Sleep 5;"
        f"'relay=' + [bool]({_own(acct, 'viber-relay')}) + "
        "' listen=' + ((Get-NetTCPConnection -LocalPort " + str(acct['port']) + " -State Listen -ErrorAction SilentlyContinue | Measure-Object).Count)", 40)
    print("  " + (out or err).strip())


SIGNIN_DIR = r"C:\ProgramData\second-signin"
SIGNIN_PS1 = os.path.join(os.path.dirname(os.path.abspath(__file__)), "vm300", "second-signin.ps1")


def signin(g, primary, second, test=False):
    """Install the SYSTEM startup task that signs the second account in after a
    boot (Windows signs only the console account in by itself), and with test,
    run it once now with -Force: the second account's session is reconnected to
    the console and given back, which proves the hand-over without signing out."""
    d = SIGNIN_DIR
    g.exec_ps(f"New-Item -ItemType Directory -Force -Path '{d}' | Out-Null;"
              f"icacls '{d}' /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'Administrators:(OI)(CI)F' | Out-Null", 30)
    g.write(open(SIGNIN_PS1, "rb").read(), d + r"\second-signin.ps1")
    for acct in (primary, second):
        u = acct["winuser"].lower()
        # The plaintext reaches the VM as a file, not a command line, and is
        # replaced at once by a DPAPI blob only SYSTEM on this machine can read.
        g.write(vault(acct["vault_winpw"], "password").encode(), d + f"\\{u}.tmp")
        rc, out, err = g.exec_ps(
            f"Get-Content '{d}\\{u}.tmp' -Raw | ForEach-Object {{ $_.TrimEnd() }} | ConvertTo-SecureString -AsPlainText -Force |"
            f" ConvertFrom-SecureString | Set-Content '{d}\\{u}.dat'; Remove-Item -Force '{d}\\{u}.tmp'; 'ok'", 30)
        if "ok" not in (out or ""):
            sys.exit(f"storing the {u} password failed: {err}")
    args = f"-NoProfile -ExecutionPolicy Bypass -File {d}\\second-signin.ps1 -Second {second['winuser']} -Primary {primary['winuser']}"
    g.exec_ps(
        f"$a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '{args}';"
        "$t = New-ScheduledTaskTrigger -AtStartup;"
        "$p = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest;"
        "$s = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -AllowStartIfOnBatteries;"
        "Register-ScheduledTask -TaskName second-signin -Action $a -Trigger $t -Principal $p -Settings $s -Force | Out-Null", 30)
    print("  startup task second-signin installed")
    if test:
        rc, out, err = g.exec_ps(f"powershell.exe {args} -Force; Get-Content '{d}\\signin.log' -Tail 3", 600)
        print("  " + (out or err).strip())


def status(acct):
    token = vault(acct["vault_token"], "token")
    req = urllib.request.Request(f"http://{acct['host']}:{acct['port']}/status",
                                 headers={"Authorization": "Bearer " + token})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            print(r.read().decode())
    except Exception as e:
        sys.exit(f"status failed: {e}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("action", choices=["update", "setup", "status", "signin"])
    ap.add_argument("--account", default="wizard")
    ap.add_argument("--zip", help="local release zip instead of the latest GitHub release")
    ap.add_argument("--test", action="store_true", help="signin: run the hand-over once now")
    a = ap.parse_args()
    acct = ACCOUNTS.get(a.account) or sys.exit(f"no account {a.account}")

    if a.action == "status":
        return status(acct)
    if a.action == "signin":
        if acct["console"]:
            sys.exit("signin is for an account without the console, e.g. --account emo")
        primary = next(x for x in ACCOUNTS.values() if x["console"])
        return signin(Guest(acct["node"], acct["vmid"]), primary, acct, a.test)

    g = Guest(acct["node"], acct["vmid"])
    zip_bytes = open(a.zip, "rb").read() if a.zip else latest_release_zip()
    push_release(g, acct, zip_bytes)
    ensure_frida(g, acct, zip_bytes)
    if a.action == "setup":
        setup(g, acct)
    else:
        write_config(g, acct)
        serve_task(g, acct)
    start_serve(g, acct)
    time.sleep(2)
    status(acct)


if __name__ == "__main__":
    main()
