# Reset of the RD Session Host licensing grace period, which runs out 120 days
# after the role starts counting (no CALs are installed). A Windows scheduled
# task runs rds-grace-reset.ps1 as SYSTEM every day at 04:00 guest time (Sofia).
# The script restarts the server only when fewer than 14 days are left, about
# once every 3.5 months (Viktor, 2026-12-30: no monthly restart of the shared
# machine). If the VM is off at 04:00, the task runs at the next start.
# Log: C:\ProgramData\rds-grace\reset.log.
# Each run pushes to Pushgateway job rds-grace-reset; the alerts are in group
# "VM 301" in stacks/monitoring. Delete that group when this stack goes.
locals {
  rds_grace_installer = <<-PS
    $ErrorActionPreference = "Stop"
    if ($env:COMPUTERNAME -ne "WINSRV") { throw "Unexpected guest" }
    $dir = "C:\ProgramData\rds-grace"
    New-Item -ItemType Directory -Force $dir | Out-Null
    [IO.File]::WriteAllBytes("$dir\reset.ps1", [Convert]::FromBase64String("${filebase64("${path.module}/rds-grace-reset.ps1")}"))
    $task = "Reset RDS grace period"
    schtasks.exe /Create /F /TN $task /SC DAILY /ST 04:00 /RU SYSTEM /RL HIGHEST /TR "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $dir\reset.ps1"
    if ($LASTEXITCODE -ne 0) { throw "schtasks exited $LASTEXITCODE" }
    Set-ScheduledTask -TaskName $task -Settings (New-ScheduledTaskSettingsSet -StartWhenAvailable) | Out-Null
  PS
}

resource "terraform_data" "rds_grace_reset" {
  triggers_replace = [
    filesha256("${path.module}/rds-grace-reset.tf"),
    filesha256("${path.module}/rds-grace-reset.ps1"),
  ]

  lifecycle {
    replace_triggered_by = [proxmox_virtual_environment_vm.winsrv.id]
  }

  depends_on = [terraform_data.rds]

  connection {
    type        = "ssh"
    user        = "root"
    host        = local.pve_host
    private_key = ephemeral.vault_kv_secret_v2.infra.data["ssh_private_key"]
  }

  provisioner "remote-exec" {
    inline = [<<-SH
      set -e
      result=$(qm guest exec ${proxmox_virtual_environment_vm.winsrv.vm_id} --timeout 120 -- powershell.exe -NoProfile -NonInteractive -EncodedCommand ${textencodebase64(local.rds_grace_installer, "UTF-16LE")})
      printf '%s\n' "$result" | jq -e '.exited == 1 and .exitcode == 0' || { printf '%s\n' "$result"; exit 1; }
    SH
    ]
  }
}
