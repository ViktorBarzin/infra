# Runbook: Proxmox host (pve, 192.168.1.127)

Last updated: 2026-12-26

The Proxmox host is a baremetal hypervisor on the storage LAN
(192.168.1.0/24) with a single IP `192.168.1.127`. It hosts every
Kubernetes node VM and the NFS exports that back PVCs. It does **not**
receive DHCP — its network config is static in
`/etc/network/interfaces` (ifupdown). Because of that, DNS must be
configured manually and stays out of the scope of Kea/DHCP-DDNS.

## DNS configuration

The host uses a plain `/etc/resolv.conf` with one nameserver, the Sofia
Flint. No `systemd-resolved`, no `resolvconf`, no NetworkManager. Since
2026-12-15 `playbooks/pve-host.yml` (tag `dns`) writes the file, a regular file owned by root.

### Why plain `/etc/resolv.conf` and not systemd-resolved

1. Installing `systemd-resolved` on an active Proxmox node during
   business hours is the kind of change that risks breaking the NFS
   server or VM networking. PVE's Debian base does not ship
   `systemd-resolved` by default.
2. The ifupdown `/etc/network/interfaces` file does not manage
   `/etc/resolv.conf` here — ifupdown's resolvconf integration is
   only active if the `resolvconf` package is installed, which it is
   not (`dpkg -l resolvconf` returns `un`).
3. A plain file is the simplest mental model and avoids a second
   layer of "which tool is running now" confusion during an incident.

If you ever want to migrate to `systemd-resolved`, install the
package, enable the service, symlink `/etc/resolv.conf` to
`/run/systemd/resolve/stub-resolv.conf`, and drop the config in
`/etc/systemd/resolved.conf.d/10-internal-dns.conf` — but do this
during a maintenance window, not reactively.

### Current state

```
# /etc/resolv.conf
# Managed by playbooks/pve-host.yml (tag dns).
search viktorbarzin.lan
nameserver 192.168.1.1
options timeout:2 attempts:2
```

| Field | Value | Purpose |
|---|---|---|
| Nameserver | `192.168.1.1` | The Sofia Flint's dnsmasq, the household resolver: Technitium first, which answers `.viktorbarzin.lan`, Quad9 when Technitium does not answer (`docs/architecture/dns.md`, "LAN client"). Until 2026-12-15 the file listed OPNsense's former `192.168.1.2` and AdGuard's `94.140.14.14`, set by hand |
| `search` | `viktorbarzin.lan` | Unqualified names (`technitium`, `idrac`, etc.) resolve against the internal zone |
| `timeout:2 attempts:2` | — | Cap glibc resolver at 2s per server, 2 tries |

The fallback sits in the Flint, not in this file: with Technitium down,
public names still resolve through Quad9 and `.viktorbarzin.lan` names do
not.

### Verification commands

```sh
ssh root@192.168.1.127 '
  cat /etc/resolv.conf                           # should show nameserver 192.168.1.1
  dig +short idrac.viktorbarzin.lan              # expect an A record (192.168.1.4)
  dig +short github.com                          # expect an A record
'
```

## Rollback

A pre-change backup of `/etc/resolv.conf`, `/etc/network/interfaces`,
and `/etc/network/interfaces.d/` lives at
`/root/dns-backups/dns-config-backup-YYYYMMDD-HHMMSS.tar.gz` on the
host. To roll back:

```sh
ssh root@192.168.1.127 '
  # pick the backup you want (there may be multiple if this runbook has been applied more than once)
  BACKUP=$(ls -t /root/dns-backups/dns-config-backup-*.tar.gz | head -1)
  tar -xzf "$BACKUP" -C /
  cat /etc/resolv.conf
'
```

No service restart is needed — glibc re-reads `/etc/resolv.conf` per
lookup.

## Host configuration managed by Ansible

`playbooks/pve-host.yml` declares the host state that is not VM
lifecycle. A `--check` run against the live host should be a no-op, so
run it first:

```sh
ansible-playbook -i playbooks/inventory.ini playbooks/pve-host.yml --check --diff
ansible-playbook -i playbooks/inventory.ini playbooks/pve-host.yml
```

