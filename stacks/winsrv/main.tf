# Windows Server 2025 with RD Session Host, Proxmox VM 301 (Windows name
# WINSRV): the shared Windows machine at 192.168.1.230 since it took over
# from VM 300 on 2026-12-29 (docs/plans/2026-12-26-vm300-to-server-2025.md).
# It was installed from Microsoft's evaluation ISO, converted out of
# evaluation and KMS-activated (kms-activation.tf); the machine side of its
# apps and users is playbooks/vm300.yml.
#
# Windows installs itself from the ISO, the VM's one CD, and reads
# autounattend.xml from a read-only USB stick image that
# terraform_data.unattend_usb builds on the Proxmox host. The stick also holds
# the virtio-win guest tools (network driver, QEMU guest agent), which the
# first logon installs. The Administrator password is in Vault at
# secret/winsrv (administrator_password) and in Vaultwarden as "winsrv".
#
# The stack was stacks/windows-server-eval (state schema windows_server_eval)
# until 2026-12-29.

ephemeral "vault_kv_secret_v2" "admin" {
  mount = "secret"
  name  = "winsrv"
}

# The stacks/infra key: root on the Proxmox host from VLAN 20 and the devvm.
ephemeral "vault_kv_secret_v2" "infra" {
  mount = "secret"
  name  = "infra"
}

# root@pam's password, as stacks/ha-fleet-sim uses it: only root@pam may set
# a VM's QEMU args (kvm_arguments below), an API token may not.
ephemeral "vault_kv_secret_v2" "pve" {
  mount = "secret"
  name  = "ha-fleet-sim"
}

locals {
  vm_id    = 301
  pve_host = "192.168.1.127"
  # A FAT image of the answer-file stick, in the iso store under an .iso name.
  unattend = "winsrv-unattend.iso"
  # Bump to rebuild the unattend ISO after the password in Vault changes.
  # The state holds no hash of the password, so it cannot see the change.
  unattend_secrets_version = 1
}

provider "proxmoxbpg" {
  endpoint = "https://${local.pve_host}:8006/"
  username = "root@pam"
  password = ephemeral.vault_kv_secret_v2.pve.data["pve_root_password"]
  # PVE's self-signed certificate, as for the telmate provider in stacks/infra.
  insecure = true
}

# Microsoft's evaluation ISO: build 26100.1742, en-US, from the evaluation
# center's direct link (https://go.microsoft.com/fwlink/?linkid=2293312), no
# sign-up. It holds the Standard and Datacenter editions, Core and Desktop
# Experience; autounattend.xml picks Standard Desktop Experience.
resource "proxmox_download_file" "windows_iso" {
  provider           = proxmoxbpg
  node_name          = "pve"
  datastore_id       = "local"
  content_type       = "iso"
  file_name          = "windows-server-2025-eval-26100.1742-en-us.iso"
  url                = "https://software-static.download.prss.microsoft.com/dbazure/888969d5-f34g-4e03-ac9d-1f9786c66749/26100.1742.240906-0331.ge_release_svc_refresh_SERVER_EVAL_x64FRE_en-us.iso"
  checksum           = "d0ef4502e350e3c6c53c15b1b3020d38a5ded011bf04998e950720ac8579b23d"
  checksum_algorithm = "sha256"
  overwrite          = false
}

# Source of the guest tools copied onto the USB stick image.
resource "proxmox_download_file" "virtio_iso" {
  provider           = proxmoxbpg
  node_name          = "pve"
  datastore_id       = "local"
  content_type       = "iso"
  file_name          = "virtio-win-0.1.302.iso"
  url                = "https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/virtio-win-0.1.302.iso"
  checksum           = "303f7ae40dad495d6ae474fdc571df58958a4dbc5c37a522d80f9a203867949d"
  checksum_algorithm = "sha256"
  overwrite          = false
}

# The answer file holds the Administrator password, so it is built on the
# Proxmox host from an ephemeral read and never enters the state. The image is
# readable by root only, as the cloud-init snippets with passwords are.
resource "terraform_data" "unattend_usb" {
  triggers_replace = [
    filesha256("${path.module}/autounattend.xml.tftpl"),
    local.unattend,
    local.unattend_secrets_version,
    proxmox_download_file.virtio_iso.id,
  ]

  connection {
    type        = "ssh"
    user        = "root"
    host        = local.pve_host
    private_key = ephemeral.vault_kv_secret_v2.infra.data["ssh_private_key"]
  }

  provisioner "remote-exec" {
    inline = ["install -d -m 700 /root/winsrv-unattend"]
  }

  provisioner "file" {
    destination = "/root/winsrv-unattend/autounattend.xml"
    content = templatefile("${path.module}/autounattend.xml.tftpl", {
      administrator_password = ephemeral.vault_kv_secret_v2.admin.data["administrator_password"]
    })
  }

  provisioner "remote-exec" {
    inline = [
      "set -e",
      "umask 077",
      "w=/root/winsrv-unattend",
      "img=/var/lib/vz/template/iso/${local.unattend}",
      "isoinfo -R -x /virtio-win-guest-tools.exe -i /var/lib/vz/template/iso/${proxmox_download_file.virtio_iso.file_name} > $w/virtio-win-guest-tools.exe",
      "rm -f $img.new && truncate -s 64M $img.new && mkfs.vfat -n UNATTEND $img.new >/dev/null",
      "install -d -m 700 $w/mnt && mount -o loop $img.new $w/mnt",
      "cp $w/autounattend.xml $w/virtio-win-guest-tools.exe $w/mnt/ && umount $w/mnt",
      "mv $img.new $img && chmod 600 $img",
      "rm -rf $w",
    ]
  }
}

