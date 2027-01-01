# Emo administers the shared Windows machine in the Proxmox UI and through the
# guest agent (console, power, agent/exec for his Office file check).
#
# A VM destroy purges every ACL on /vms/<id>, so this grant lives with the VM:
# replace_triggered_by re-creates it in the same apply that rebuilds the VM.
# It was an Ansible task before (playbooks/pve-host.yml, tag emo-vms) and was
# lost when the 2026-12-29 rebuild ran without a playbook rerun (infra #406).
# Emo's other guests (103, 300) are not Terraform VMs and stay in that task.
resource "proxmox_acl" "emo_winsrv" {
  provider  = proxmoxbpg
  path      = "/vms/${proxmox_virtual_environment_vm.winsrv.vm_id}"
  user_id   = "emo@pam"
  role_id   = "Administrator"
  propagate = true

  lifecycle {
    replace_triggered_by = [proxmox_virtual_environment_vm.winsrv]
  }
}
