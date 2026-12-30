# Resets the Remote Desktop licensing grace period on WINSRV (VM 301) when
# fewer than 14 days are left, so the shared machine restarts about once every
# 3.5 months instead of on a fixed date. The scheduled task "Reset RDS
# grace period" runs it as SYSTEM every day at 04:00; a daily check is what
# guarantees the reset lands before the count runs out. rds-grace-reset.tf
# installs both. Windows writes the deleted L$RTMTIMEBOMB value again at boot,
# with a new 120-day count.
$ErrorActionPreference = 'Stop'
$minDays = 14
$log = 'C:\ProgramData\rds-grace\reset.log'
function Write-Log($message) {
  Add-Content -Path $log -Value ('{0:u} {1}' -f (Get-Date).ToUniversalTime(), $message)
}
# For the alerts in group "VM 301" (stacks/monitoring). POST keeps the metrics
# a push leaves out, so a failed run keeps the last success time.
function Send-Metrics([bool]$ok) {
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $lines = @("rds_grace_reset_success $([int]$ok)", "rds_grace_reset_last_run_timestamp_seconds $now")
  if ($ok) { $lines += "rds_grace_reset_last_success_timestamp_seconds $now" }
  try {
    Invoke-RestMethod -Method Post -Uri 'http://10.0.20.100:30091/metrics/job/rds-grace-reset' -Body (($lines -join "`n") + "`n") -ContentType 'text/plain' -TimeoutSec 15 | Out-Null
  } catch {
    Write-Log "Could not reach Pushgateway: $_"
  }
}

try {
  $setting = Get-CimInstance -Namespace root/cimv2/TerminalServices -ClassName Win32_TerminalServiceSetting
  $daysLeft = (Invoke-CimMethod -InputObject $setting -MethodName GetGracePeriodDays).DaysLeft
  if ($daysLeft -ge $minDays) {
    Write-Log "$daysLeft days left; no reset needed"
    Send-Metrics $true
    exit 0
  }

  $sub = 'SYSTEM\CurrentControlSet\Control\Terminal Server\RCM\GracePeriod'
  $admins = [Security.Principal.SecurityIdentifier]'S-1-5-32-544'
  $hklm = [Microsoft.Win32.Registry]::LocalMachine
  $check = [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree
  $rights = [Security.AccessControl.RegistryRights]

  # By default NETWORK SERVICE owns the key and Administrators may only read.
  $key = $hklm.OpenSubKey($sub, $check, $rights::TakeOwnership)
  $acl = $key.GetAccessControl([Security.AccessControl.AccessControlSections]::None)
  $acl.SetOwner($admins)
  $key.SetAccessControl($acl)
  $key.Close()

  $key = $hklm.OpenSubKey($sub, $check, $rights::ChangePermissions)
  $acl = $key.GetAccessControl()
  $acl.AddAccessRule([Security.AccessControl.RegistryAccessRule]::new(
      $admins, 'FullControl', 'ContainerInherit', 'None', 'Allow'))
  $key.SetAccessControl($acl)
  $key.Close()

  $key = $hklm.OpenSubKey($sub, $true)
  $names = @($key.GetValueNames() | Where-Object { $_ -like 'L$RTMTIMEBOMB*' })
  foreach ($name in $names) { $key.DeleteValue($name) }
  $key.Close()

  shutdown.exe /r /t 300 /c 'Reset of the Remote Desktop licensing grace period. This server restarts in 5 minutes.'
  if ($LASTEXITCODE -ne 0) { throw "shutdown.exe exited $LASTEXITCODE" }
  Write-Log "$daysLeft days were left; deleted $($names.Count) value(s); restarting in 5 minutes"
  Send-Metrics $true
} catch {
  Write-Log "FAILED: $_"
  Send-Metrics $false
  exit 1
}
