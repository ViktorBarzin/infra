# Starts iVMS-4200 at a Windows logon on VM 300, server first. Run by the logon
# task \vm300-apps\ivms-<user> (scripts/vm300-logon-apps.py install).
#
# iVMS-4200.Framework.C.exe starts its local server (Framework.S, port 8080) and
# waits for it. Right after a boot the server took 3.5 minutes to come up, the
# client gave up and showed its "Server Port 8080 / Connect Server" dialog, and
# iVMS stayed logged out until someone pressed the button. So this starts the
# server, waits until it listens and its device module runs, then starts the client.
$ErrorActionPreference = 'Stop'
$root = 'C:\Program Files (x86)\iVMS-4200 Site\iVMS-4200 Client'

function Running($name) { @(Get-Process $name -ErrorAction SilentlyContinue | Where-Object SessionId -eq (Get-Process -Id $PID).SessionId).Count -gt 0 }
function Listening { @(Get-NetTCPConnection -State Listen -LocalPort 8080 -ErrorAction SilentlyContinue).Count -gt 0 }

if (Running 'iVMS-4200.Framework.C') { exit 0 }
if (-not (Running 'iVMS-4200.Framework.S')) {
    Start-Process "$root\Server\iVMS-4200.Framework.S.exe" -WorkingDirectory "$root\Server"
}
for ($i = 0; $i -lt 120 -and -not ((Listening) -and (Running 'iVMS-4200.DeviceManagement.S')); $i++) { Start-Sleep 5 }
Start-Sleep 10
Start-Process "$root\Client\iVMS-4200.Framework.C.exe" -WorkingDirectory "$root\Client"
