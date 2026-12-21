#!/usr/bin/env python3
"""Refresh the local Viber export DB from the Windows host that runs Viber.

The host (Proxmox VM 300 by default) has Viber Desktop logged in and a
scheduled task `claude-viber-exp` that runs a frida live-export of Viber's own
unlocked database into a plaintext SQLite file (see docs/runbooks/viber-read.md
and the ViberPC-Export project). This script, over the Proxmox guest agent:

  1. triggers that task (it runs as the interactive user so frida can attach),
  2. waits for its DONE marker,
  3. splits the export on the host and pulls it here in chunks (the guest-agent
     file-read times out on multi-MB files),
  4. writes it to the cache dir with the account's own number alongside.

Read-only with respect to Viber: it only copies the database out. It needs the
Proxmox API token in $PVE_TOKEN (`<id>=<secret>`); the homelab CLI reads it from
Vault and passes it in. Nothing here is printed except progress and the final
path.

Env (all optional except PVE_TOKEN):
  PVE_TOKEN   terraform-prov@pve!tf-...=<uuid>     (required)
  PVE_API     https://192.168.1.127:8006/api2/json
  PVE_NODE    pve
  PVE_VMID    300
  VIBER_CACHE_DIR  ~/.local/share/homelab/viber
"""
import base64
import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API = os.environ.get("PVE_API", "https://192.168.1.127:8006/api2/json")
NODE = os.environ.get("PVE_NODE", "pve")
VMID = os.environ.get("PVE_VMID", "300")
TOKEN = os.environ.get("PVE_TOKEN", "")
REMOTE = r"C:\ProgramData\claude-viber"
EXPORT_DB = REMOTE + r"\vtool\export\viber_export.db"
VIBER_PC = r"C:\Users\wizard\AppData\Roaming\ViberPC"
CHUNK = 350000

CACHE = os.environ.get("VIBER_CACHE_DIR") or os.path.join(
    os.path.expanduser("~"), ".local", "share", "homelab", "viber")

_CTX = ssl.create_default_context()
_CTX.check_hostname = False
_CTX.verify_mode = ssl.CERT_NONE
_BASE = f"/nodes/{NODE}/qemu/{VMID}/agent"


def _req(method, path, data=None):
    body = urllib.parse.urlencode(data, doseq=True).encode() if data is not None else None
    r = urllib.request.Request(API + path, data=body, method=method,
                               headers={"Authorization": "PVEAPIToken=" + TOKEN})
    return json.load(urllib.request.urlopen(r, context=_CTX, timeout=60))["data"]


def _retry(fn, tries=4, delay=2):
    last = None
    for _ in range(tries):
        try:
            return fn()
        except urllib.error.HTTPError as e:
            last = e
            # a genuinely missing file is not worth retrying
            if e.code == 500 and "cannot find" in (e.read().decode("utf-8", "replace")):
                raise
            time.sleep(delay)
        except Exception as e:  # noqa: BLE001 - transient guest-agent 500s
            last = e
            time.sleep(delay)
    raise last


def exec_ps(script, wait=True, timeout=120):
    """Run PowerShell on the host as SYSTEM. Returns (exitcode, out, err)."""
    enc = base64.b64encode(script.encode("utf-16-le")).decode()
    pid = _retry(lambda: _req("POST", _BASE + "/exec", {
        "command": ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass",
                    "-EncodedCommand", enc]}))["pid"]
    if not wait:
        return None, "", ""
    for _ in range(timeout):
        s = _retry(lambda: _req("GET", _BASE + f"/exec-status?pid={pid}"))
        if s.get("exited"):
            return s.get("exitcode", 0), s.get("out-data", ""), s.get("err-data", "")
        time.sleep(1)
    raise SystemExit("timed out waiting for host command")


def read_file(path):
    d = _retry(lambda: _req("GET", _BASE + "/file-read?file=" + urllib.parse.quote(path)))
    raw = d["content"]
    return base64.b64decode(raw) if d.get("encoding") == "base64" else raw.encode("latin-1")


