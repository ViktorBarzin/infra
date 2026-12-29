# Makes VM 300 reachable by Ansible: Windows' OpenSSH Server, key login for
# local admins from the devvm only. Run once as SYSTEM through the Proxmox guest
# agent by scripts/vm300-bootstrap.py (a blank or rebuilt Windows has no other
# way in); after that playbooks/vm300.yml owns this state. ADR-0056.
param([Parameter(Mandatory)][string]$PublicKey, [string]$Devvm = '10.0.10.10')
$ErrorActionPreference = 'Stop'

$cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0'
if ($cap.State -ne 'Installed') { Add-WindowsCapability -Online -Name $cap.Name | Out-Null }

# The capability adds an allow rule for every address. Allow rules add up, so
# a devvm-only rule restricts nothing until that default rule is off.
Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Disable-NetFirewallRule
if (-not (Get-NetFirewallRule -Name 'vm300-ansible-ssh' -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -Name 'vm300-ansible-ssh' -DisplayName 'vm300-ansible-ssh' -Direction Inbound `
        -Protocol TCP -LocalPort 22 -RemoteAddress $Devvm -Action Allow | Out-Null
}

# Keys of Administrators-group members live in one file that only SYSTEM and
# Administrators may hold; with any other ACL entry sshd ignores it silently.
$keys = "$env:ProgramData\ssh\administrators_authorized_keys"
New-Item -ItemType Directory -Force "$env:ProgramData\ssh" | Out-Null
[IO.File]::WriteAllText($keys, $PublicKey.Trim() + "`n")
& icacls.exe $keys /inheritance:r /grant 'SYSTEM:F' /grant '*S-1-5-32-544:F' | Out-Null

# Start once so sshd writes its default sshd_config and host keys.
Set-Service sshd -StartupType Automatic
Start-Service sshd
$conf = "$env:ProgramData\ssh\sshd_config"
$text = Get-Content $conf -Raw
foreach ($k in 'PasswordAuthentication', 'KbdInteractiveAuthentication') {
    $text = $text -replace "(?m)^#?$k\s+\w+", "$k no"
    if ($text -notmatch "(?m)^$k no") { $text = "$k no`n" + $text }
}
[IO.File]::WriteAllText($conf, $text)
New-ItemProperty 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -Force `
    -Value "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" | Out-Null
Restart-Service sshd
"sshd $((Get-Service sshd).Status), key for $(($PublicKey -split ' ')[2])"