resource "proxmox_virtual_environment_vm" "winsrv" {
  provider    = proxmoxbpg
  depends_on  = [terraform_data.unattend_usb]
  name        = "winsrv"
  node_name   = "pve"
  vm_id       = local.vm_id
  description = "Windows Server 2025 with RD Session Host, the shared Windows machine that replaced VM 300 on 2026-12-29 (192.168.1.230). stacks/winsrv."
  tags        = ["windows", "terraform"]

  # The shared Windows machine since the switch from VM 300 (2026-12-29,
  # docs/plans/2026-12-26-vm300-to-server-2025.md), so it starts with the host.
  # Its boot order (`startup`) is owned by playbooks/reboot-boot-order.yml, as
  # VM 300's was: PVE requires Sys.Modify on / to set it.
  on_boot         = true
  started         = true
  stop_on_destroy = true

  # A shared machine with people signed in: the provider never restarts it.
  # A change that needs a restart (QEMU args, cores, CPU type) stays pending
  # in Proxmox and applies at the next stop and start from Proxmox (a host
  # restart, or qm reboot 301); a restart from inside Windows does not apply
  # it. A change that needs the VM off first fails the apply instead.
  reboot_after_update = false

  # SeaBIOS: on an empty disk the Windows CD boots with no "press any key"
  # prompt, which OVMF would show, so the install needs no console input.
  # Proxmox pins the machine version of Windows guests at create time, so a
  # QEMU upgrade does not change the hardware Windows sees.
  machine = "pc-q35-11.1"
  bios    = "seabios"

  # Sized to take over VM 300's work (docs/plans/2026-12-26-vm300-to-server-
  # 2025.md): several people's desktops and iVMS-4200 at once. 12 GB, the
  # same as VM 300: VM 300 peaked at 6.5 GB used with two desktops signed in
  # (windows_exporter, 2026-12-23 to 2026-12-29), and SQL Server does not move.
  # A change of cores waits for the next restart (reboot_after_update above).
  cpu {
    cores = 8
    type  = "host"
  }

  # floating = dedicated adds the balloon device without letting the host take
  # memory back. Proxmox starts it with free-page-reporting=on, so pages that
  # Windows frees go back to the host. Without the device the host held 14.9
  # GB of 16 while Windows committed 3.7 (2026-12-27), and Proxmox showed
  # no guest memory figures.
  memory {
    dedicated = 12288
    floating  = 12288
  }

  operating_system {
    type = "win11"
  }

  # The agent comes from the virtio-win guest tools at first logon, some
  # 20 to 30 minutes after the VM first starts; create waits for it.
  agent {
    enabled = true
    timeout = "45m"
  }

  # Thin on local-lvm; Windows uses about 15 GB of it after install. Disks
  # only grow: after a bigger size, extend C: inside Windows. A plain
  # SATA disk as on VM 300: Windows Setup has the driver built in. With
  # discard, SSD emulation and I/O caps, Setup wrote the partition table and
  # then sat at "Searching for disks" for good (also on virtio-scsi).
  disk {
    interface    = "sata3"
    datastore_id = "local-lvm"
    size         = 200
  }

  cdrom {
    interface = "sata0"
    file_id   = proxmox_download_file.windows_iso.id
  }

  # The answer-file stick on its own USB controller, as stacks/ha-fleet-sim
  # attaches its stick. Setup searches removable drives for autounattend.xml.
  # Setting QEMU args needs root@pam, hence the provider login. (Two extra
  # CDs on the SATA controller instead left Setup hung at "Searching for
  # disks", with diskpart hung too.)
  kvm_arguments = join(" ", [
    "-device qemu-xhci,id=unattendxhci",
    "-drive file=/var/lib/vz/template/iso/${local.unattend},if=none,id=unattendusb,format=raw,readonly=on",
    "-device usb-storage,bus=unattendxhci.0,drive=unattendusb,removable=on",
  ])

  boot_order = ["sata3", "sata0"]

  # VM 300's network card: the home LAN (vmbr0, untagged) with VM 300's MAC,
  # so the Sofia router's DHCP gives it 192.168.1.230 and every client, remote
  # desktop connection and scrape that pointed at VM 300 reaches this machine
  # unchanged. VM 300 is stopped with a new MAC and kept as the fallback.
  network_device {
    bridge      = "vmbr0"
    mac_address = "BC:24:11:4E:8F:97"
    model       = "virtio"
    firewall    = false
  }

  # Never destroyed by an apply. On 2026-12-29 a Woodpecker apply of a tree
  # whose resource address did not match the state destroyed and reinstalled
  # this VM, and every person's session, app and setting on it was lost.
  # destroy = false, not prevent_destroy: OpenTofu keeps it in the state
  # (skip_destroy), so a tree that names the VM at another address, or not at
  # all, plans "forget" instead of "destroy". prevent_destroy lives only in
  # the tree being applied and did not cover that case. It reaches the state
  # only through an apply, and the plan gate skips no-change applies, so adding
  # it needs one TG_PLAN_GATE=0 apply. A deliberate rebuild first sets
  # destroy = true and applies it, in its own reviewed commit.
  lifecycle {
    ignore_changes = [startup]
    destroy        = false
  }
}

output "vm_id" {
  value = proxmox_virtual_environment_vm.winsrv.vm_id
}

output "ipv4_addresses" {
  value = proxmox_virtual_environment_vm.winsrv.ipv4_addresses
}