| Declared | Why |
|---|---|
| Per-VM disk I/O caps (`apply-mbps-caps` script, service and timer) | Keeps one VM's reads out of the queue that etcd's fsyncs wait in on sdc |
| cgroup io delegation and no swap for k8s-master (`pve-cgroup-io` script, service and timer) | Per-VM io.stat for attribution, and `memory.swap.max=0` on `200.scope` so etcd's VM is never swapped onto sdc |
| `vm.swappiness=10` (`/etc/sysctl.d/90-swappiness.conf`) | The swap LV is on sdc. At 60 it filled, and swap-in reads showed up in daytime etcd stalls (2026-11-05) |
| MGLRU off, `lru_gen/enabled` `0x0000` (`/etc/tmpfiles.d/90-mglru.conf`, tag `mglru`), since 2026-12-29 | Kernel 7.0.14-pve turns MGLRU on, and with it swappiness 10 did not protect guest memory: large one-pass NFS reads (the nightly rsync on 2026-12-12, Immich's Sunday 10:00 UTC checksum scan on 2026-12-20) filled the page cache and swapped guest RAM out about as fast as file pages were dropped, filling zram and spilling onto sdc. knfsd's cache is in the root cgroup, out of reach of unit memory caps. The classic LRU drops inactive file pages first. Check `cat /sys/kernel/mm/lru_gen/enabled` |
| zram swap, two 8 GiB zstd devices at priority 100 (`systemd-zram-generator`, `/etc/systemd/zram-generator.conf`, tag `zram`): zram0 added 2026-11-12, zram1 2026-12-10 | New swap-outs go to compressed RAM instead of the swap LV on sdc, where each swap-in was a ~15 ms seek that stalled a guest vCPU. zram1 was added when zram0 filled and the overflow wrote 2-2.6 GB a day to sdc again; at the measured 2.4:1 a full device costs ~3.4 GiB of RAM. The swap LV stays at priority -1 as overflow and is never swapoff'd, since that would re-read its contents from sdc at once. The playbook never recreates a zram device either, because a reset swaps its contents back into RAM; a size change to an existing device takes effect at the next boot. Check with `swapon --show` and `zramctl`. Overflow to the LV is what `ProxmoxHostSwapping` alerts on |
| THP defrag `never` and `khugepaged/defrag` 0 (`/etc/tmpfiles.d/90-thp-defrag.conf`, tag `thp`), added 2026-12-05, defrag `never` since 2026-12-06; THP `enabled` `never` since 2026-12-11 | THP compaction and KSM undid each other's work: 2.2M compaction stalls in 43 days, 83% failed, and about 10 GiB a day swapped to sdc. The first value, `defer+madvise`, still reclaimed inline for QEMU guest RAM, which is marked `MADV_HUGEPAGE`; swap-out rose to 10.6 GiB in the next 27 h. With `never` a page fault takes a huge page only from a free 2 MB block and never reclaims or compacts for one, and khugepaged no longer compacts. khugepaged still collapsed guest RAM into every free 2 MB block and KSM split it again (1.54M collapses, 1.26M splits in 49 days), so the host kept no free 2 MB block and swapped in bursts with 31 GiB free. KSM saves about 27 GiB, so THP is now off. Check `grep -E 'compact_stall|thp_collapse_alloc|pswpout' /proc/vmstat`. `ProxmoxHostSwapping` (warning) fires when swap writes to the swap LV on sdc pass 200 pages/s (800 KiB/s) for 10 minutes, so it pages only once zram is full or bypassed. `ProxmoxHostZramPageOut` (info) fires on any page-out over 200 pages/s, zram included, as the early sign of RAM pressure. Until 2026-12-18 the warning watched all page-out and paged for zram-only bursts that left memory PSI at 0 |
| `vm.watermark_boost_factor` 0 (`/etc/sysctl.d/90-watermark-boost.conf`, tag `thp`), added 2026-12-11 | At the default 15000, every fragmenting allocation made kswapd reclaim extra memory, so the host swapped with RAM free. node_exporter also exports buddyinfo and the reclaim, compaction and THP counters from `/proc/vmstat` (`node_vmstat_*`, `node_buddyinfo_blocks`) to show the next burst's cause |
| Weekly `fstrim.timer` on Sunday at 05:30 UTC, no random delay (`/etc/systemd/system/fstrim.timer.d/50-quiet-hour.conf`, tag `fstrim`), since 2026-12-28 | Debian's default, Monday 00:00 host time (EET) plus up to 100 minutes, fell on Sunday evening UTC, when the devvm is busy. A trim of `nfs-data` raises thin-pool metadata writes on sdc to 200-300/s and slows every VM's reads; after a host reboot it trims all free space, 484 GiB in 46 minutes on 2026-12-27. 05:30 UTC is after the nightly chain and in the quietest hours. Check with `systemctl list-timers fstrim.timer` |
| devvm CPU weight `cpuunits: 10` on VM 102 (`qm set 102 --cpuunits 10`, tag `cpu-priority`), since 2026-12-30; every other VM keeps the default 100 | The devvm's batch jobs (builds, a 24-worker Stockfish run) took up to 20 of the 44 host cores and the k8s nodes lost up to 13.6 cores to steal. `nice` inside the guest does not reach the host scheduler. Weight 10 lets the other VMs win a contended core; the devvm still uses every idle core, since it is a weight, not a cap. It barely lowers the k8s VMs' CPU wait during a devvm burst (9-23% of the time, against 5-10% with `cpulimit 16` and 2-5% with `cpulimit 10`, measured 2026-12-30); there is deliberately no cap, so the devvm keeps its full burst. Check `cat /sys/fs/cgroup/qemu.slice/102.scope/cpu.weight` (10) and `rate(node_cpu_seconds_total{mode="steal"})` on the k8s nodes |
| `ksmtuned` with `KSM_NPAGES_MAX=300` (`/etc/ksmtuned.conf`, tag `ksm`), added 2026-12-05 | The default 1250 kept KSM at its fastest scan rate all the time. Check `cat /sys/kernel/mm/ksm/pages_sharing` (6.97M pages, 26.6 GiB, before the change) |
| Routes to the networks behind OPNsense (`pve_behind_opnsense`: 10.0.0.0/16, 10.3.2.0/24 and the WireGuard site LANs) via `10.0.20.1` on the VLAN 20 leg `vmbr1.20` (10.0.20.3), as `post-up` lines in `/etc/network/interfaces` plus the live routes (tags `routes`, `vlan20`), since 2026-12-16 | OPNsense routes `192.168.1.127/32` back via `10.0.20.3`, so both directions take the same leg (ADR-0049). The host's own connections to the homelab leave from `10.0.20.3`. The old route `10.0.0.0/16 via 192.168.1.2` on `vmbr0` is removed. See `docs/architecture/networking.md`, "Proxmox host to the cluster" |
| journald on disk, at most 256M (`/etc/systemd/journald.conf.d/90-journald-persistent.conf`, tag `host-boot`), since 2026-12-26 | The journal of the boot that hung on 2026-12-26 was lost, because it lived in RAM (`Storage=volatile`, 2026-09-13 to 2026-12-26, to save sdc 4.5 GB/day). `journalctl -b -1` reads the previous boot. snoopy, 70% of the lines, moved out first (next row) |
| snoopy writes to `/run/snoopy/snoopy.log` (`/etc/snoopy.ini` from `scripts/pve-snoopy.ini`, `/etc/tmpfiles.d/snoopy.conf`, `snoopy-rotate.timer` every 5 min, tag `host-boot`), since 2026-12-26 | Keeps the command audit out of the on-disk journal. The file is in RAM, root only, at most 64M plus one rotated copy. promtail's `snoopy` job ships it to the same Loki stream, `{job="pve-journal", identifier="snoopy"}`, with the same redaction |
| `thin_check_options` with `--skip-mappings` (`/etc/lvm/lvmlocal.conf`, tag `host-boot`), and every installed kernel's initramfs rebuilt, since 2026-12-26 | At boot `thin_check` read the pve/data pool's 140.5M chunk mappings in about 179 s, inside a udev worker killed at 180 s. When the kill came first, `/srv/nfs` never mounted and the host stopped in emergency mode, the likely cause of the 5 h hang on 2026-12-26 (spec 008). The initramfs-tools lvm2 hook copies all of `/etc/lvm`. Check with `lvmconfig global/thin_check_options`; after a boot, `dmesg | grep "thin: Data device"` should show under 30 s |
| `udev.event_timeout=600` in `GRUB_CMDLINE_LINUX` (`/etc/default/grub`, tag `host-boot`), since 2026-12-26 | The second guard on the same race: udevd waits 600 s, not 180 s, before it kills a worker. `GRUB_CMDLINE_LINUX` reaches every entry, recovery modes included. Check `cat /proc/cmdline` after a boot |
| Autoactivation off on every PVC snapshot (tag `host-boot`), since 2026-12-26 | Every boot activated all of them, 213 on 2026-12-26. `lvm-pvc-snapshot` creates new ones with it off, and `lvm-pvc-snapshot restore` activates the snapshot it restores. Check `lvs -o lv_name,autoactivation` |
| `nofail,x-systemd.device-timeout=10min` on `/srv/nfs`, `/srv/nfs-ssd` and `/mnt/backup` (`/etc/fstab`, tag `host-boot`), since 2026-12-26 | A data volume that does not appear fails its own mount after 10 min, and the host still reaches ssh and Proxmox instead of emergency mode. The playbook edits fstab and reloads systemd; it never remounts, since a remount of `/srv/nfs` breaks every pod's NFS mounts. The units that use a mount carry `RequiresMountsFor` (below) |
| Root `/` mounted `errors=remount-ro,noatime,commit=60` (`/etc/fstab`, applied live with `mount -o remount`, tag `host-root`), Alloy's positions in RAM (`/run/alloy`, `scripts/alloy-host.service`), and `SyslogLevel=notice` plus `LogLevelMax=notice` on `pve-devvm-tf-acl`, `snoopy-rotate` and `csi-leak-reconcile`, since 2026-12-29 | pve/root sits on sdc with every VM, and its steady load is 6-7 writes/s, most of them ext4 journal commits. The default `commit=5` and promtail's positions fsync every 10 s forced a commit about every 5 s (82% of root's commits were "requested"); both now allow 60 s. The three units run every 1, 5 and 15 minutes, and PID 1's Starting and Finished lines for each run went to the journal on this disk; their own output and every failure still log. The playbook remounts whenever the live options lack these, so drift is corrected too. A crash loses up to 60 s of root metadata, and promtail may re-ship up to 60 s of lines. Check with `findmnt -no OPTIONS /`, `grep sync_period /etc/promtail/config.yml` and `systemctl show -p LogLevelMax pve-devvm-tf-acl.service`; `/proc/fs/jbd2/dm-*/info` gives the share of requested commits |
| `nfs-change-tracker.service` (`scripts/nfs-change-tracker.service`, tag `host-boot`), since 2026-12-26 | It needs its three mounts now that `nofail` stops `local-fs.target` waiting for them. Nothing deployed the repo copy before. The playbook does not restart it, since a restart re-walks both trees on sdc |
| Retired units removed (tag `retired-units`): `mdns-dns-bridge`, `devvm-home-backup`, `vzdump-vms` | mdns-dns-bridge was hand-installed and had not run since 2026-04-01; phpipam-import publishes LAN names to `viktorbarzin.lan` instead. The two backups were retired in 2026 and their copies deleted |
| `xfs_scrub_all.timer` and `xfs_scrub_all.service` masked | The host has no XFS filesystems, and the scrub deadlocks here on its own `lsblk` output, which kept systemd reporting "starting" from 2026-07-18 to 2026-09-24 |
| Fan actuator (`scripts/fan-control.sh` and its unit) | Replaces the old scp deploy. The script passes the Home Assistant token through a file descriptor, so it no longer appears in the host's command audit |
| Alloy config (`scripts/pve-alloy.alloy`, tag `alloy`) | Redacts secret-shaped values before the journal reaches Loki, batches pushes for 10 s, and keeps its read positions in RAM (row above) |
| LVM metadata archive kept 7 days (`/etc/lvm/lvmlocal.conf`) | The default 30 days held 9,810 files and 1.9 GB for the `pve` volume group |
| unattended-upgrades, Debian-Security origin only, no automatic reboot (tag `patching`) | Nothing installed updates on the host until 2026-10-19, when 29 security updates were waiting. Proxmox packages (kernel, QEMU, pve-manager) and Debian point releases are still upgraded by hand, because they need a reboot or a VM stop/start to take effect. Kernel autoremoval is off, after the first run removed the fallback kernel 6.14.11-3 |
| `host-patch-status` (script and a service that apt-daily, apt-daily-upgrade, pve-daily-update and boot each start; hourly timer until 2026-12-30) and the node_exporter textfile collector (tag `patching`) | Reports how many Proxmox packages are waiting and since when, and whether the running kernel is older than the newest installed one. `ProxmoxHostUpdatesWaiting` and `ProxmoxHostRebootWaiting` fire after 30 days, `ProxmoxHostPatchStatusStale` when the script stops running |
| `csi-leak-reconcile` (script, service, 15-minute timer, tag `csi-leak`) | Clears Proxmox CSI disk slots a timed-out detach left poisoned (see `docs/runbooks/proxmox-csi-wedged-attach.md`). Inspects only running VMs whose name starts with `k8s-`, because Proxmox CSI attaches volumes only to Kubernetes node VMs. Acts only on a slot that has a throttle object, no config entry and no attached device on two runs in a row, under the same per-VM lock `qm set` takes. Exports `pve_csi_leaked_slots`, `pve_csi_leak_cleaned_total` and `pve_csi_leak_reconcile_errors` through the textfile collector |
| `disk-smart-status` (script, service, hourly timer, tag `smart`) | Reads SMART data and the Seagate FARM log from every physical drive behind the PERC and exports `smart_*` metrics through the textfile collector. The "R730 Drives" alert group reads them. See "Drive health" below |
| `/srv/nfs/ha-london-backup` and `ha-london-backup-status` (script, service, hourly timer, tag `ha-london-backup`) | The directory ha-london's Supervisor network storage writes its backups to (export line in `scripts/pve-nfs-exports`, which needs the directory to exist). The script exports the newest archive's mtime, the archive count and their size through the textfile collector; `HomeAssistantLondonBackupStale` pages when the newest is over 8 days old. See `docs/architecture/london-site.md`, "Backups" |
| User `infra-map@pve` and its token `infra-map@pve!read` (tag `infra-map`) | Infra (`stacks/infra-map`) reads the guests, their NICs and the Bridges. Role PVEAuditor on `/vms`, `/nodes/pve` and `/sdn/zones/localnetwork` (the zone makes `/nodes/pve/network` list the host bridges) only, for the user and the privilege-separated token. The token secret goes to Vault `secret/infra-map` `pve_api_token` with `vault kv patch`, because that path also holds the app's sign-in keys. Rotate: `pveum user token remove infra-map@pve read`, then rerun with `--tags infra-map` |
| Shared image store for CRI-O workers (tag `image-store`): thin LV `pve/image-store` (300G) at `/srv/image-store`, `skopeo` with `/etc/image-store/{storage,registries}.conf`, the `args` of each VM in `image_store_vmids`: a read-only virtio-9p device on `/srv/image-store` with `multidevs=remap`; and LV `ssd/image-store-ssd` (32G) at `/srv/image-store-ssd` with `/usr/local/sbin/image-store-ssd`, `image-store-ssd-bind.service` and the 30-day SSD write budget `image_store_ssd_budget_gb` | One read-only copy of every image layer for all CRI-O workers, filled by `image-store-fill.service` (`scripts/image-store-fill`, with the read-only cluster login and ghcr.io pull token in `/etc/image-store/{kube,auth}.json`), which also picks the boot-critical images whose layers get SSD copies mounted over their HDD paths. 9p in passthrough mode, not Proxmox's virtiofs option: that starts virtiofsd without `CAP_SYS_ADMIN`, so the guest cannot see `trusted.overlay.opaque` and overlay trees come out wrong; and 9p needs no shared guest memory, which KSM cannot merge. See `docs/runbooks/flatcar-workers.md`, "CRI-O and the shared image store" |
| Monthly Proxmox upgrade (tag `pve-upgrade`, runs only when asked for) | `apt full-upgrade` with no reboot. See below |

The measurements and reasoning for each item sit next to its task in
the playbook.

The host-local bulk-copy units of the nightly chain (`nfs-mirror`,
`daily-backup`, `offsite-sync-backup` (a legacy name for the On-site copy job), `t3-state-pull`, under `scripts/`,
deployed by `.woodpecker/pve-scripts-sync.yml`, not this playbook) carry
`MemoryHigh=4G` since 2026-12-12. Without it their page cache pushed guest
RAM into swap: nfs-mirror's start on 2026-12-12 swapped 11.7 GiB out with
9-10 GiB free. The cap makes the kernel reclaim the unit's own cache inside
its cgroup first. Check with `systemctl show -p MemoryHigh,MemoryCurrent nfs-mirror`.
Since 2026-12-26 the same units, `nightly-chain` and
`router-config-backup` carry `RequiresMountsFor` for `/mnt/backup`, and
`nfs-mirror` and `offsite-sync-backup` for the `/srv/nfs` trees they copy
with `--delete`. With the mounts `nofail`, a missing volume fails the unit
instead of letting it write into, or mirror, an empty mount point
(`docs/architecture/backup-dr.md`, the 2026-12-26 note).

## Drive health

The PERC H730 presents virtual disks (sda to sdd), so each physical
drive is read with `smartctl -d megaraid,<bay> /dev/bus/0`. The bay
number is the megaraid number:

| Bay | Drive | Virtual disk |
|---|---|---|
| 0, 1 | Seagate Exos X24 ST12000NM007H 12 TB SAS | sdc, RAID1 (VG `pve`, `/srv/nfs`) |
| 2, 3 | Seagate ST1200MM0099 1.2 TB 10K SAS | sda, RAID1 (VG `backup`) |
| 4 | Samsung 850 EVO 1 TB SATA SSD | sdb, single-drive RAID-0 (VG `ssd`) |
| 5 | empty | |
| 6, 7 | Seagate ST600MM0069 600 GB 10K SAS | sdd, RAID1 (VG `sas`) |

`disk-smart-status` exports, per drive, with labels `bay`, `model` and
`serial`: `smart_healthy`, `smart_read_ok`, `smart_temperature_celsius`,
`smart_temperature_trip_celsius`, `smart_power_on_hours`,
`smart_grown_defects`, `smart_pending_defects` (Exos only),
`smart_uncorrected_errors_total{op}`, `smart_corrected_errors_total{op}`,
`smart_processed_bytes_total{op}`, `smart_logical_written_bytes_total`,
`smart_logical_read_bytes_total`, `smart_ata_attribute_raw{attribute}`,
`smart_ata_attribute_normalized{attribute}` and load/unload cycle
counts. `smart_collector_last_run_timestamp_seconds` and
`smart_collector_drives` describe the run itself.

Two workload counters disagree, and the logical one is the one to use.
The SCSI error counter log's "Gigabytes processed"
(`smart_processed_bytes_total`) on the Exos pair is 2.7 times the FARM
logical total for writes and 2.4 times for reads over the drives'
lifetime, and was 1.4 times the host's sdc writes over a 16-minute
window on 2026-11-09. The FARM log's logical sectors
(`smart_logical_*_bytes_total{source="farm"}`) follow the host-side
counters: 441 GB/day lifetime average against 477 GB/day host-side over
the last 7 days, and 5.5 GB per drive against 7.1 GB host-side in the
16-minute window. The drives seeing somewhat less than the host fits
the PERC's write-back cache absorbing rewrites. The two RAID1 mirrors
agree within 0.004%. A day of both series in Prometheus gives a tighter
comparison than these samples. On 2026-11-09
each Exos had 176 TB written and 82 TB read over 9,597 power-on hours,
about 236 TB a year against Seagate's 550 TB/year workload rating. Only
the Exos drives carry a FARM log; the SSD's figure comes from
`Total_LBAs_Written`, and the older SAS drives have only the processed
counter.

Alerts (group "R730 Drives", plus two in "Server Health"):

| Alert | Severity | Fires when |
|---|---|---|
| `DiskSmartHealthFailed` | critical | the drive's own SMART verdict is not OK for 10 minutes |
| `DiskUncorrectedErrors` | critical | an uncorrected read, write or verify error was logged in the last 24 hours |
| `DiskGrownDefectsIncreased` | critical | the grown defect list grew in the last 24 hours |
| `DiskSSDMediaErrors` | critical | an SSD reallocation, reserved-block, program/erase fail, uncorrectable or CRC counter rose in the last 24 hours |
| `DiskTemperatureCritical` | critical | a drive is at or above its own trip temperature (Exos 50 C, older SAS 60 C; the SSD reports none and uses 70 C) for 5 minutes |
| `DiskTemperatureHigh` | warning | within 5 C of that limit (SSD: 60 C) for 15 minutes |
| `DiskPendingDefects` | warning | sectors are waiting to be reassigned |
| `DiskSSDWearHigh` | warning | the SSD's `Wear_Leveling_Count` normalized value is below 20 |
| `DiskSmartUnreadable` | warning | smartctl cannot read a drive the controller still lists |
| `DiskSmartDriveMissing` | warning | fewer drives answer smartctl than the iDRAC reports |
| `DiskSmartCollectorStale` | warning | the collector has not run for 2 hours |
| `DiskSSDWearPace` | warning | at the SSD's 7-day write pace, its remaining rated writes (150 TB total) would run out within 10 years: about 29 GB/day on 2026-11-09 |
| `DiskSSDVolumeWrites` | warning | one volume on the SSD (VG `ssd`) writes over 20 GB/day (2 h rate) for 6 hours; names the LV |
| `DiskSSDWearLevelingPace` | warning | at the last 30 days' climb of `Wear_Leveling_Count`, the flash's cycle budget (raw / (1 - normalized/100), 1600 on 2026-12-29) would run out within 10 years |
| `DiskSSDWearMetricsMissing` | warning | a series the SSD wear rules read is gone for 2 hours, so they cannot fire |
| `DiskHDDWorkloadAboveRating` | warning | a hard-disk pair's 7-day load per drive (writes + reads/2) is above the 550 TB/yr workload rating |
| `DiskWorkloadJump` | warning | a hard-disk pair doing over 200 GB/day per drive ran 1.5x its previous 4-week average this week. Backtested over 90 days it would have fired once, for sdc on 2026-10-13..19 |
| `iDRACStorageUnhealthy` | critical | the iDRAC storage roll-up is not OK: a degraded virtual disk, the PERC or its battery |
| `iDRACBatteryUnhealthy` | critical | the iDRAC battery roll-up (PERC and CMOS) is not OK |

The collector runs hourly (Viktor, 2026-11-09; it ran every 5 minutes on
its first day). Its reads are SMART log pages the drive firmware answers
from memory, so they do not move the heads, but nothing here changes fast
enough to need more. A new error or defect therefore alerts within about
an hour, and a temperature rise within about an hour plus the alert's
`for`; `FanFailure` and `HighCPUTemperature` react faster to the
cooling faults that would cause it.

`DiskSSDWearPace`, `DiskHDDWorkloadAboveRating` and `DiskWorkloadJump` are the wear-pace alerts Viktor asked for on 2026-11-09:
they catch a workload, possibly one started by accident, that wears a
drive faster than intended. Hard disks have no write budget the way
flash does; their wear follows mechanical duty, which Seagate states as
a workload rating counting reads and writes. The 550 TB/yr figure for
both the Exos and the 10K drives comes from reseller listings of
Seagate's spec, not a Seagate datasheet. They read host-side disk
counters, so they have history from day one, and the SSD rule reads
the drive's own `Total_LBAs_Written`.

The SSD has three views of its wear, each on its own time scale:

- **Per volume, within about 8 hours**: `DiskSSDVolumeWrites` joins the
  host's `dm-N` write counters to their LV names
  (`node_disk_device_mapper_info`). Over the 30 days to 2026-12-29 HA
  Sofia (`vm-103-disk-0`) wrote a median 10.8 GB/day and never held 20
  for more than 2.5 hours, and the backtest fires only for the devvm disk
  that sat on the SSD on 2026-12-17..18 (up to 172 GB/day). A host boot
  or a VM build renumbers the `dm-N` devices, so a 2-hour window can
  charge one volume's writes to another; the 6-hour hold rides over it.
  Flatcar worker OS disks also have the finer `FlatcarWorkerSSDWrites`
  (`docs/runbooks/flatcar-workers.md`).
- **Whole drive, over a week**: `DiskSSDWearPace` against the 150 TB
  rating. A worker build writes about 15 GB, so a rollout of several
  workers fires it until those days leave the 7-day window.
- **The flash itself, over a month**: `DiskSSDWearLevelingPace` reads the
  drive's average erase count, which also counts write amplification.
  No TRIM reaches the SSD through the PERC, so amplification can grow as
  the drive fills with blocks it cannot know are free.

`DiskSSDWearMetricsMissing` and `FlatcarWorkerSSDWritesBlind` fire when
the series these rules read go missing, so a silent rule shows up as an
alert. A rule reaches a person only after they switch it on at
https://notify.viktorbarzin.me (`docs/runbooks/notify-pipe.md`).

Writes per SSD volume now:

```promql
sum by (lv_name) (rate(node_disk_written_bytes_total{job="proxmox-host",device=~"dm-.*"}[6h])
  * on(device, instance) group_left(lv_name) node_disk_device_mapper_info{job="proxmox-host",vg_name="ssd"}) * 86400
```

No SMART self-tests are scheduled. The drives run their own background
media scans, the PERC runs patrol reads, and a long test on an Exos
would read 12 TB from sdc, which is already 67-71% busy at p95. To read
one drive by hand:

```sh
ssh root@192.168.1.127 smartctl -a -d megaraid,0 /dev/bus/0          # health, errors, defects
ssh root@192.168.1.127 smartctl -l farm -d megaraid,0 /dev/bus/0     # Seagate FARM (Exos only)
```

## Storage forecast

`StorageForecastFull` (group "Storage forecast", warning) fires when a
least-squares line through the last 7 or 28 days says a target fills
within 30 days. The summary gives the target, the days left and the
window. It watches four targets:

| Target | Metric | What fills it |
|---|---|---|
| Thin pool `pve/data` (sdc, 10.54 TB) | `lvm_snapshot_thinpool_free_pct{vg="pve"}` | PVCs on the sdc classes, the VM disks, the thin LV `pve/nfs-data` under `/srv/nfs`, and 3 days of PVC snapshots |
| Thin pool `sas/data` (sdd, 537.6 GiB) | `lvm_snapshot_thinpool_free_pct{vg="sas"}` | PVCs on the `proxmox-lvm*-sas` classes and their snapshots |
| `/srv/nfs` (LV `pve/nfs-data`) | `node_filesystem_avail_bytes{mountpoint="/srv/nfs"}` | NFS volumes, the database dumps and the ClickHouse backups |
| `/mnt/backup` (sda, VG `backup`) | `node_filesystem_avail_bytes{mountpoint="/mnt/backup"}` | nfs-mirror, daily-backup and t3-state-pull |

The thin-pool gauge is free percent (100 minus `lvs` `data_percent`).
`lvm-pvc-snapshot` pushes it once a day at the end of its nightly-chain
step, after it prunes old snapshots. An `lvs` run before the prune can
read about 3 points fuller on `sas`, so compare with the journal line
(`journalctl -u lvm-pvc-snapshot`), not with an `lvs` taken later. Since
2026-12-28 the run prunes first, so the journal's `Thin pool free space`
line is after the prune as well.

1. Read both trends in GB a day (or points a day for a pool):

   ```sh
   homelab metrics query 'deriv(node_filesystem_avail_bytes{job="proxmox-host",mountpoint=~"/srv/nfs|/mnt/backup"}[7d]) * 86400 / 1e9'
   homelab metrics query 'deriv(lvm_snapshot_thinpool_free_pct{job="lvm-pvc-snapshot"}[7d]) * 86400'
   ```

   Repeat with `[28d]`. The 28-day instance fires only while the 7-day
   slope is also falling, so a fill that has stopped (a library that grew
   to its cap, a one-off backup) drops out once a week of flat data is in
   the window, instead of after 4 weeks. Both instances also stop firing
   when free space now is more than 5 points of the target's size above
   the line's value now: bulk-freed space (a prune, discard reaching a
   pool) breaks the trend, and the line would otherwise keep reporting
   the old fill for the whole window. Check it with
   `lvm_snapshot_thinpool_free_pct - predict_linear(lvm_snapshot_thinpool_free_pct[7d], 0)`.
2. Find what grew. Prefer an app's own size metric (for example
   `tv_recorder_stored_bytes`, `backup_output_bytes`). For a thin pool,
   `lvs -o lv_name,lv_size,data_percent <vg>` on the host. For a
   filesystem, size one top-level directory at a time with `timeout`; a
   `du` of a whole share on the HDDs takes many minutes and loads sdc for
   every VM.
