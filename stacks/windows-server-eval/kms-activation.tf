# KMS activation of VM 301's operating system.
#
# VM 301 installs from the Server 2025 Standard *Evaluation* media (main.tf,
# autounattend.xml.tftpl). An evaluation edition (TIMEBASED_EVAL channel) cannot
# be KMS-activated: Microsoft Volume Activation only accepts a GVLK on a
# non-evaluation edition. So this is a two-step change, run once:
#
#   1. Convert the edition in place with DISM /Set-Edition. This is ONE-WAY
#      (there is no path back to the evaluation SKU) and needs a reboot.
#      DISM /Get-TargetEditions on the eval box lists only ServerDatacenter and
#      ServerTurbine, so we target ServerDatacenter. Observed behaviour on this
#      media (2026-12-26): the conversion drops the eval timebomb and the box
#      comes back as a full ServerStandard (RETAIL channel), not Datacenter, so
#      the activation step below selects the GVLK from the edition that actually
#      results rather than assuming one. The run of 2026-12-27, from the same
#      pre-kms disk, came back as ServerDatacenter instead, so either can happen.
#   2. Install the matching KMS client key (GVLK) to put the OS on the
#      VOLUME_KMSCLIENT channel, point it at the homelab KMS
#      (vlmcs.viktorbarzin.me:1688, stacks/kms), and activate. Same posture as
#      VM 300's Windows: activated against our own vlmcsd emulator, not a
#      purchased licence. Fine for this homelab box; not for a billed workload.
#
# This replaces the 180-day OS evaluation clock (was expiring 2027-06-24) with a
# normal 180-day KMS cycle that slmgr renews automatically. The RDS grace-period
# clock in rds-licensing.tf is independent and unaffected.
#
# Idempotent: when the OS already reports a non-eval edition that is Licensed on
# the VOLUME_KMSCLIENT channel, every step is skipped and no reboot happens. The
# edition conversion itself only re-runs if this file changes or the guest is
# replaced.
resource "terraform_data" "kms_activation" {
  triggers_replace = filesha256("${path.module}/kms-activation.tf")

  lifecycle {
    replace_triggered_by = [
      proxmox_virtual_environment_vm.eval.id,
      terraform_data.rds.id,
    ]
  }

  # Run after the RDS roles and licensing are in place; the OS edition change
  # survives that setup, and keeping it last avoids an extra reboot mid-install.
  depends_on = [terraform_data.rds_licensing]

  connection {
    type        = "ssh"
    user        = "root"
    host        = local.pve_host
    private_key = ephemeral.vault_kv_secret_v2.infra.data["ssh_private_key"]
  }

  provisioner "remote-exec" {
    inline = [<<-SH
      set -euo pipefail
      VMID=${proxmox_virtual_environment_vm.eval.vm_id}

      # Server 2025 KMS client setup keys (GVLKs), from the KMS host's published
      # table (kms.viktorbarzin.me, Server section). The activation step picks
      # one by the edition the conversion actually yields.
      GVLK_STANDARD="TVRH6-WHNXV-R9WG3-9XRFY-MY832"
      GVLK_DATACENTER="D764K-2NDRG-47T6Q-P8T8W-YP6DF"
      KMS_HOST="vlmcs.viktorbarzin.me:1688"

      # Run a PowerShell snippet in the guest; print its out-data; fail unless
      # the guest process exited 0. Kept free of embedded single quotes so bash
      # quoting does not mangle it.
      guest_ps() {
        local timeout="$1" script="$2" out
        out=$(qm guest exec "$VMID" --timeout "$timeout" -- powershell.exe -NoProfile -NonInteractive -Command "$script")
        printf '%s\n' "$out" | jq -r '.["out-data"] // ""'
        printf '%s\n' "$out" | jq -e '.exited == 1 and .exitcode == 0' >/dev/null
      }

      # Full /dlv licence block as plain text; the checks below grep it.
      DLV_PS='if ($env:COMPUTERNAME -ne "WINSRV-EVAL") { exit 2 }; cscript //nologo C:\Windows\System32\slmgr.vbs /dlv'

      # Activated on a non-eval volume edition: Datacenter name (no "Eval"),
      # VOLUME_KMSCLIENT channel, and License Status: Licensed.
      activated_volume() {
        printf '%s' "$1" | grep -q 'VOLUME_KMSCLIENT' \
          && printf '%s' "$1" | grep -q 'License Status: Licensed' \
          && ! printf '%s' "$1" | grep -qi 'Eval'
      }

      dlv=$(guest_ps 120 "$DLV_PS")
      echo "Current OS licence state:"; printf '%s\n' "$dlv" | grep -E 'Name:|Description:|License Status:' || true

      if activated_volume "$dlv"; then
        echo "VM 301 OS is already KMS-activated on a volume edition; nothing to do."
        exit 0
      fi

      # Convert the edition if the box is still an evaluation SKU.
      if printf '%s' "$dlv" | grep -qi 'Eval'; then
        echo "Converting ServerStandardEval -> ServerDatacenter (one-way)..."
        CONVERT_PS="\$ErrorActionPreference='Stop'; if (\$env:COMPUTERNAME -ne 'WINSRV-EVAL') { throw 'guest' }; \$r = Start-Process -FilePath DISM.exe -ArgumentList '/online','/Set-Edition:ServerDatacenter','/ProductKey:$GVLK_DATACENTER','/AcceptEula','/NoRestart' -Wait -PassThru -NoNewWindow; \"DISMEXIT=\$(\$r.ExitCode)\""
        dism=$(guest_ps 1800 "$CONVERT_PS")
        echo "DISM result: $dism"
        # 0 = done, 3010 = done, reboot required. Anything else is a failure.
        code=$(printf '%s' "$dism" | sed -n 's/.*DISMEXIT=\([0-9]*\).*/\1/p')
        if [ "$code" != "0" ] && [ "$code" != "3010" ]; then
          echo "DISM /Set-Edition failed with exit $code"; exit 1
        fi

        echo "Rebooting guest to apply the edition change..."
        qm guest exec "$VMID" --timeout 60 -- powershell.exe -NoProfile -Command "shutdown.exe /r /t 5 /c 'Edition conversion'" >/dev/null 2>&1 || true

        # Let it start shutting down, then wait for the guest agent to return.
        sleep 45
        echo "Waiting for the guest to come back (edition conversion runs during boot)..."
        back=""
        for i in $(seq 1 60); do
          now=$(guest_ps 30 "$DLV_PS" 2>/dev/null) || { sleep 15; continue; }
          if printf '%s' "$now" | grep -q 'License Status:'; then back="$now"; break; fi
          sleep 15
        done
        [ -n "$back" ] || { echo "Guest did not return after the edition conversion within ~15 min"; exit 1; }
        echo "Guest is back after conversion:"; printf '%s\n' "$back" | grep -E 'Name:|Description:' || true
        if printf '%s' "$back" | grep -qi 'Eval'; then
          echo "Edition is still an evaluation SKU after conversion; aborting."; exit 1
        fi
      fi

      # Pick the GVLK that matches the edition the conversion produced, install
      # it (puts the OS on the VOLUME_KMSCLIENT channel), point at the KMS host,
      # and activate. slmgr is synchronous via cscript.
      cur=$(guest_ps 120 "$DLV_PS")
      if printf '%s' "$cur" | grep -q 'ServerDatacenter'; then
        GVLK="$GVLK_DATACENTER"; echo "Edition is Datacenter; using Datacenter GVLK."
      else
        GVLK="$GVLK_STANDARD"; echo "Edition is Standard; using Standard GVLK."
      fi

      echo "Pointing at the KMS host and activating..."
      ACTIVATE_PS="\$ErrorActionPreference='Stop'; if (\$env:COMPUTERNAME -ne 'WINSRV-EVAL') { throw 'guest' }; \$s='C:\\Windows\\System32\\slmgr.vbs'; cscript //nologo \$s /ipk $GVLK | Out-Null; cscript //nologo \$s /skms $KMS_HOST | Out-Null; cscript //nologo \$s /ato | Out-Null; cscript //nologo \$s /dlv"
      final=$(guest_ps 300 "$ACTIVATE_PS")
      echo "Final OS licence state:"; printf '%s\n' "$final" | grep -E 'Name:|Description:|License Status:' || true

      if ! activated_volume "$final"; then
        echo "KMS activation did not reach Licensed/volume state"; exit 1
      fi
      echo "VM 301 OS KMS-activated."
    SH
    ]
  }
}
