# Proxmox Inventory & Infrastructure

> Static reference for VMs, hardware, and network topology.

## Proxmox Host Hardware
- **Model**: Dell R730
- **CPU**: Intel Xeon E5-2699 v4 @ 2.20GHz (22 cores / 44 threads, single socket, CPU2 unpopulated)
- **RAM**: 272 GB DDR4-2400 ECC RDIMM (10 DIMMs, see Memory Layout below)
- **GPU**: NVIDIA Tesla T4 (PCIe passthrough to k8s-node1)
- **iDRAC**: 192.168.1.4 (user `root`, password in Vault `secret/viktor#monitoring_idrac_password`)
- **Disks** (PERC H730 Mini; device, size, VG): `sda` 1.1TB RAID1 SAS, VG `backup`; `sdb` 931GB Samsung SSD, VG `ssd`; `sdc` 10.7TB RAID1 HDD, VG `pve` (every VM disk except OPNsense's, etcd, `nfs-data`, the `proxmox-lvm` PVCs); `sdd` 558GB RAID1 SAS, VG `sas` (the `proxmox-lvm-encrypted-sas` PVCs: Postgres, ClickHouse, Garage, MySQL, Redis, Woodpecker CI volumes; and OPNsense VM 100's disk since 2026-12-27)
- **NFS server**: Proxmox host serves NFS directly. HDD NFS: `/srv/nfs` on ext4 LV `pve/nfs-data` (4 TiB LV, 4.0T filesystem = 4.33 TB). SSD NFS: `/srv/nfs-ssd` on ext4 LV `ssd/nfs-ssd-data` (200 GiB). Read live sizes with `lvs pve/nfs-data ssd/nfs-ssd-data` and `df -h /srv/nfs /srv/nfs-ssd` on the host. Exports use `async` mode (safe with UPS + databases on block storage). TrueNAS (10.0.10.15) decommissioned.
- **Proxmox access**: `ssh root@192.168.1.127`

## Memory Layout (updated 2026-04-01)

### Physical DIMM Slot Map

```
╔══════════════════════════════════════════════════════════════════════════════╗
║                          CPU1 DIMM SLOTS                                    ║
║                                                                              ║
║  ┌─── WHITE (1st per channel) ───┐                                          ║
║  │                                │                                          ║
║  │  ┌──────┐ ┌──────┐ ┌──────┐ ┌──────┐                                    ║
║  │  │  A1  │ │  A2  │ │  A3  │ │  A4  │                                    ║
║  │  │ 32G  │ │ 32G  │ │ 32G  │ │ 32G  │  Samsung M393A4K40BB1-CRC (2R)    ║
║  │  │██████│ │██████│ │██████│ │██████│                                    ║
║  │  └──────┘ └──────┘ └──────┘ └──────┘                                    ║
║  │   Ch 0     Ch 1     Ch 2     Ch 3                                        ║
║  └────────────────────────────────┘                                          ║
║                                                                              ║
║  ┌─── BLACK (2nd per channel) ───┐                                          ║
║  │                                │                                          ║
║  │  ┌──────┐ ┌──────┐ ┌──────┐ ┌──────┐                                    ║
║  │  │  A5  │ │  A6  │ │  A7  │ │  A8  │                                    ║
║  │  │ 32G  │ │ 32G  │ │ 32G  │ │ 32G  │  Samsung M393A4K40CB1-CRC (2R)    ║
║  │  │▓▓▓▓▓▓│ │▓▓▓▓▓▓│ │▓▓▓▓▓▓│ │▓▓▓▓▓▓│                                    ║
║  │  └──────┘ └──────┘ └──────┘ └──────┘                                    ║
║  │   Ch 0     Ch 1     Ch 2     Ch 3                                        ║
║  └────────────────────────────────┘                                          ║
║                                                                              ║
║  ┌─── GREEN (3rd per channel) ───┐                                          ║
║  │                                │                                          ║
║  │  ┌──────┐ ┌──────┐ ┌──────┐ ┌──────┐                                    ║
║  │  │  A9  │ │  A10 │ │  A11 │ │  A12 │                                    ║
║  │  │      │ │      │ │  8G  │ │  8G  │  SK Hynix HMA81GR7AFR8N-UH (1R)   ║
║  │  │ empty│ │ empty│ │░░░░░░│ │░░░░░░│                                    ║
║  │  └──────┘ └──────┘ └──────┘ └──────┘                                    ║
║  │   Ch 0     Ch 1     Ch 2     Ch 3                                        ║
║  └────────────────────────────────┘                                          ║
║                                                                              ║
║  B1-B12: All empty (requires CPU2)                                           ║
║                                                                              ║
║  Legend:  ██ = Samsung BB1 32G    ▓▓ = Samsung CB1 32G    ░░ = Hynix 8G     ║
╚══════════════════════════════════════════════════════════════════════════════╝
```

