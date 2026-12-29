# Windows sessions on Windows Server with RD Session Host (VM 301), for
# `homelab vm300` (specs/003-viber host.signin-on-demand, host.idle-signout;
# docs/architecture/t3-windows.md, "Emo's session on demand").
# playbooks/vm300.yml installs this only where vm300_own_desktops is on; VM 300
# (Windows 10) keeps its own copy, which starts the second-signin task, until
# the switch.
#
#   session.ps1 signin       records a use of Emo's session; first word signed-in
#                            or signed-out. `homelab vm300 signin` then signs him
#                            in over RDP from the devvm.
#   session.ps1 status       first word: signed-in or signed-out
#   session.ps1 signout      sign Emo out now
#   session.ps1 who <user>   one line of JSON about <user>'s session for
#                            `homelab vm300 screen`: state, the connected client,
#                            input idle minutes, whether a person uses it (the
#                            rule in console.ps1), whether the desktop is up, the
#                            screen lock, and the RDP certificate's sha256
#   session.ps1 idle         SYSTEM task emo-idle-signout, every 5 minutes: watches
#                            for use for 4.5 minutes, then signs Emo out after 4
#                            idle hours
#
# Emo's devvm key logs in with this script as a forced command, so over SSH the
# verb comes from SSH_ORIGINAL_COMMAND and `idle` is refused. `homelab vm300`
# sends the same command line for every caller.
param([string]$Verb, [string]$User = 'emo', [double]$IdleHours = 4)
$ErrorActionPreference = 'Stop'
$dir = 'C:\ProgramData\second-signin'
$ports = 8766, 3774, 8768   # his Viber relay, Windows T3, Windows-MCP
$devvm = '10.0.10.10'
$people = 'emo', 'valia'    # as in scripts/windows-t3/console.ps1
$consoleDir = 'C:\ProgramData\t3-windows\console'

if ($env:SSH_ORIGINAL_COMMAND -ne $null) {
    $Verb = ''
    if ($env:SSH_ORIGINAL_COMMAND -match '\b(signin|status|signout)\s*$') { $Verb = $matches[1] }
    elseif ($env:SSH_ORIGINAL_COMMAND -match '\bwho\s+([A-Za-z][A-Za-z0-9_-]*)\s*$') { $Verb = 'who'; $User = $matches[1] }
}
if ($Verb -notin 'signin', 'status', 'signout', 'who', 'idle') { 'usage: session.ps1 signin|status|signout|who <user>'; exit 64 }
$User = $User.ToLower()
$lastUse = "$dir\$User.last-use"

function Log($m) { "$(Get-Date -Format s) $m" | Add-Content "$dir\session.log" }

function Minutes([string]$s) {
    if ($s -match '^(\d+)\+(\d+):(\d+)$') { return [int]$matches[1] * 1440 + [int]$matches[2] * 60 + [int]$matches[3] }
    if ($s -match '^(\d+):(\d+)$') { return [int]$matches[1] * 60 + [int]$matches[2] }
    if ($s -match '^\d+$') { return [int]$s }
    return 0
}

# `query user` columns: USERNAME SESSIONNAME ID STATE IDLE LOGON; SESSIONNAME is
# empty for a disconnected session.
function Session {
    # query.exe writes 'No User exists' to stderr when nobody is signed in, and PowerShell 5.1 turns
    # that into a terminating error under ErrorActionPreference Stop even with 2>$null; cmd drops it.
    foreach ($line in ((& cmd.exe /c 'query user 2>nul') | Select-Object -Skip 1)) {
        $t = $line.Substring(1).Trim() -split '\s+'
        if ($t[0].ToLower() -ne $User) { continue }
        $o = if ($t[1] -match '^\d+$') { 0 } else { 1 }
        return [pscustomobject]@{ Id = [int]$t[1 + $o]; Name = $(if ($o) { $t[1] } else { '' }); State = $t[2 + $o]; IdleMinutes = Minutes $t[3 + $o] }
    }
}

# The IPv4 address of the client connected to a session; '' for the console.
function ClientAddress([int]$id) {
    if (-not ('T3Wts' -as [type])) {
        Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class T3Wts {
    [DllImport("wtsapi32.dll")] static extern bool WTSQuerySessionInformation(IntPtr server, int id, int cls, out IntPtr buf, out int len);
    [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr p);
    public static string ClientAddress(int id) {
        IntPtr b; int n;
        if (!WTSQuerySessionInformation(IntPtr.Zero, id, 14, out b, out n)) return "";   // WTSClientAddress
        try {
            if (Marshal.ReadInt32(b) != 2) return "";   // AF_INET; the address is Address[2..5]
            return string.Format("{0}.{1}.{2}.{3}", Marshal.ReadByte(b, 6), Marshal.ReadByte(b, 7), Marshal.ReadByte(b, 8), Marshal.ReadByte(b, 9));
        } finally { WTSFreeMemory(b); }
    }
}
'@
    }
    [T3Wts]::ClientAddress($id)
}

