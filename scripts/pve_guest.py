"""Proxmox guest-agent helpers shared by the Windows deployers on VM 300.

Guest runs PowerShell or cmd inside a VM through the Proxmox API
(/nodes/<node>/qemu/<vmid>/agent/exec) and writes files into it, so a deployer
needs no SSH or WinRM on the guest. The API token comes from Vault
(secret/viktor proxmox_pm_api_token_*).
"""
import base64, json, ssl, subprocess, sys, time, urllib.error, urllib.parse, urllib.request

PVE_API = "https://192.168.1.127:8006/api2/json"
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
        self.node, self.vmid = node, vmid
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
