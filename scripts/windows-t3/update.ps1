<#
Keeps the Windows T3 servers on the devvm's T3 version (ADR-0054). Runs hourly
as SYSTEM from the task \t3-windows\update, and once from the deployer.

It reads the devvm's version from https://t3.viktorbarzin.me/.well-known/t3/environment,
fetches that win32 build from the T3 GitHub release, and switches
C:\ProgramData\t3-windows\current to it. It defers while any T3 user has a
Claude running, so a switch never cuts an agent's turn. After the switch each
server must answer with the new version within 90 s, or it rolls back.
#>
param([string]$Version = '')
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Root = 'C:\ProgramData\t3-windows'
$Versions = Join-Path $Root 'versions'
$Current = Join-Path $Root 'current'
$Log = Join-Path $Root 'update.log'
$Accounts = Get-Content (Join-Path $Root 'accounts.json') -Raw | ConvertFrom-Json

function Log([string]$m) { "$(Get-Date -Format s) $m" | Add-Content -Path $Log; Write-Output $m }

function Server-Version([int]$port) {
    try { (Invoke-RestMethod -UseBasicParsing -TimeoutSec 5 "http://127.0.0.1:$port/.well-known/t3/environment").serverVersion } catch { $null }
}

# Only a signed-in user has a server: the others start on the current build at their next sign-in.
function Signed-In {
    # query.exe writes 'No User exists' to stderr when nobody is signed in, and PowerShell 5.1 turns
    # that into a terminating error under ErrorActionPreference Stop even with 2>$null; cmd drops it.
    $logged = (& cmd.exe /c 'query user 2>nul') | Out-String
    $Accounts | Where-Object { $logged -match "(?im)^\W?$([regex]::Escape($_.winuser))\s" }
}

# The signed-in users whose server does not answer with $Version.
function Stale { Signed-In | Where-Object { (Server-Version $_.port) -ne $Version } }

function Start-Servers {
    $on = @(Signed-In).winuser
    foreach ($a in $Accounts) {
        if ($on -contains $a.winuser) { Start-ScheduledTask -TaskPath '\t3-windows\' -TaskName $a.task }
        else { Log "$($a.winuser) is not signed in; its T3 starts at its next sign-in" }
    }
}

function Stop-Servers {
    # Stopping a task ends its conhost but leaves t3.exe running. The task starts t3.exe through
    # the current junction, so its Path is under current\, not versions\.
    foreach ($a in $Accounts) { Stop-ScheduledTask -TaskPath '\t3-windows\' -TaskName $a.task -ErrorAction SilentlyContinue }
    Get-Process t3 -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$Root\*" } | Stop-Process -Force
    Start-Sleep -Seconds 2
}

function Point-Current([string]$dir) {
    if (Test-Path $Current) { cmd /c rmdir "$Current" | Out-Null }
    cmd /c mklink /J "$Current" "$dir" | Out-Null
}

if (-not $Version) {
    $Version = (Invoke-RestMethod -UseBasicParsing -TimeoutSec 20 -UserAgent 'T3Code/1 (windows-t3-update)' 'https://t3.viktorbarzin.me/.well-known/t3/environment').serverVersion
}
if ($Version -notmatch '^[0-9A-Za-z.\-]+$') { throw "bad version '$Version'" }
$name = "t3-$Version-win32-x64"
$dir = Join-Path $Versions $name

if (-not (Test-Path (Join-Path $dir 't3.exe'))) {
    New-Item -ItemType Directory -Force -Path $Versions | Out-Null
    $zip = Join-Path $env:TEMP "$name.zip"
    Log "downloading $name"
    Invoke-WebRequest -UseBasicParsing -Uri "https://github.com/pingdotgg/t3code/releases/download/v$Version/$name.zip" -OutFile $zip
    & tar.exe -xf $zip -C $Versions
    Remove-Item $zip -Force
    if (-not (Test-Path (Join-Path $dir 't3.exe'))) { throw "t3.exe missing after extracting $name" }
}

$previous = if (Test-Path $Current) { (Get-Item $Current).Target | Select-Object -First 1 } else { $null }
if ($previous -eq $dir -and -not @(Stale).Count) { exit 0 }

$users = $Accounts.winuser
$busy = Get-Process claude -IncludeUserName -ErrorAction SilentlyContinue |
    Where-Object { $u = ($_.UserName -split '\\')[-1]; $users -contains $u }
if ($busy -and $previous) { Log "deferred ${Version}: Claude is running for $((($busy.UserName | Sort-Object -Unique) -join ', '))"; exit 0 }

Log "switching to $Version (was $previous)"
Stop-Servers
Point-Current $dir
Start-Servers

$deadline = (Get-Date).AddSeconds(90)
do {
    Start-Sleep -Seconds 5
    $bad = @(Stale)
} while ($bad.Count -and (Get-Date) -lt $deadline)

if ($bad.Count -and $previous) {
    Log "rollback: $($bad.winuser -join ', ') did not answer with $Version"
    Stop-Servers
    Point-Current $previous
    Start-Servers
    exit 1
}
Log "on $Version"

# keep the current and the previous build only
Get-ChildItem $Versions -Directory | Where-Object { $_.FullName -ne $dir -and $_.FullName -ne $previous } |
    ForEach-Object { Remove-Item $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