3. Free space first: data that no job expires (a retired app, a hand-made
   copy), then a retention that kept too much. For `/mnt/backup` see
   "Backup Disk Full" in `docs/architecture/backup-dr.md`.
4. Grow only after that. `/srv/nfs` grows with
   `docs/runbooks/grow-pve-nfs-lv.md`, which takes the space from
   `pve/data`, so check that pool's trend too. `sas/data` is for small,
   hot volumes; move a bulk volume off it instead of growing it.

### Filling within hours: `ThinPoolFillingFast`

`ThinPoolFillingFast` (same group, critical) covers what the daily gauge
cannot: a thin pool that fills overnight. It reads the Proxmox exporter's
`pve_disk_usage_bytes` and `pve_disk_size_bytes` for `storage/pve/sas-lvm`
(`sas/data`) and `storage/pve/local-lvm` (`pve/data`), scraped every
5 minutes, and fires when the last hour's slope fills the pool within
24 hours and that lasts 2 hours. The value is hours until full. A single
bulk write, such as a VM disk move, leaves the 1-hour window before the
2 hours pass, so the alert means a writer that keeps going.

1. Find the LV that grows. On the host, `lvs -o lv_name,lv_size,data_percent,lv_time --sort -lv_time <vg>`
   lists the newest LVs first. Or rank the writers over the last 15 minutes:

   ```sh
   homelab metrics query 'topk(8, increase(node_disk_written_bytes_total{job="proxmox-host"}[15m]) * on(device) group_left(lv_name, vg_name) node_disk_device_mapper_info{job="proxmox-host"})'
   ```

