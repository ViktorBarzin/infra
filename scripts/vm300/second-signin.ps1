# Signs a second Windows user in on VM 300 after a boot, then gives the console
# back to the autologon user. Installed by playbooks/vm300.yml as the SYSTEM
# startup task `second-signin`; docs/architecture/viber.md.
#
# Windows 10 Pro signs one user in by itself, and an RDP sign-in for a second
# user is refused while the console user does not answer the hand-over prompt.
# So this points Winlogon's autologon at the second user, frees the console,
# lets Winlogon sign that user in, then points autologon back. The passwords are
# DPAPI files only SYSTEM on this machine can read; they reach Winlogon through
# viber-relay.exe install-autologon on stdin, never on a command line.
param([string]$Second = 'Emo', [string]$Primary = 'wizard', [switch]$Force)
$ErrorActionPreference = 'Stop'
$dir = 'C:\ProgramData\second-signin'
$relay = 'C:\ProgramData\viktor-viber\relay\viber-relay.exe'

function Log($m) { "$(Get-Date -Format s) $m" | Add-Content "$dir\signin.log" }

function Sessions {
    (& query.exe user 2>$null) | Select-Object -Skip 1 | ForEach-Object {
        $t = $_.Substring(1).Trim() -split '\s+'
        [pscustomobject]@{ User = $t[0].ToLower(); Id = [int]$(if ($t[1] -match '^\d+$') { $t[1] } else { $t[2] }) }
    }
}
function SessionOf($u) { Sessions | Where-Object User -eq $u.ToLower() | Select-Object -First 1 }

function Password($u) {
    $s = Get-Content "$dir\$($u.ToLower()).dat" | ConvertTo-SecureString
    [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s))
}

function SetAutologon($u) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo $relay, "install-autologon $u"
    $psi.UseShellExecute = $false; $psi.RedirectStandardInput = $true; $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.StandardInput.Write((Password $u)); $p.StandardInput.Close(); $p.WaitForExit()
    if ($p.ExitCode -ne 0) { throw "install-autologon $u failed: $($p.StandardError.ReadToEnd())" }
}

function DesktopUp($u) {
    $s = SessionOf $u
    $s -and @(Get-Process explorer -IncludeUserName -ErrorAction SilentlyContinue |
        Where-Object { $_.UserName -like "*\$u" -and $_.SessionId -eq $s.Id }).Count -gt 0
}

for ($i = 0; $i -lt 120 -and -not (DesktopUp $Primary); $i++) { Start-Sleep 5 }
if (-not (DesktopUp $Primary)) { Log "no $Primary desktop after 10 minutes"; exit 1 }
if ((SessionOf $Second) -and -not $Force) { exit 0 }  # quiet: the boot task repeats
Start-Sleep 30  # let the primary user's startup apps settle

# The console lock (ADR-0054, C:\ProgramData\t3-windows\console.ps1) keeps GUI
# agents off the screen while the console moves. After 5 minutes it goes ahead
# anyway: Emo's apps need his session more than an agent needs the screen.
$lock = 'C:\ProgramData\t3-windows\console.ps1'
if (Test-Path $lock) {
    $r = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $lock take -Owner second-signin -NoSwitch -WaitSeconds 300
    Log "console lock: $r"
}
try {
    SetAutologon $Second
    & tsdiscon.exe (SessionOf $Primary).Id
    for ($i = 0; $i -lt 60 -and -not (DesktopUp $Second); $i++) { Start-Sleep 5 }
    if (DesktopUp $Second) { Log "$Second signed in, session $((SessionOf $Second).Id)"; Start-Sleep 45 }
    else { Log "$Second did not sign in within 5 minutes" }
}
finally {
    SetAutologon $Primary
    # install-autologon sets ForceAutoLogon=1, which the hand-over needs. Left on,
    # it signs the primary user back in on the console whenever an RDP client
    # takes that user's session, and throws the client off.
    Set-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' ForceAutoLogon '0'
    $p = SessionOf $Primary
    if ($p) { & tscon.exe $p.Id /dest:console }
    Log "autologon and console back to $Primary"
    if (Test-Path $lock) { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $lock release -Owner second-signin -NoSwitch | Out-Null }
}
