<#
Screen lock for Windows Server with RD Session Host, where each session has its
own desktop (VM 301; docs/architecture/t3-windows.md, "The screen"). Every GUI
user of a desktop takes the lock of its own session first: agents in a Windows
T3 or through Windows-MCP, and the Viber relays when they send.
playbooks/vm300.yml installs this only where vm300_own_desktops is on; VM 300
(Windows 10, one desktop) keeps its own copy until the switch.

  console.ps1 take    -Owner <name> [-WaitSeconds 600] [-LeaseMinutes 30] [-NoSwitch]
  console.ps1 release -Owner <name> [-NoSwitch]
  console.ps1 status

take    waits for the caller's session lock, so two agents in one desktop do
        not fight. In a session a client is connected to (an RDP client, or
        the console) that is all: the desktop is there, and nothing moves.
        It waits while a person uses their own session: Emo's or Valia's,
        connected from anywhere but the devvm, with input in the last 30
        minutes. A disconnected session has no desktop to draw on, so take
        then also takes the console lock and moves the session to the
        console, one session at a time: the Viber relays need this when nobody
        is connected. `homelab vm300 screen <user>` on the devvm connects a
        session instead, so several can be driven at once.
release frees the caller's session lock. When take moved the session to the
        console, release gives the console back to the session that had it,
        or disconnects this one, which leaves the console at the sign-in
        screen. Run it when the GUI work is done, also after a failure.
-NoSwitch takes or frees only the console lock and moves nothing: for SYSTEM
        callers that move the console themselves (the Viber deployer).
Exit codes: 0 done, 2 timed out waiting (the message says why).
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
$ConsoleLock = Join-Path $Root 'lock.json'
$Request = Join-Path $Root 'request.json'
$People = 'emo', 'valia'   # people who use their own sessions by hand
$PersonIdleMinutes = 30    # no agent takes a person's desktop while they used it this recently
$Devvm = '10.0.10.10'      # agents' RDP connections come from here (homelab vm300 screen)

function ConvertTo-Minutes([string]$s) {
    if ($s -in @('.', 'none', '')) { return 0 }
    if ($s -match '^(\d+)\+(\d+):(\d+)$') { return [int]$matches[1] * 1440 + [int]$matches[2] * 60 + [int]$matches[3] }
    if ($s -match '^(\d+):(\d+)$') { return [int]$matches[1] * 60 + [int]$matches[2] }
    if ($s -match '^\d+$') { return [int]$s }
    return 0
}

function Get-Sessions {
    # `query user` columns: USERNAME SESSIONNAME ID STATE IDLE LOGON; SESSIONNAME is
    # empty for a disconnected session.
    # query.exe writes 'No User exists' to stderr when nobody is signed in, and PowerShell 5.1 turns
    # that into a terminating error under ErrorActionPreference Stop even with 2>$null; cmd drops it.
    $out = & cmd.exe /c 'query user 2>nul'
    foreach ($line in ($out | Select-Object -Skip 1)) {
        $t = $line.Substring(1).Trim() -split '\s+'
        if ($t[1] -match '^\d+$') { $name = ''; $id = $t[1]; $state = $t[2]; $idle = $t[3] }
        else { $name = $t[1]; $id = $t[2]; $state = $t[3]; $idle = $t[4] }
        [pscustomobject]@{ User = $t[0].ToLower(); Name = $name; Id = [int]$id; State = $state; IdleMinutes = (ConvertTo-Minutes $idle) }
    }
}

function My-Session { (Get-Process -Id $PID).SessionId }
function Console-Session { Get-Sessions | Where-Object Name -eq 'console' | Select-Object -First 1 }

# The IPv4 address of the client connected to a session; '' for the console.
function Client-Address([int]$id) {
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

# A person uses this session: their own, connected from anywhere but the devvm,
# with input in the last $PersonIdleMinutes minutes.
function Person-Busy($s) {
    $s -and $s.User -in $People -and $s.State -eq 'Active' -and $s.IdleMinutes -lt $PersonIdleMinutes -and
        ((Client-Address $s.Id) -ne $Devvm)
}

function Read-Json($path) {
    if (-not (Test-Path $path)) { return $null }
    try { Get-Content $path -Raw | ConvertFrom-Json } catch { $null }
}

function Try-Create($path, $obj) {
    try {
        $fs = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $b = [Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Compress))
        $fs.Write($b, 0, $b.Length); $fs.Close(); return $true
    } catch [IO.IOException] { return $false }
}

# A lock is stale when its lease ran out, or the session it names is gone or
# now belongs to someone else (session ids are reused).
function Remove-Stale($path) {
    $l = Read-Json $path
    if (-not $l) { return $null }
    $s = if ([int]$l.session -ne 0) { Get-Sessions | Where-Object Id -eq ([int]$l.session) }
    if ([datetime]$l.expires -lt (Get-Date) -or ([int]$l.session -ne 0 -and (-not $s -or ($l.user -and $s.User -ne $l.user)))) {
        Remove-Item $path -Force -ErrorAction SilentlyContinue; return $null
    }
    return $l
}