def run():
    if not TOKEN:
        raise SystemExit("PVE_TOKEN not set (the homelab CLI supplies it from Vault)")
    os.makedirs(CACHE, mode=0o700, exist_ok=True)

    print("[viber-sync] triggering export on the host ...", flush=True)
    exec_ps(
        "Remove-Item '%s\\exp_log.txt' -ErrorAction SilentlyContinue; "
        "schtasks /Run /TN claude-viber-exp | Out-Null; 'started'" % REMOTE)

    print("[viber-sync] waiting for the export to finish ...", flush=True)
    deadline = time.time() + 210
    log = ""
    while time.time() < deadline:
        try:
            log = read_file(REMOTE + r"\exp_log.txt").decode("utf-8", "replace")
        except urllib.error.HTTPError:
            log = ""
        if "DONE" in log:
            break
        time.sleep(4)
    else:
        raise SystemExit("export did not finish in time; is Viber running and signed in "
                         "on the host, and the wizard session active? See the runbook.")
    if "DBSIZE" not in log:
        tail = "\n".join(log.strip().splitlines()[-8:])
        raise SystemExit("export failed on the host:\n" + tail)

    # Split the export on the host and capture the account's own number.
    print("[viber-sync] packing and pulling ...", flush=True)
    pack = r"""
$ErrorActionPreference='Stop'
$src='%s'; $d='%s'
Get-ChildItem "$d\vexp.part*" -ErrorAction SilentlyContinue | Remove-Item -Force
$b=[IO.File]::ReadAllBytes($src); $n=0
for ($i=0; $i -lt $b.Length; $i+=%d) { $len=[Math]::Min(%d,$b.Length-$i); [IO.File]::WriteAllBytes("$d\vexp.part$n",$b[$i..($i+$len-1)]); $n++ }
$num=(Get-ChildItem '%s' -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d{9,}$' } | Select-Object -First 1).Name
"PARTS $n"; "NUM $num"; "SHA " + (Get-FileHash $src -Algorithm SHA256).Hash
""" % (EXPORT_DB, REMOTE, CHUNK, CHUNK, VIBER_PC)
    code, out, err = exec_ps(pack, timeout=90)
    if code:
        raise SystemExit("packing failed on the host: " + (err or out))
    meta = {}
    for line in out.splitlines():
        parts = line.strip().split(" ", 1)
        if len(parts) == 2:
            meta[parts[0]] = parts[1]
    nparts = int(meta.get("PARTS", "0"))
    if nparts <= 0:
        raise SystemExit("host produced no export chunks")

    data = b""
    for i in range(nparts):
        data += read_file(REMOTE + rf"\vexp.part{i}")

    import hashlib
    got = hashlib.sha256(data).hexdigest().upper()
    want = meta.get("SHA", "")
    if want and got != want:
        raise SystemExit(f"checksum mismatch pulling export (got {got[:12]}, want {want[:12]})")

    db_path = os.path.join(CACHE, "viber_export.db")
    tmp = db_path + ".new"
    with open(os.open(tmp, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600), "wb") as f:
        f.write(data)
    os.replace(tmp, db_path)
    if meta.get("NUM"):
        sp = os.path.join(CACHE, "self_number.txt")
        with open(os.open(sp, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600), "w", encoding="utf-8") as f:
            f.write(meta["NUM"])

    # tidy the host chunks
    exec_ps(r"Get-ChildItem '%s\vexp.part*' -ErrorAction SilentlyContinue | Remove-Item -Force; 'ok'" % REMOTE,
            timeout=30)
    print(f"[viber-sync] updated {db_path} ({len(data)} B)", flush=True)
    print(db_path)


if __name__ == "__main__":
    try:
        run()
    except SystemExit:
        raise
    except Exception as e:  # noqa: BLE001
        print("viber-sync error:", e, file=sys.stderr)
        sys.exit(1)