# A screen lock (scripts/windows-t3/console.ps1) held for a session now.
function Locked([int]$id) {
    foreach ($f in "$consoleDir\session-$id.json", "$consoleDir\lock.json") {
        $l = if (Test-Path $f) { try { Get-Content $f -Raw | ConvertFrom-Json } catch { $null } }
        if ($l -and [int]$l.session -eq $id -and [datetime]$l.expires -gt (Get-Date)) { return $true }
    }
    $false
}

function Touch { (Get-Date).ToString('o') | Set-Content $lastUse }
function LastUse { if (Test-Path $lastUse) { [datetime](Get-Content $lastUse -Raw).Trim() } }

switch ($Verb) {
    'status' {
        $s = Session
        $word = if ($s) { 'signed-in' } else { 'signed-out' }
        $detail = if ($s) { "session $($s.Id) $($s.State)" } else { '' }
        $lu = LastUse
        (@($word, $detail, $(if ($lu) { "last use $($lu.ToString('yyyy-MM-dd HH:mm'))" })) | Where-Object { $_ }) -join '; '
    }
    'signin' {
        Touch
        if (Session) { 'signed-in' } else { Log "signin requested"; 'signed-out' }
    }
    'signout' {
        $s = Session
        if (-not $s) { 'signed-out'; exit 0 }
        & logoff.exe $s.Id
        Log "signed out on request, session $($s.Id)"
        'signed-out'
    }
    'who' {
        $s = Session
        $t = (Get-CimInstance -Namespace root\cimv2\TerminalServices -ClassName Win32_TSGeneralSetting -Filter "TerminalName='RDP-Tcp'").SSLCertificateSHA1Hash
        $c = Get-Item "Cert:\LocalMachine\Remote Desktop\$t" -ErrorAction SilentlyContinue
        $o = [ordered]@{ user = $User; session = 0; state = ''; client = ''; console = $false; idle = 0; busy = $false; desktop = $false; locked = $false; used = ''
            rdp_sha256 = $(if ($c) { -join ([Security.Cryptography.SHA256]::Create().ComputeHash($c.RawData) | ForEach-Object { $_.ToString('x2') }) } else { '' }) }
        if ($s) {
            $used = "$consoleDir\session-$($s.Id).used"
            $o.session = $s.Id; $o.state = $s.State; $o.console = $s.Name -eq 'console'; $o.idle = $s.IdleMinutes
            $o.client = if ($s.State -eq 'Active') { ClientAddress $s.Id } else { '' }
            # A person uses it: their own session, connected from anywhere but the
            # devvm, with input in the last 30 minutes (console.ps1's Person-Busy).
            $o.busy = $User -in $people -and $s.State -eq 'Active' -and $s.IdleMinutes -lt 30 -and $o.client -ne $devvm
            $o.desktop = @(Get-Process explorer -ErrorAction SilentlyContinue | Where-Object SessionId -eq $s.Id).Count -gt 0
            $o.locked = Locked $s.Id
            $o.used = if (Test-Path $used) { (Get-Content $used -Raw).Trim() } else { '' }
        }
        $o | ConvertTo-Json -Compress
    }
    'idle' {
        if ($env:SSH_ORIGINAL_COMMAND -ne $null) { exit 64 }
        if (-not (Session)) { exit 0 }
        if (-not (LastUse)) { Touch }   # a session nobody announced starts the clock now
        # A connection from the devvm is use (relay calls, Windows-MCP). Windows T3
        # comes through Traefik, so from elsewhere a connection counts only once it
        # has lasted a sample: the cluster's TCP probes never do.
        $seen = @{}
        for ($i = 0; $i -lt 18; $i++) {
            $s = Session
            if (-not $s) { exit 0 }
            $now = @{}
            Get-NetTCPConnection -LocalPort $ports -ErrorAction SilentlyContinue |
                Where-Object { $_.State -ne 'Listen' -and $_.RemoteAddress -notin '127.0.0.1', '::1', '0.0.0.0', '::' } |
                ForEach-Object { $now["$($_.RemoteAddress):$($_.RemotePort)"] = $_.RemoteAddress }
            $used = ($s.State -eq 'Active' -and $s.IdleMinutes -lt 30) -or
                @($now.Values | Where-Object { $_ -eq $devvm }).Count -gt 0 -or
                @($now.Keys | Where-Object { $seen.ContainsKey($_) }).Count -gt 0
            if ($used) { Touch }
            $seen = $now
            Start-Sleep 15
        }
        $s = Session
        if (-not $s -or $s.State -eq 'Active') { exit 0 }
        if (((Get-Date) - (LastUse)).TotalHours -lt $IdleHours) { exit 0 }
        if (Locked $s.Id) { exit 0 }   # a relay send or an agent has his screen
        & logoff.exe $s.Id
        Log "signed out after $IdleHours idle hours, session $($s.Id)"
    }
}
