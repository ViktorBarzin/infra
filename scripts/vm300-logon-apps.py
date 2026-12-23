#!/usr/bin/env python3
"""Start each VM 300 user's desktop apps at their Windows logon, with no prompt.

  vm300-logon-apps.py install   # register the logon tasks, switch off prompting Run entries
  vm300-logon-apps.py status    # each task's state and last result, each app's process

After a VM 300 reboot Windows signs wizard in and the second-signin boot task
signs Emo in (docs/architecture/viber.md, "After a VM 300 reboot"). Apps with
no autostart of their own get a logon task here: `\\vm300-apps\\<app>-<user>`,
run in the user's own session with RunLevel Highest, so an app that asks for
admin rights starts elevated without a UAC prompt.

Hikvision's LocalServiceControl.exe (browser plugin for the devices' web pages)
starts from HKLM Run in every session, relaunches itself elevated, and leaves a
UAC prompt on the screen. Only one copy runs per machine. Its Run entry is
switched off through Windows' own startup toggle (Explorer StartupApproved, the
Task Manager "Disable"), and Emo's logon task starts it elevated instead.
"""
import argparse, ntpath, os, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from pve_guest import Guest

IVMS = r"C:\Program Files (x86)\iVMS-4200 Site\iVMS-4200 Client\Client\iVMS-4200.Framework.C.exe"
LSC = r"C:\Program Files (x86)\LocalServiceComponents\LocalServiceControl.exe"
DIR = r"C:\ProgramData\vm300-apps"
SCRIPTS = ["ivms-start.ps1"]  # copied from scripts/vm300/ to DIR
PS = "powershell.exe"
PS_ARGS = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "

# (task name, Windows user, the app's executable, task command, task arguments).
# iVMS goes through ivms-start.ps1 (server first, see that file); it logs itself in.
APPS = [
    ("ivms-Emo", "Emo", IVMS, PS, PS_ARGS + rf'"{DIR}\ivms-start.ps1"'),
    ("localservicecontrol-Emo", "Emo", LSC, LSC, ""),
]
# HKLM Run entries to switch off: (StartupApproved key, value name)
RUN_OFF = [("Run32", "LocalServiceControl")]


def q(s):
    return "'" + s.replace("'", "''") + "'"


def install(g):
    g.exec_ps(f"New-Item -ItemType Directory -Force {q(DIR)} | Out-Null")
    for f in SCRIPTS:
        g.write(open(os.path.join(HERE, "vm300", f), "rb").read(), rf"{DIR}\{f}")
        print(f"copied {f}")
    lines = ["$ErrorActionPreference = 'Stop'"]
    for name, user, exe, cmd, args in APPS:
        arg = f" -Argument {q(args)}" if args else ""
        lines.append(f"""
$a = New-ScheduledTaskAction -Execute {q(cmd)}{arg} -WorkingDirectory {q(ntpath.dirname(exe))}
$t = New-ScheduledTaskTrigger -AtLogOn -User {q(user)}; $t.Delay = 'PT20S'
$p = New-ScheduledTaskPrincipal -UserId {q(user)} -LogonType Interactive -RunLevel Highest
$s = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskPath '\\vm300-apps\\' -TaskName {q(name)} -Action $a -Trigger $t -Principal $p -Settings $s -Force | Out-Null
"registered \\vm300-apps\\{name}"
""")
    for sub, value in RUN_OFF:
        # First byte 03 = disabled (02 = enabled); the rest is the FILETIME of the change.
        lines.append(f"""
$k = 'HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved\\{sub}'
if (-not (Test-Path $k)) {{ New-Item $k -Force | Out-Null }}
$v = [byte[]](@(3,0,0,0) + [BitConverter]::GetBytes([DateTime]::UtcNow.ToFileTimeUtc()))
Set-ItemProperty $k -Name {q(value)} -Value $v -Type Binary
"startup entry {value}: off"
""")
    run(g, "\n".join(lines), "install")


def status(g):
    names = ", ".join(q(a[0]) for a in APPS)
    exes = ", ".join(q(ntpath.basename(a[2])) for a in APPS)
    run(g, f"""
foreach ($n in @({names})) {{
  $i = Get-ScheduledTask -TaskPath '\\vm300-apps\\' -TaskName $n -ErrorAction SilentlyContinue | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
  if ($i) {{ "task $n  last run $($i.LastRunTime)  result 0x{{0:x}}" -f $i.LastTaskResult }} else {{ "task $n  MISSING" }}
}}
$users = @{{}}; (& query.exe user 2>$null) | Select-Object -Skip 1 | ForEach-Object {{
  $t = $_.Substring(1).Trim() -split '\\s+'; $users[[int]$(if ($t[1] -match '^\\d+$') {{ $t[1] }} else {{ $t[2] }})] = $t[0] }}
foreach ($e in @({exes})) {{
  $p = @(Get-CimInstance Win32_Process -Filter "Name='$e'")
  if ($p) {{ $p | ForEach-Object {{ "$e  running in session $($_.SessionId) ($($users[[int]$_.SessionId]))" }} }} else {{ "$e  NOT running" }}
}}
""", "status")


def run(g, script, what):
    # The guest agent refuses long command lines, so the script runs from a file.
    path = rf"C:\ProgramData\vm300-apps-{time.time_ns()}.ps1"
    g.write(script.encode("utf-8-sig"), path)
    rc, out, err = g.exec_ps(f"try {{ & '{path}' }} finally {{ Remove-Item '{path}' -Force -ErrorAction SilentlyContinue }}", 300)
    print(out.strip())
    if rc != 0:
        sys.exit(f"{what} failed (rc {rc}): {err.strip()}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cmd", choices=["install", "status"])
    args = ap.parse_args()
    g = Guest("pve", 300)
    install(g) if args.cmd == "install" else status(g)


if __name__ == "__main__":
    main()