2. Many new `vm-9999-pvc-*` LVs and Released PVs (`kubectl get pv | grep Released`)
   mean a short-lived claim on a Retain class; every `proxmox-lvm*` class is
   Retain. On 2026-12-27 the Woodpecker builder's pipeline volumes did this,
   one 0.9 GB volume per pipeline. Stop the writer first. A Released PV is
   removed with its LV by setting `persistentVolumeReclaimPolicy` to `Delete`
   once nothing needs its data.

## Monthly Proxmox updates

Debian security updates install themselves every day. Proxmox packages
(pve-manager, QEMU, kernels, firmware) need `apt full-upgrade`, so they
are installed in a supervised run about once a month (Viktor, 2026-10-21).
`ProxmoxHostUpdatesWaiting` is the reminder: it fires when the host has
not been fully up to date for 30 days.

```sh
ansible-playbook -i playbooks/inventory.ini playbooks/pve-host.yml --tags pve-upgrade
```

The task upgrades everything and does not reboot. Running VMs keep the
QEMU binary they started with until they are stopped and started; the
`pveproxy`, `pvedaemon` and `pvestatd` services restart on their own, so
the web UI and API drop for a few seconds. Afterwards check
`pveversion`, `qm list` (every VM still `running`) and
`host_apt_upgrades_pending{job="proxmox-host"}` back at 0.

