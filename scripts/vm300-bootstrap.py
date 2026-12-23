#!/usr/bin/env python3
"""Make VM 300 reachable by Ansible (ADR-0056), the one step the playbook cannot do itself.

  vm300-bootstrap.py              # OpenSSH Server, devvm-only firewall rule, this user's SSH key

Runs scripts/vm300/bootstrap-ssh.ps1 as SYSTEM through the Proxmox guest agent,
so it works on a blank or rebuilt Windows. Re-runnable. Afterwards:
  ansible-playbook -i playbooks/inventory.ini playbooks/vm300.yml --check --diff
Installing the OpenSSH capability downloads it from Windows Update and can take
several minutes, so the script runs detached and this polls its log.
"""
import os, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from pve_guest import Guest

DIR = r"C:\ProgramData\vm300-bootstrap"
PUBKEY = os.path.expanduser("~/.ssh/id_ed25519.pub")


def main():
    key = open(PUBKEY).read().strip()
    g = Guest("pve", 300)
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
    sys.exit(f"bootstrap still running after 20 minutes; see {DIR}\\out.txt on VM 300")


if __name__ == "__main__":
    main()
