# Simulated ha-fleet boxes: Proxmox VMs that stand in for a Dell Wyse 5070 at
# a client site, to test the zero-touch install end to end
# (docs/architecture/ha-fleet.md, "Testing with a simulated box").
#
# Each VM boots like a real box: UEFI with Secure Boot on and Microsoft's
# keys enrolled, an SMBIOS serial that plays the Dell service tag, the
# ha-fleet USB stick attached as a USB mass-storage device (bootindex 0
# plays the one F12 pick), and QEMU's FTDI usb-serial device in place of the
# RS485 adapter. Set usb_plugged = false to pull the stick out.
#
# kvm_arguments needs a root@pam password session (PVE refuses "args" from
# API tokens), so this stack signs in as root. The password is a copy of
# secret/viktor pve_password in secret/ha-fleet-sim, because the ephemeral
# read cannot decode secret/viktor's non-string fields. It stays outside
# secret/ha-fleet/, so no fleet role that reads that prefix reads Proxmox
# root. Remove a VM by deleting it from local.boxes.

ephemeral "vault_kv_secret_v2" "sim" {
  mount = "secret"
  name  = "ha-fleet-sim"
}

provider "proxmoxbpg" {
  endpoint = "https://192.168.1.127:8006/"
  username = "root@pam"
  password = ephemeral.vault_kv_secret_v2.sim.data["pve_root_password"]
  # PVE's self-signed certificate, as in stacks/opnsense.
  insecure = true
}

locals {
  # The stick image built by usb/build-usb.py in ha-fleet/fleet.
  usb_sha256 = "cbad7c996d2185e334ac8695d260fbb49306e67b6d939f0f7f13d1b8a9df5e13"
  usb_file   = "ha-fleet-usb-${substr(local.usb_sha256, 0, 12)}.img"

  boxes = {
    # sim1 = { vm_id = 310, serial = "SIM5070", mac = "BC:24:11:A2:51:48", ssh_port = 2310, usb_plugged = true }
  }
}

resource "proxmox_download_file" "usb" {
  provider           = proxmoxbpg
  count              = length(local.boxes) > 0 ? 1 : 0
  node_name          = "pve"
  datastore_id       = "local"
  content_type       = "iso"
  file_name          = local.usb_file
  url                = "https://forgejo.viktorbarzin.me/ha-fleet/fleet/raw/commit/0a9687f34d/usb/ha-fleet-usb.img"
  checksum           = local.usb_sha256
  checksum_algorithm = "sha256"
  overwrite          = false
}

resource "proxmox_virtual_environment_vm" "box" {
  provider    = proxmoxbpg
  for_each    = local.boxes
  depends_on  = [proxmox_download_file.usb]
  name        = "ha-fleet-${each.key}"
  node_name   = "pve"
  vm_id       = each.value.vm_id
  description = "Simulated ha-fleet box ${each.key} (stacks/ha-fleet-sim). Throwaway: remove it from local.boxes."
  tags        = ["ha-fleet", "simulation", "terraform"]

  on_boot         = false
  started         = true
  stop_on_destroy = true

  machine       = "q35"
  bios          = "ovmf"
  scsi_hardware = "virtio-scsi-single"

  efi_disk {
    datastore_id      = "local-lvm"
    type              = "4m"
    pre_enrolled_keys = true
  }

  # A TPM 2.0, as in the Wyse 5070: the install encrypts the disk and the
  # Seal opens it (ha-fleet/fleet docs/adr/0001-boot-chain-seal.md).
  tpm_state {
    datastore_id = "local-lvm"
    version      = "v2.0"
  }

  smbios {
    manufacturer = "Dell Inc."
    product      = "Wyse 5070 (simulated)"
    serial       = each.value.serial
  }

  cpu {
    cores = 4
    # host: the box runs Home Assistant OS as a nested KVM guest.
    type = "host"
  }

  memory {
    dedicated = 8192
  }

  operating_system {
    type = "l26"
  }

  agent {
    enabled = false
  }

  disk {
    interface    = "scsi0"
    datastore_id = "local-lvm"
    size         = 64
    discard      = "on"
    iothread     = true
  }

  boot_order = ["scsi0"]

  serial_device {
    device = "socket"
  }

  # The LAN port. e1000e, not virtio: the Secure Boot iPXE build carries
  # native drivers only (Realtek, as in the Wyse 5070, Intel and a few more),
  # with no virtio and no SNP fallback. QEMU's user-mode NAT, not vmbr0,
  # plays the client LAN: on vmbr0 the home DNS answers viktorbarzin.me with
  # the in-cluster ingress, whose return path skips the home router, so
  # connections from the box time out at random. Behind the NAT the box
  # reaches the services from the Proxmox host's own stack, and nothing on
  # the LAN reaches the box, as at a client site. ssh_port on the host's
  # loopback forwards to the box's SSH for debugging. The VM has no
  # network_device: Proxmox's own port would sit on vmbr0.

  kvm_arguments = join(" ", concat(
    ["-netdev user,id=fleetlan,hostfwd=tcp:127.0.0.1:${each.value.ssh_port}-:22",
      "-device e1000e,netdev=fleetlan,mac=${each.value.mac}",
      "-device qemu-xhci,id=fleetxhci",
      "-chardev ringbuf,id=rs485",
    "-device usb-serial,bus=fleetxhci.0,chardev=rs485"],
    each.value.usb_plugged ? [
      "-drive file=/var/lib/vz/template/iso/${local.usb_file},if=none,id=fleetusb,format=raw,readonly=on",
      "-device usb-storage,bus=fleetxhci.0,drive=fleetusb,removable=on,bootindex=0",
    ] : [],
  ))
}

output "boxes" {
  value = { for k, v in proxmox_virtual_environment_vm.box : k => { vm_id = v.vm_id, mac = local.boxes[k].mac } }
}
