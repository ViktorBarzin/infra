#!/usr/bin/env python3
"""Make VM 300 reachable by Ansible (ADR-0056), the one step the playbook cannot do itself.

  vm300-bootstrap.py              # OpenSSH Server, devvm-only firewall rule, this user's SSH key
  vm300-bootstrap.py --vmid 301   # the same on VM 301, the Windows Server that takes over from VM 300

Runs scripts/vm300/bootstrap-ssh.ps1 as SYSTEM through the Proxmox guest agent,
so it works on a blank or rebuilt Windows. Ansible logs in as wizard, so a
Windows without that account gets it first, as a local admin with its Vault
password (secret/vm300-windows); an existing account is left as it is.
Re-runnable. Afterwards:
  ansible-playbook -i playbooks/inventory.ini playbooks/vm300.yml --check --diff
Installing the OpenSSH capability downloads it from Windows Update and can take
several minutes, so the script runs detached and this polls its log.
"""
import argparse, os, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from pve_guest import Guest, vault

DIR = r"C:\ProgramData\vm300-bootstrap"
PUBKEY = os.path.expanduser("~/.ssh/id_ed25519.pub")
ADMIN, ADMIN_VAULT = "wizard", "secret/vm300-windows"


def ensure_admin(g):
    rc, out, _ = g.exec_ps(f"[bool](Get-LocalUser '{ADMIN}' -ErrorAction SilentlyContinue)")
    if out.strip() == "True":
        return
    # The password travels in the command line, seen only by SYSTEM and admins.
    # Errors echo that line, so they are reported without it.
    pw = vault(ADMIN_VAULT, "password").replace("'", "''")
    # The account keeps VM 300's password, so a profile copied from VM 300
    # keeps its sign-ins. Windows Server checks password complexity by default
    # (Windows 10 does not) and rejects that password, so complexity is off
    # only while the account is created and is always switched back on.
    rc, out, err = g.exec_ps(
        f"$ErrorActionPreference = 'Stop'; $db = \"$env:TEMP\\vm300-bootstrap-secpol\";"
        f" function Set-Complexity($v) {{"
        f"  secedit /export /cfg \"$db.inf\" /areas SECURITYPOLICY | Out-Null;"
        f"  (Get-Content \"$db.inf\") -replace '^PasswordComplexity = \\d', \"PasswordComplexity = $v\" | Set-Content \"$db.inf\";"
        f"  secedit /configure /db \"$db.sdb\" /cfg \"$db.inf\" /areas SECURITYPOLICY | Out-Null;"
        f"  Remove-Item \"$db.inf\",\"$db.sdb\" -ErrorAction SilentlyContinue }}"
        f" secedit /export /cfg \"$db.inf\" /areas SECURITYPOLICY | Out-Null;"
        f" $was = [bool](Select-String -Path \"$db.inf\" -Pattern '^PasswordComplexity = 1' -Quiet);"
        f" try {{ if ($was) {{ Set-Complexity 0 }}"
        f"  New-LocalUser '{ADMIN}' -Password (ConvertTo-SecureString '{pw}' -AsPlainText -Force) -PasswordNeverExpires | Out-Null;"
        f"  Add-LocalGroupMember -SID S-1-5-32-544 -Member '{ADMIN}' }}"
        f" catch {{ [Console]::Error.WriteLine($_.Exception.Message); $failed = $true }}"
        f" finally {{ if ($was) {{ Set-Complexity 1 }} }}"
        f" if ($failed) {{ exit 1 }}")
    if rc != 0:
        sys.exit(f"creating {ADMIN} failed: {err.replace(pw, '***').strip()}")
    print(f"created local admin {ADMIN}")


def main():
    ap = argparse.ArgumentParser(description="OpenSSH Server and this user's key on a Windows VM on pve")
    ap.add_argument("--vmid", type=int, default=300, help="Proxmox VM id (default 300)")
    vmid = ap.parse_args().vmid
    key = open(PUBKEY).read().strip()
    g = Guest("pve", vmid)
    ensure_admin(g)
    g.exec_ps(f"New-Item -ItemType Directory -Force '{DIR}' | Out-Null; Remove-Item '{DIR}\\out.txt','{DIR}\\done' -ErrorAction SilentlyContinue")
    g.write(open(os.path.join(HERE, "vm300", "bootstrap-ssh.ps1"), "rb").read(), rf"{DIR}\bootstrap-ssh.ps1")
    g.write(key.encode(), rf"{DIR}\key.pub")
    run = (f"try {{ & '{DIR}\\bootstrap-ssh.ps1' -PublicKey (Get-Content '{DIR}\\key.pub' -Raw) *>&1 | Out-File '{DIR}\\out.txt' }}"
           f" catch {{ $_ | Out-File -Append '{DIR}\\out.txt' }} finally {{ New-Item '{DIR}\\done' | Out-Null }}")
    g.write(run.encode("utf-8-sig"), rf"{DIR}\run.ps1")
    g.exec_ps(f"Start-Process powershell.exe -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','{DIR}\\run.ps1'")
    for _ in range(120):
        time.sleep(10)
        rc, out, _ = g.exec_ps(f"if (Test-Path '{DIR}\\done') {{ Get-Content '{DIR}\\out.txt' }} else {{ 'RUNNING' }}", 60)
        if out.strip() != "RUNNING":
            print(out.strip())
            return
    sys.exit(f"bootstrap still running after 20 minutes; see {DIR}\\out.txt on VM {vmid}")


if __name__ == "__main__":
    main()
