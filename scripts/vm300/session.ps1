# Emo's Windows session on VM 300, on demand (specs/003-viber host.signin-on-demand,
# host.idle-signout; docs/architecture/t3-windows.md, "Emo's session on demand").
#
#   session.ps1 signin    sign Emo in through the second-signin task; counts as use
#   session.ps1 status    first word: signed-in, signing-in or signed-out
#   session.ps1 signout   sign Emo out now
#   session.ps1 idle      SYSTEM task emo-idle-signout, every 5 minutes: watches for
#                         use for 4.5 minutes, then signs Emo out after 4 idle hours
#
# Installed by playbooks/vm300.yml. Emo's devvm key logs in with this script as a
# forced command, so over SSH the verb comes from SSH_ORIGINAL_COMMAND and `idle`
# is refused. `homelab vm300` sends the same command line for every caller.
param([string]$Verb, [string]$User = 'emo', [double]$IdleHours = 4)
$ErrorActionPreference = 'Stop'
$dir = 'C:\ProgramData\second-signin'
$lastUse = "$dir\$User.last-use"
$ports = 8766, 3774, 8768   # his Viber relay, Windows T3, Windows-MCP
$devvm = '10.0.10.10'
$lockFile = 'C:\ProgramData\t3-windows\console\lock.json'

if ($env:SSH_ORIGINAL_COMMAND -ne $null) {
    $Verb = if ($env:SSH_ORIGINAL_COMMAND -match '\b(signin|status|signout)\s*$') { $matches[1] } else { '' }
}
if ($Verb -notin 'signin', 'status', 'signout', 'idle') { 'usage: session.ps1 signin|status|signout'; exit 64 }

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
    foreach ($line in ((& query.exe user 2>$null) | Select-Object -Skip 1)) {
        $t = $line.Substring(1).Trim() -split '\s+'
        if ($t[0].ToLower() -ne $User) { continue }
        $o = if ($t[1] -match '^\d+$') { 0 } else { 1 }
        return [pscustomobject]@{ Id = [int]$t[1 + $o]; State = $t[2 + $o]; IdleMinutes = Minutes $t[3 + $o] }
    }
}

function Touch { (Get-Date).ToString('o') | Set-Content $lastUse }
function LastUse { if (Test-Path $lastUse) { [datetime](Get-Content $lastUse -Raw).Trim() } }
function SigningIn { (Get-ScheduledTask -TaskName second-signin).State -eq 'Running' }

switch ($Verb) {
    'status' {
        $s = Session
        $word = if ($s) { 'signed-in' } elseif (SigningIn) { 'signing-in' } else { 'signed-out' }
        $detail = if ($s) { "session $($s.Id) $($s.State)" } else { '' }
        $lu = LastUse
        (@($word, $detail, $(if ($lu) { "last use $($lu.ToString('yyyy-MM-dd HH:mm'))" })) | Where-Object { $_ }) -join '; '
    }
    'signin' {
        Touch
        if (Session) { 'signed-in'; exit 0 }
        if (-not (SigningIn)) { Start-ScheduledTask -TaskName second-signin; Log "signin requested" }
        'signing-in'
    }
    'signout' {
        $s = Session
        if (-not $s) { 'signed-out'; exit 0 }
        & logoff.exe $s.Id
        Log "signed out on request, session $($s.Id)"
        'signed-out'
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
        if (SigningIn) { exit 0 }   # mid hand-over
        $lock = if (Test-Path $lockFile) { try { Get-Content $lockFile -Raw | ConvertFrom-Json } catch { $null } }
        if ($lock -and [datetime]$lock.expires -gt (Get-Date)) { exit 0 }   # a relay send or an agent has the screen
        & logoff.exe $s.Id
        Log "signed out after $IdleHours idle hours, session $($s.Id)"
    }
}
