# Per-User RDS licensing on VM 301.
#
# What this does and does not get us. The RD Licensing role (installed in
# rds.tf) is put into Per-User mode, pointed at itself as the license server,
# and the license server is activated against Microsoft's clearinghouse under a
# generic placeholder identity (no personal data). Microsoft does NOT enforce
# or track Per-User CALs on a workgroup server (Learn, "rds-client-access-
# license": per-user CALs "can't be tracked within a workgroup" and "licensing
# isn't enforced"), so an activated license server in Per-User mode keeps
# issuing past the 120-day grace period with zero CAL packs installed. This is
# the same unlicensed-but-working posture as the vlmcsd KMS in stacks/kms, not
# a purchased licence. Fine for this homelab eval box; do not rely on it for a
# billed workload.
#
# The RDS grace period (120 days from 2026-12-26, so ~2026-04-25) is independent
# of OS licensing. This stack only removes the RDS grace-period cliff; the OS
# licence is handled in kms-activation.tf, which converted the box out of
# evaluation and KMS-activated it on a renewing 180-day cycle.
#
# Idempotent: activation is skipped when GetActivationStatus is already 0
# (activated), so re-applies make no second clearinghouse call. The mode and
# license-server-list calls converge to the same state every run.
resource "terraform_data" "rds_licensing" {
  triggers_replace = filesha256("${path.module}/rds-licensing.tf")

  # After kms_activation, whose edition change undoes an earlier activation.
  lifecycle {
    replace_triggered_by = [
      proxmox_virtual_environment_vm.winsrv.id,
      terraform_data.rds.id,
      terraform_data.kms_activation.id,
    ]
  }

  depends_on = [terraform_data.rds, terraform_data.kms_activation]

  connection {
    type        = "ssh"
    user        = "root"
    host        = local.pve_host
    private_key = ephemeral.vault_kv_secret_v2.infra.data["ssh_private_key"]
  }

  provisioner "remote-exec" {
    inline = [<<-SH
      set -e
      result=$(qm guest exec ${proxmox_virtual_environment_vm.winsrv.vm_id} --timeout 1200 -- powershell.exe -NoProfile -NonInteractive -Command '
        $ErrorActionPreference = "Stop"
        if ($env:COMPUTERNAME -ne "WINSRV") { throw "Unexpected guest $env:COMPUTERNAME" }

        # 1. Activate the license server (once) under a placeholder identity.
        $ls = Get-CimInstance -Namespace "root\cimv2" -ClassName Win32_TSLicenseServer
        $status = (Invoke-CimMethod -InputObject $ls -MethodName GetActivationStatus).ActivationStatus
        # After a computer rename (WINSRV-EVAL to WINSRV) or an edition change
        # (the DISM conversion in kms-activation.tf, seen on the rebuild), both
        # on 2026-12-29, the server reports status 3, which the docs do not
        # list (0 activated, 1 not, 2 unknown), and ActivateServerAutomatic
        # refuses with 0x80006025. ReactivateServerAutomatic with reason 0
        # ("redeployed") activates it again. Step 4 checks the result.
        if ($status -ne 0) {
          Set-CimInstance -InputObject $ls -Property @{ FirstName = "Homelab"; LastName = "Admin"; Company = "Homelab"; CountryRegion = "Bulgaria" }
          $ls = Get-CimInstance -Namespace "root\cimv2" -ClassName Win32_TSLicenseServer
          if ($status -eq 3) {
            $act = Invoke-CimMethod -InputObject $ls -MethodName ReactivateServerAutomatic -Arguments @{ Reason = [uint32]0 }
          } else {
            $act = Invoke-CimMethod -InputObject $ls -MethodName ActivateServerAutomatic
          }
          if ($act.ReturnValue -ne 0) { throw "License server activation from status $status failed, return value $($act.ReturnValue)" }
        }

        # 2. Point the Session Host at the local license server.
        $set = Get-CimInstance -Namespace "root\cimv2\TerminalServices" -ClassName Win32_TerminalServiceSetting
        Invoke-CimMethod -InputObject $set -MethodName SetSpecifiedLicenseServerList -Arguments @{ SpecifiedLSList = @("WINSRV") } | Out-Null

        # 3. Set Per-User licensing mode (4).
        Invoke-CimMethod -InputObject $set -MethodName ChangeMode -Arguments @{ LicensingType = [uint32]4 } | Out-Null

        # 4. Verify the end state, fail loudly otherwise.
        $ls = Get-CimInstance -Namespace "root\cimv2" -ClassName Win32_TSLicenseServer
        $actStatus = (Invoke-CimMethod -InputObject $ls -MethodName GetActivationStatus).ActivationStatus
        $set = Get-CimInstance -Namespace "root\cimv2\TerminalServices" -ClassName Win32_TerminalServiceSetting
        $access = (Invoke-CimMethod -InputObject $set -MethodName CanAccessLicenseServer -Arguments @{ ServerName = "WINSRV" }).AccessAllowed
        if ($actStatus -ne 0) { throw "License server not activated (status $actStatus)" }
        if ($set.LicensingType -ne 4) { throw "Licensing mode is $($set.LicensingType), expected 4 (Per User)" }
        if (-not $access) { throw "Session Host cannot access the license server" }
        "RDS Per-User licensing OK: activated, mode=$($set.LicensingType), access=$access"
      ')
      printf '%s\n' "$result" | jq -e '.exited == 1 and .exitcode == 0' || { printf '%s\n' "$result"; exit 1; }
    SH
    ]
  }
}
