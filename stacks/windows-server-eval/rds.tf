# The guest agent is available after the unattended install. Run again if
# Proxmox replaces the guest, even when it keeps the same numeric VM ID.
resource "terraform_data" "rds" {
  triggers_replace = filesha256("${path.module}/rds.tf")

  lifecycle {
    replace_triggered_by = [proxmox_virtual_environment_vm.eval.id]
  }

  connection {
    type        = "ssh"
    user        = "root"
    host        = local.pve_host
    private_key = ephemeral.vault_kv_secret_v2.infra.data["ssh_private_key"]
  }

  provisioner "remote-exec" {
    inline = [<<-SH
      set -e
      result=$(qm guest exec ${proxmox_virtual_environment_vm.eval.vm_id} --timeout 1200 -- powershell.exe -NoProfile -NonInteractive -Command '
        $ErrorActionPreference = "Stop"
        if ($env:COMPUTERNAME -ne "WINSRV-EVAL") { throw "Unexpected guest" }
        $install = Install-WindowsFeature -Name RDS-RD-Server,RDS-Licensing -IncludeManagementTools
        if (!$install.Success) { throw $install.ExitCode }
        if ($install.RestartNeeded -eq "Yes") {
          shutdown.exe /r /t 15 /c "Finish Remote Desktop Services installation"
          exit $LASTEXITCODE
        }
      ')
      printf '%s\n' "$result" | jq -e '.exited == 1 and .exitcode == 0' || { printf '%s\n' "$result"; exit 1; }
    SH
    ]
  }
}
