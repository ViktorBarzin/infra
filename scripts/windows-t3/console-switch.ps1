<#
Runs as SYSTEM from the on-demand task \t3-windows\console-switch.
console.ps1 writes request.json {"session": N}; this moves session N to the
console with tscon (no password needed as SYSTEM) and deletes the request.
#>
$ErrorActionPreference = 'Stop'
$Request = 'C:\ProgramData\t3-windows\console\request.json'
if (-not (Test-Path $Request)) { exit 0 }
try {
    $r = Get-Content $Request -Raw | ConvertFrom-Json
    $id = [int]$r.session
    $known = (& query.exe session 2>$null) -match "\s$id\s"
    if (-not $known) { throw "no session $id" }
    & tscon.exe $id /dest:console
} finally {
    Remove-Item $Request -Force -ErrorAction SilentlyContinue
}