function New-Lock([int]$session, $extra) {
    $s = Get-Sessions | Where-Object Id -eq $session
    $o = @{ owner = $Owner; session = $session; user = $(if ($s) { $s.User } else { '' })
            taken = (Get-Date).ToString('o'); expires = (Get-Date).AddMinutes($LeaseMinutes).ToString('o') }
    foreach ($k in $extra.Keys) { $o[$k] = $extra[$k] }
    $o
}

function Session-Lock([int]$id) { Join-Path $Root "session-$id.json" }
# Last take or release in a session: `homelab vm300 screen` disconnects a
# session nobody has used the screen of for a while (session.ps1 who).
function Touch-Used([int]$id) { (Get-Date).ToUniversalTime().ToString('o') | Set-Content (Join-Path $Root "session-$id.used") }

# $true when $Owner in $session holds the lock at $path now (taken or already held).
function Take-Lock($path, [int]$session, $extra = @{}) {
    $l = Remove-Stale $path
    if ($l) { return ($l.owner -eq $Owner -and [int]$l.session -eq $session) }
    Try-Create $path (New-Lock $session $extra)
}

function Take-ConsoleLock([int]$session) {
    $c = Console-Session
    Take-Lock $ConsoleLock $session @{ previous = $(if ($c) { $c.Id } else { $null }) }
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

switch ($Action) {
    'status' {
        $l = Remove-Stale $ConsoleLock
        if ($l) { "console: held by $($l.owner) (session $($l.session)) until $($l.expires)" } else { 'console: free' }
        foreach ($f in (Get-ChildItem $Root -Filter 'session-*.json' -ErrorAction SilentlyContinue)) {
            $l = Remove-Stale $f.FullName
            if ($l) { "session $($l.session): held by $($l.owner) until $($l.expires)" }
        }
        Get-Sessions | Select-Object User, Name, Id, State, IdleMinutes, @{ n = 'Client'; e = { Client-Address $_.Id } } |
            Format-Table -AutoSize | Out-String
        exit 0
    }
    'take' {
        $me = My-Session
        $deadline = (Get-Date).AddSeconds($WaitSeconds)
        $mine = Session-Lock $me
        $held = (Read-Json $mine) -and (Read-Json $mine).owner -eq $Owner
        while ($true) {
            $why = $null
            if ($NoSwitch) {
                if (Take-ConsoleLock $me) { "console lock taken by $Owner"; exit 0 }
                $why = "the console is held by $((Read-Json $ConsoleLock).owner)"
            }
            elseif (Take-Lock $mine $me) {
                $s = Get-Sessions | Where-Object Id -eq $me
                if ($s.State -eq 'Active') {
                    if (Person-Busy $s) { $why = "$($s.User) is using this desktop (input in the last $PersonIdleMinutes min)" }
                    else { Touch-Used $me; "screen taken by $Owner (session $me, its own desktop)"; exit 0 }
                }
                else {
                    $c = Console-Session
                    if ($c -and $c.Id -ne $me -and (Person-Busy $c)) { $why = "$($c.User) is using the console" }
                    elseif (Take-ConsoleLock $me) {
                        try { Switch-Console $me }
                        catch { Remove-Item $ConsoleLock, $mine -Force -ErrorAction SilentlyContinue; throw }
                        Touch-Used $me
                        "screen taken by $Owner (session $me, moved to the console)"
                        exit 0
                    }
                    else { $why = "the console is held by $((Read-Json $ConsoleLock).owner)" }
                }
            }
            else { $why = "this desktop is held by $((Read-Json $mine).owner)" }
            if ((Get-Date) -gt $deadline) {
                $l = Read-Json $mine
                if (-not $held -and $l -and $l.owner -eq $Owner) { Remove-Item $mine -Force -ErrorAction SilentlyContinue }
                Write-Output "screen busy: $why; waited $WaitSeconds s"
                exit 2
            }
            Start-Sleep -Seconds 5
        }
    }
    'release' {
        $me = My-Session
        if ($NoSwitch) {
            $l = Read-Json $ConsoleLock
            if (-not $l) { 'console lock already free'; exit 0 }
            if ($l.owner -ne $Owner) { "console lock is held by $($l.owner), not $Owner; nothing released"; exit 0 }
            Remove-Item $ConsoleLock -Force
            "console lock released by $Owner"
            exit 0
        }
        $mine = Session-Lock $me
        $l = Read-Json $mine
        if (-not $l) { 'lock already free'; exit 0 }
        if ($l.owner -ne $Owner) { "lock is held by $($l.owner), not $Owner; nothing released"; exit 0 }
        $c = Read-Json $ConsoleLock
        if ($c -and $c.owner -eq $Owner -and [int]$c.session -eq $me) {
            # Give the console back only if this session still has it: a client
            # that connected to it meanwhile keeps it.
            $s = Get-Sessions | Where-Object Id -eq $me
            if ($s.Name -eq 'console') {
                $prev = if ($c.previous) { Get-Sessions | Where-Object Id -eq ([int]$c.previous) }
                try { if ($prev -and $prev.Id -ne $me) { Switch-Console $prev.Id } else { & tsdiscon.exe } }
                catch { Write-Output "could not give the console back: $_" }
            }
            Remove-Item $ConsoleLock -Force
        }
        Touch-Used $me
        Remove-Item $mine -Force
        "screen released by $Owner"
        exit 0
    }
}