### Channel Summary

```
Channel 0:  A1 [32G] ──── A5 [32G]  ──── A9 [    ]     = 64 GB  ✓ matched
Channel 1:  A2 [32G] ──── A6 [32G]  ──── A10[    ]     = 64 GB  ✓ matched
Channel 2:  A3 [32G] ──── A7 [32G]  ──── A11[ 8G ]     = 72 GB  ~ +8G bonus
Channel 3:  A4 [32G] ──── A8 [32G]  ──── A12[ 8G ]     = 72 GB  ~ +8G bonus
            ─────────      ─────────      ──────────
             WHITE          BLACK          GREEN          TOTAL: 272 GB
```

### DIMM Details

- **A1-A4**: Samsung M393A4K40BB1-CRC 32GB DDR4-2400 ECC RDIMM (2-rank, original)
- **A5-A8**: Samsung M393A4K40CB1-CRC 32GB DDR4-2400 ECC RDIMM (2-rank, added 2026-04-01)
- **A11-A12**: SK Hynix HMA81GR7AFR8N-UH 8GB DDR4-2400 ECC RDIMM (1-rank, relocated from A5/A6)
- **A9-A10, B1-B12**: Empty (B-side requires CPU2)
- **Speed**: 2400 MHz (BIOS override — 3 DPC defaults to 1866 MHz, forced to 2400 via System BIOS > Memory Settings > Memory Frequency)

## Network Topology
```
10.0.10.0/24 - Management: Wizard (10.0.10.10)
10.0.20.0/24 - Kubernetes: OPNsense GW (10.0.20.1), Registry (10.0.20.10),
               k8s-master (10.0.20.100), DNS (10.0.20.101), MetalLB (10.0.20.102-200)
192.168.1.0/24 - Physical: Proxmox (192.168.1.127; also 10.0.20.3 on VLAN 20, the NFS leg)
172.31.255.0/30 - Transit on the home LAN segment: Flint 172.31.255.1, OPNsense WAN 172.31.255.2 (ADR-0049)
```

## Network Bridges
- **vmbr0**: Physical bridge on `eno1`, IP `192.168.1.127/24` — physical/home network
- **vmbr1**: Internal-only bridge, VLAN-aware — VLAN 10 (management) and VLAN 20 (kubernetes)
- **vmbr1.20**: the host's own VLAN 20 leg, `10.0.20.3/24`, IPv6 off, no gateway (since 2026-12-15, `playbooks/pve-host.yml` tag `vlan20`). Every VLAN 20 host routes `192.168.1.127/32` via it (Kea option 121 for DHCP hosts, `playbooks/vlan20-nfs-route.yml` for the registry, the Flatcar workers' own networkd unit for node2 to node5), so NFS does not cross OPNsense. Since 2026-12-16 (ADR-0049) the host routes 10.0.0.0/16, 10.3.2.0/24 and the WireGuard site LANs via `10.0.20.1` on this leg (tags `routes`, `vlan20`), and OPNsense routes `192.168.1.127/32` back via `10.0.20.3`

## VM Inventory

