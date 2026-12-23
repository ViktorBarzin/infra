<#
Console lock for VM 300 (ADR-0054). Win10 Pro shows one desktop at a time, so
every GUI user of the screen takes this lock first: agents in a Windows T3
(through Windows-MCP) and the Viber relay when it sends.

  console.ps1 take    -Owner <name> [-WaitSeconds 600] [-LeaseMinutes 30] [-NoSwitch]
  console.ps1 release -Owner <name> [-NoSwitch]
  console.ps1 status

take    waits for the lock, refuses while Emo has used his session in the last
        30 minutes, then moves the caller's session to the console.
release gives the console back to the session that had it before take, and
        frees the lock. Run it when the GUI work is done, also after a failure.
-NoSwitch takes or frees only the lock and leaves the console where it is: for
        SYSTEM callers that move the console themselves (the second-signin
        boot task, the Viber deployer).
Exit codes: 0 done, 2 timed out waiting (message says who holds the screen).
#>
param(
    [Parameter(Mandatory = $true, Position = 0)][ValidateSet('take', 'release', 'status')][string]$Action,
    [string]$Owner = $env:USERNAME,
    [int]$WaitSeconds = 600,
    [int]$LeaseMinutes = 30,
    [switch]$NoSwitch
)
$ErrorActionPreference = 'Stop'
$Root = 'C:\ProgramData\t3-windows\console'
$Lock = Join-Path $Root 'lock.json'
$Request = Join-Path $Root 'request.json'
$HumanUser = 'emo'          # the person who uses VM 300's screen
$HumanIdleMinutes = 30      # no agent takes the screen while he was active this recently

function Get-Sessions {
    # `query user` columns: USERNAME SESSIONNAME ID STATE IDLE LOGON; SESSIONNAME is
    # empty for a disconnected session.
    $out = & query.exe user 2>$null
    foreach ($line in ($out | Select-Object -Skip 1)) {
        $t = $line.Substring(1).Trim() -split '\s+'
        if ($t[1] -match '^\d+$') { $name = ''; $id = $t[1]; $state = $t[2]; $idle = $t[3] }
        else { $name = $t[1]; $id = $t[2]; $state = $t[3]; $idle = $t[4] }
        [pscustomobject]@{ User = $t[0].ToLower(); Name = $name; Id = [int]$id; State = $state; IdleMinutes = (ConvertTo-Minutes $idle) }
    }
}

function ConvertTo-Minutes([string]$s) {
    if ($s -in @('.', 'none', '')) { return 0 }
    if ($s -match '^(\d+)\+(\d+):(\d+)$') { return [int]$matches[1] * 1440 + [int]$matches[2] * 60 + [int]$matches[3] }
    if ($s -match '^(\d+):(\d+)$') { return [int]$matches[1] * 60 + [int]$matches[2] }
    if ($s -match '^\d+$') { return [int]$s }
    return 0
}

function My-Session { (Get-Process -Id $PID).SessionId }

function Read-Lock {
    if (-not (Test-Path $Lock)) { return $null }
    try { Get-Content $Lock -Raw | ConvertFrom-Json } catch { $null }
}

function Try-CreateLock($obj) {
    try {
        $fs = [IO.File]::Open($Lock, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $b = [Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Compress))
        $fs.Write($b, 0, $b.Length); $fs.Close(); return $true
    } catch [IO.IOException] { return $false }
}

function Switch-Console([int]$session) {
    # tscon to another user's session needs SYSTEM; the console-switch task runs it.
    @{ session = $session } | ConvertTo-Json -Compress | Set-Content -Path $Request -Encoding UTF8
    & schtasks.exe /run /tn '\t3-windows\console-switch' | Out-Null
    for ($i = 0; $i -lt 40 -and (Test-Path $Request); $i++) { Start-Sleep -Milliseconds 500 }
    Start-Sleep -Seconds 1
    $s = Get-Sessions | Where-Object Id -eq $session
    if (-not $s -or $s.Name -ne 'console' -or $s.State -ne 'Active') { throw "console switch to session $session failed" }
}

function Human-Busy {
    $me = (My-Session)
    $h = Get-Sessions | Where-Object { $_.User -eq $HumanUser -and $_.State -eq 'Active' -and $_.Id -ne $me }
    return [bool]($h | Where-Object { $_.IdleMinutes -lt $HumanIdleMinutes })
}

switch ($Action) {
    'status' {
        $l = Read-Lock
        if ($l) { "held by $($l.owner) (session $($l.session)) until $($l.expires)" } else { 'free' }
        Get-Sessions | Format-Table -AutoSize | Out-String
        exit 0
    }
    'take' {
        $me = My-Session
        $deadline = (Get-Date).AddSeconds($WaitSeconds)
        while ($true) {
            $l = Read-Lock
            if ($l -and $l.owner -eq $Owner -and $l.session -eq $me) { break }   # already ours
            # stale: the lease ran out, or the holder's session is gone (signed out, rebooted)
            if ($l -and ([datetime]$l.expires -lt (Get-Date) -or
                    ([int]$l.session -ne 0 -and -not (Get-Sessions | Where-Object Id -eq ([int]$l.session))))) {
                Remove-Item $Lock -Force -ErrorAction SilentlyContinue; $l = $null }
            if (-not $l -and -not (Human-Busy)) {
                $console = Get-Sessions | Where-Object { $_.Name -eq 'console' } | Select-Object -First 1
                $obj = @{ owner = $Owner; session = $me; previous = $(if ($console) { $console.Id } else { $null });
                          taken = (Get-Date).ToString('o'); expires = (Get-Date).AddMinutes($LeaseMinutes).ToString('o') }
                if (Try-CreateLock $obj) { break }
            }
            if ((Get-Date) -gt $deadline) {
                $why = if ($l) { "held by $($l.owner) since $($l.taken)" } else { "$HumanUser is using the screen (active in the last $HumanIdleMinutes min)" }
                Write-Output "screen busy: $why; waited $WaitSeconds s"
                exit 2
            }
            Start-Sleep -Seconds 5
        }
        $cur = Get-Sessions | Where-Object Id -eq $me
        if (-not $NoSwitch -and ($cur.Name -ne 'console' -or $cur.State -ne 'Active')) { Switch-Console $me }
        "screen taken by $Owner (session $me)"
        exit 0
    }
    'release' {
        $l = Read-Lock
        if (-not $l) { 'lock already free'; exit 0 }
        if ($l.owner -ne $Owner) { "lock is held by $($l.owner), not $Owner; nothing released"; exit 0 }
        $prev = Get-Sessions | Where-Object Id -eq $l.previous
        if (-not $NoSwitch -and $prev -and $l.previous -ne $l.session) { try { Switch-Console $l.previous } catch { Write-Output "could not hand the screen back: $_" } }
        Remove-Item $Lock -Force
        "screen released by $Owner"
        exit 0
    }
}