A new kernel takes effect only at a reboot, which stops every VM, so it
is scheduled with Viktor. `ProxmoxHostRebootWaiting` fires when a newer
kernel has been installed for 30 days. `host_reboot_required` carries the
`running` and `newest` kernel versions as labels. The host boots the
newest installed kernel because none is pinned (`proxmox-boot-tool
kernel list`); kernel autoremoval is off, so the previous kernels stay
in the boot menu as a fallback.

### Rebooting the host

A host reboot stops every VM at once, so it is the most expensive event
this cluster has: the unplanned one on 2026-10-23 cost about 4,230
workload-minutes after the nodes were already Ready, on top of the time
everything was off.

1. **Check the network first.** On 2026-10-23 the host was reset to fix an
   uplink outage that was the AX6000 router (memories #16268, #16378). The
   reset fixed nothing; the router reboot did. If the symptom is
   connectivity, look at the `wan-gateway-icmp` and `internet-egress-icmp`
   probes and the router before touching the host.
2. **For the restart itself**, follow `docs/runbooks/proxmox-host-restart.md`:
   pre-flight, the iDRAC shutdown and power-on, and the done checks. The
   boot watchdog on rpi-sofia watches every boot, planned or not, with nothing to
   arm: one #alerts thread per boot, and one heal per problem while the
   boot window is open (spec 008; that runbook's "The power watchdog").
   Pods stay on their
   nodes because the NotReady toleration is 1800 s (commit 863d23065), so
   they find their images and volumes where they left them; recovery that
   runs past 30 minutes moves pods and needs image pulls, which need
   internet.

## Related docs

- `docs/runbooks/proxmox-host-restart.md` — planned restart of this host,
  and the boot watchdog that watches every boot.
- `docs/architecture/dns.md` — where each resolver IP lives and which
  subnet it serves.
- `docs/runbooks/nfs-prerequisites.md` — other operations on this
  host; read before adding new NFS exports.