| VMID | Name | Status | CPUs | RAM | Network | Disk | Notes |
|------|------|--------|------|-----|---------|------|-------|
| 100 | opnsense | running | 8 | 8GB | vmbr0, vmbr1:vlan10, vmbr1:vlan20, vmbr0:vlan30 | 32G | Gateway/firewall (replaced pfsense); WAN 172.31.255.2/30 on vmbr0. Disk on `sas-lvm` since 2026-12-27 (`stacks/opnsense`), so its boot does not wait on `sdc` |
| 102 | devvm | running | 32 | 40GB | vmbr1:vlan10 | 328G | Development VM + t3code Workstation host. Sizes re-read from `qm config 102` on 2026-11-11; memory 32 -> 40 GB from the restart at 04:00 on 2026-12-31 (`qm set 102 --memory 40960`; no memory hotplug, so a new size needs a stop and start), which keeps the host's lowest available memory near 13 GiB; disk grown 228G -> 328G live on 2026-12-05 (`qm resize 102 scsi0 +100G`, then in the guest `growpart /dev/sda 3`, `pvresize /dev/sda3`, `lvextend -r -l +100%FREE ubuntu-vg/ubuntu-lv`, no reboot); the same shape is the default of `modules/proxmox-devvm`, which builds drill copies (`docs/runbooks/devvm-drill.md`). 14G swap in one /swapfile (merged 2026-06-12), zswap on, swappiness=100 since 2026-12-29 (10 before), 8G swap per user. CPU weight `cpuunits: 10` (every other VM 100) since 2026-12-30, set by `playbooks/pve-host.yml` tag `cpu-priority`, so its batch jobs yield the host CPU to the k8s VMs. Capacity budget: ~4-5G RAM/active user, max ~3-4 concurrent active Claude sessions. NOT Terraform-managed. Disk controller: `virtio-scsi-single` + `scsi0 iothread=1,aio=threads` staged 2026-06-11 after the QEMU I/O stall (was `scsihw: lsi`, the only VM on the legacy path — see `docs/post-mortems/2026-06-11-devvm-qemu-io-stall.md`); applies at next cold stop→start. Since 2026-12-17 a second disk: `scsi2` 40G on `local-lvm` (serial `devvm-t3data`), T3's databases; `docs/runbooks/devvm-t3-data.md`. The SSD read cache disk `scsi1` was removed on 2026-12-21. |
| 103 | home-assistant | running | 8 | 8GB | vmbr0 | 64G | HA Sofia, disk `ssd:vm-103-disk-0` (Samsung 850 EVO, no RAID) since 2026-11-11, net0(vlan10) disabled, SSH: vbarzin@192.168.1.8 |
| 105 | pbs | stopped | 16 | 8GB | vmbr1:vlan10 | 32G | Proxmox Backup (unused) |
| 200 | k8s-master | running | 8 | 16GB | vmbr1:vlan20 | 64G | Control plane (10.0.20.100). **Right-sized 32->16GB 2026-09-15** and NOT Terraform-managed, so a rebuild must set it again: the guest's working set is 7.2GB (kube-apiserver 4.3GB of it, driven by 10,968 etcd objects and 1,442 open watches), and `balloon: 0` means the host never gets freed pages back, so the 32GB allocation pinned ~12GB of host RAM the guest had already released. The resize took host page cache from 9.1GiB to 25.5GiB. Do NOT move this VM's disk to the `ssd` VG: sdb is a single unmirrored 850 EVO while sdc is RAID1, and etcd here is a single-member static pod. |
| 201 | k8s-node1 | running | 16 | 40GB | vmbr1:vlan20 | 30G (ssd) + 256G | GPU node, Tesla T4 (10.0.20.101). Flatcar worker since 2027-01-02, `stacks/k8s-flatcar-workers` (Beta 4890.1.0 with the NVIDIA 580 extension, `docs/runbooks/flatcar-workers.md`, "The GPU node"); the PCI device is set by `playbooks/pve-host.yml --tags worker-gpu`. The Ubuntu VM it replaced kept its VMID, addresses and MAC |
| 202 | k8s-node2 | running | 8 | 32GB | vmbr1:vlan20 | 30G (ssd) + 256G | Flatcar worker (10.0.20.102) since 2026-12-28, `stacks/k8s-flatcar-workers`; the Ubuntu VM it replaced kept its VMID, addresses and MAC |
| 203 | k8s-node3 | running | 8 | 32GB | vmbr1:vlan20 | 30G (ssd) + 256G | Flatcar worker (10.0.20.103) since 2026-12-28, `stacks/k8s-flatcar-workers`; the Ubuntu VM it replaced kept its VMID, addresses and MAC |
| 204 | k8s-node4 | running | 8 | 32GB | vmbr1:vlan20 | 30G (ssd) + 256G | Flatcar worker (10.0.20.104) since 2026-12-28, `stacks/k8s-flatcar-workers`; the Ubuntu VM it replaced kept its VMID, addresses and MAC |
| 205 | k8s-node5 | running | 8 | 32GB | vmbr1:vlan20 | 30G (ssd) + 256G | Flatcar worker (10.0.20.105) since 2026-12-28, `stacks/k8s-flatcar-workers`; the Ubuntu VM it replaced kept its VMID, addresses and MAC |
| 220 | docker-registry | running | 4 | 4GB | vmbr1:vlan20 | 150G | MAC DE:AD:BE:EF:22:22 (10.0.20.10) |
| 300 | Windows10 | stopped since 2026-12-29, `onboot=0`, NIC with a new MAC and `link_down=1`: the fallback for VM 301 (plan `docs/plans/2026-12-26-vm300-to-server-2025.md`, Rollback) | 16 | 12GB | vmbr0 | 160G | Until 2026-12-29 the shared Win10 Pro VM (192.168.1.230): Emo's apps, the Viber relay, and the Windows T3 linked environments (ADR-0054, `docs/architecture/t3-windows.md`). Not Terraform-managed. Disk grown 100G->160G online and C: extended, RAM 8->12 GB, both 2026-12-22 (memory hotplug is off, so a RAM change needs a Proxmox stop/start). Restart steps: `scripts/windows-t3-deploy.py before-restart` / `after-restart`. Since 2026-12-23 an Ansible host (ADR-0056): `playbooks/vm300.yml` over OpenSSH from the devvm, nightly restic backup to `vm300-rest-server` on this host (`docs/runbooks/vm300-restore.md`), windows_exporter on :9182, alerts group "VM 300". |
| 301 | winsrv | running, `onboot=1`, VM 300's boot slot (order 30) | 8 | 12GB | vmbr0 | 200G | The shared Windows machine since 2026-12-29, Windows name `WINSRV` (renamed from `WINSRV-EVAL` and Proxmox `windows-server-eval` the same evening; stack `stacks/winsrv`, which was `stacks/windows-server-eval`): it took VM 300's MAC `BC:24:11:4E:8F:97`, so it is 192.168.1.230, with VM 300's SSH host keys; inventory group `vm300`, switches in `playbooks/group_vars/vm300.yml`. Users wizard, Emo and Valia sign in over RDP as before (wizard's and Emo's passwords unchanged; Valia's is new, Vault `secret/vm300-windows-valia`). Windows Server 2025 Datacenter (Desktop Experience, build 26100.1742). Rolled back to the `pre-kms` snapshot and rebuilt on 2026-12-27, after an update cut off at shutdown left it unbootable; the rebuilt box came back from the KMS step as ServerDatacenter, not Standard. The broken disk is kept on pve as LV `pve/vm301-broken-copy-20261227`. Destroyed and reinstalled on 2026-12-29 at 19:32 UTC by a CI apply of a tree that named the VM at an older resource address than the state, and rebuilt the same night (apps, data from restic, Viber moved again from VM 300, `docs/runbooks/vm300-restore.md`); since then `lifecycle { destroy = false }` in `stacks/winsrv/main.tf`, kept in the state, makes any apply forget the VM instead of destroying it. Installed from Standard **evaluation** media, then converted out of evaluation and KMS-activated on 2026-12-26 (`kms-activation.tf`): DISM /Set-Edition dropped the eval timebomb and the box came back as full ServerStandard, which then installed the Standard GVLK and activated against the homelab KMS `vlmcs.viktorbarzin.me:1688` (VOLUME_KMSCLIENT, Licensed, renewing 180-day cycle), same posture as VM 300. RDP with NLA, RD Session Host and RD Licensing with management tools. The RDS grace period is separate from OS activation. RDS runs in Per-User mode: the license server is activated (under a placeholder identity, no personal data) and the Session Host points at itself, so sessions keep working past the 120-day grace with zero CAL packs, because Microsoft does not enforce Per-User CALs on a workgroup server. Unlicensed-but-working, same posture as the vlmcsd KMS; not purchased CALs. Config in `stacks/winsrv/rds-licensing.tf`. As a fallback, the scheduled task "Reset RDS grace period" runs every day at 04:00 Sofia time and, when fewer than 14 days are left, deletes the `L$RTMTIMEBOMB` value and restarts the VM, about once every 3.5 months (`rds-grace-reset.tf`, log `C:\ProgramData\rds-grace\reset.log`); alerts `RDSGraceResetFailed` and `RDSGraceResetStale` (group `VM 301`) watch it. Terraform: `stacks/winsrv` (bpg, unattended install from Microsoft's ISO plus an answer-file USB image built on this host). SATA disk on `local-lvm` (discard, SSD emulation and I/O caps hung Setup at "Searching for disks"); Boot order owned by `playbooks/reboot-boot-order.yml`. Administrator password: Vault `secret/winsrv`, Vaultwarden `winsrv`. Took over from VM 300 (`docs/plans/2026-12-26-vm300-to-server-2025.md`): grown 4->8 vCPU, 8->16 GB, 64->200 GB on 2026-12-26, then 16->12 GB on 2026-12-29 (VM 300's size; VM 300 peaked at 6.5 GB used) with C: over the whole disk (WinRE moved onto C:, the recovery partition removed). An Ansible host: `scripts/vm300-bootstrap.py --vmid 301` gave it OpenSSH and `wizard`; `playbooks/vm300.yml` adds the accounts wizard, Emo and Valia (all Administrators, as on VM 300), settings, installs, the nightly restic backup, windows_exporter, T3, Windows-MCP and the Viber relays (KMS is Terraform's); Office LTSC 2024 and Project 2024 are installed there without activation (Viktor activates them). No SQL Server or TRZ Pro: they do not move to VM 301. Balloon device present with no reclaim (`floating = dedicated`), so Proxmox runs it with free-page-reporting and shows guest memory figures. |
| ~~9000~~ | ~~truenas~~ | **stopped/decommissioned** | — | — | — | — | NFS migrated to Proxmox host (192.168.1.127) at `/srv/nfs` and `/srv/nfs-ssd` |

**Total VM RAM allocated**: ~254 GB nominal across running VMs vs 272 GB physical (was ~270 GB until k8s-master went 32->16 GB on 2026-09-15) — within physical since node6's 2026-07-18 removal freed 32 GB (previously ~288 GB / overcommitted; ballooning still enabled on K8s workers, see memory id=535/2543). K8s rows live-verified via `kubectl get nodes` capacity 2026-06-11 (master 16G since the 2026-09-15 right-size, node1 40G, node2-5 32G; the old 16/32/24GB figures predated the 2026-04-02 resize). Cluster is 6 nodes: k8s-master + k8s-node1-5; VMID 206 is free since the Flatcar pilot k8s-node6 was removed 2026-12-28.

## VM Templates
| VMID | Name | Purpose |
|------|------|---------|
| 1000 | ubuntu-2404-cloudinit-non-k8s-template | Base for non-K8s VMs |
| 1001 | docker-registry-template | Docker registry VM |
| 2000 | ubuntu-2404-cloudinit-k8s-template | Base for K8s nodes |

## PVE Host Systemd Services (Custom)

| Unit | Type | Schedule | Purpose |
|------|------|----------|---------|
| `lvm-pvc-snapshot.timer` | Timer | Daily 03:00 | LVM thin snapshots of all PVCs (7-day retention) |
| `daily-backup.timer` | Timer | Daily 05:00 | PVC file backup, auto SQLite backup, pfSense, PVE config |
| `offsite-sync-backup.timer` | Timer | Daily 06:00 | Two-step rsync to Synology (sda + NFS via inotify), the On-site copy; the unit name is a legacy one |
| `nfs-change-tracker.service` | Service | Continuous | inotifywait on `/srv/nfs` + `/srv/nfs-ssd`, logs to `/mnt/backup/.nfs-changes.log`; `nfs-changes-take` hands it to nfs-mirror and offsite-sync |

## GPU Node (currently k8s-node1)
- **VMID**: 201, **PCIe**: `0000:06:00.0` (NVIDIA Tesla T4), passed through by `playbooks/pve-host.yml` tag `worker-gpu` (`worker_hostpci`); only root@pam may set a raw PCI device, so the Terraform worker token cannot
- **Driver**: Flatcar's `nvidia-drivers-580-open` extension on the host (`stacks/k8s-flatcar-workers`); the GPU Operator runs with `driver.enabled=false`
- **Taint**: none since 2026-12-10 (`null_resource.gpu_node_config` removes `nvidia.com/gpu` taints; GPU pods rely on priority preemption)
- **Label**: `nvidia.com/gpu.present=true` (auto-applied by gpu-feature-discovery; also `feature.node.kubernetes.io/pci-10de.present=true` from NFD)
- GPU workloads need: `node_selector = { "nvidia.com/gpu.present" : "true" }` + nvidia toleration
- Taint applied via `null_resource.gpu_node_config` in `stacks/nvidia/modules/nvidia/main.tf`; node discovery keyed on the NFD `pci-10de.present` label so the taint follows the card to whichever host is carrying it
