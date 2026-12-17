# devvm read cache and T3 data volume

The devvm root LV is cached on the R730's Samsung 850 EVO in **writethrough** mode. Reads of hot blocks come from the SSD (about 0.2 ms) instead of the shared RAID1 HDD (13 ms median, 172 ms p99 in the week before). Every write still goes to the HDD, so the SSD holds only copies. T3's database lives on a separate HDD volume outside the cache.

| Piece | Where |
|---|---|
| Cache disk | VM 102 `scsi1`, storage `ssd`, serial `devvm-cache` (guest `/dev/disk/by-id/scsi-SQEMU_QEMU_HARDDISK_devvm-cache`), `backup=0`, `rerror=stop,werror=stop` |
| Cache | cachepool `ubuntu-vg/cpool` on that disk, writethrough, smq, 64 KiB chunks, over `ubuntu-vg/ubuntu-lv` |
| T3 data disk | VM 102 `scsi2`, storage `local-lvm` (HDD), serial `devvm-t3data`, same 60 MB/s caps as `scsi0`, ext4 label `t3data` on the whole disk, mounted at `/srv/t3-data` |
| T3 data | `/srv/t3-data/<user>`, bind-mounted at `/home/<user>/.t3/userdata` for the users in `devvm_t3_data_users` (`playbooks/devvm.yml`) |
| T3 memory floors | `devvm_t3_memory_low` (`playbooks/devvm.yml`): `MemoryLow` on each listed `t3-serve@` unit, with the T3 slice and `system.slice` raised to match, so each T3 database stays in the page cache. Its reads are small random pages that the HDD serves slowly and the read cache never sees |
| Counters | `devvm-cache-stats.timer` writes `devvm_cache_*` to the node_exporter textfile collector every minute |
| Alerts | `DevvmReadCacheOverWearBudget`, `DevvmReadCacheWearFast`, `DevvmReadCacheFailed`, `DevvmReadCacheStatsStale` (`prometheus_chart_values.tpl`, DevVM group) |

The live devvm is not in Terraform. Both disks are added on the host with `qm set`, as below; a rebuilt devvm needs the same two commands.

## Wear budget

The devvm may write **22.6 GB a day** to the SSD: what keeps the drive's remaining rated writes (150 TBW, 44.2 TB used on 2026-12-17) for 10 years next to HA Sofia. In writethrough mode the SSD is written by **write hits**, writes to blocks the cache already holds, and by promotions, which copy a 64 KiB chunk from the HDD. A smaller cache holds fewer blocks, so it takes fewer write hits. The model is not exact: smq can also promote a block that is written often. The alerts therefore read the bytes the guest actually wrote to the cache disk, not an estimate. Filling an empty cache writes its size once, so the first day after a build or a resize runs high.

Check the pace:

```sh
homelab metrics query 'increase(devvm_cache_ssd_written_bytes_total{instance="devvm"}[7d]) / 7 / 1e9'   # GB/day, 7-day average
homelab metrics query 'rate(devvm_cache_read_hits_total[1d]) / (rate(devvm_cache_read_hits_total[1d]) + rate(devvm_cache_read_misses_total[1d]))'   # read hit ratio
```

Grow the cache only while the 7-day pace stays under the budget. When `DevvmReadCacheOverWearBudget` fires, shrink it. `DevvmReadCacheWearFast` fires when one day runs at twice the budget, so a runaway writer is seen in hours, not a week. Find it with `homelab metrics query 'topk(5, rate(cgroup_io_written_bytes_total{instance="devvm",live="1"}[1h]))'`.

## Build the cache

Order matters: move T3's data first, so T3's hot blocks never enter the cache.

On the host:

```sh
qm set 102 --scsi1 ssd:36,discard=on,iothread=1,aio=threads,ssd=1,serial=devvm-cache,backup=0,rerror=stop,werror=stop
```

`rerror=stop,werror=stop` pauses the VM on an SSD error instead of passing the error to the guest. dm-cache fails the whole root LV on one I/O error from its cache device. A paused VM continues after `qm resume 102` if the error was transient.

In the guest, as root:

```sh
C=/dev/disk/by-id/scsi-SQEMU_QEMU_HARDDISK_devvm-cache
pvcreate "$C"
vgextend ubuntu-vg "$C"
lvcreate --type cache-pool -L 32G -n cpool ubuntu-vg "$C"
pvchange -x n "$C"     # no other LV may take the SSD's free extents
lvconvert --yes --type cache --cachemode writethrough --cachepool ubuntu-vg/cpool ubuntu-vg/ubuntu-lv
lvs -o lv_name,segtype,cache_mode,chunk_size,devices ubuntu-vg
update-initramfs -u && lsinitramfs /boot/initrd.img-$(uname -r) | grep -E 'cache_check|dm-cache'
```

The conversion runs online on the mounted root LV (1.8 s measured). Use a cachepool, not a cachevol. LVM allows at most 1,000,000 chunks, so above 60 GiB at the default 64 KiB chunk pass `--chunksize 128k`. The root filesystem keeps mounting by its LV UUID, which the conversion does not change.

The initramfs must hold `cache_check` and the dm-cache modules, or a cached root does not activate at boot. They come with `thin-provisioning-tools` and `MODULES=most` in `/etc/initramfs-tools/initramfs.conf`. If `MODULES` ever changes to `dep`, check again before a reboot.

## Grow or shrink the cache

A cachepool cannot be resized in place. Detach it and build a new one:

```sh
lvconvert --uncache ubuntu-vg/ubuntu-lv          # online, about 1.2 s; drops the pool
lvcreate --type cache-pool -L <size> -n cpool ubuntu-vg /dev/disk/by-id/scsi-SQEMU_QEMU_HARDDISK_devvm-cache
lvconvert --yes --type cache --cachemode writethrough --cachepool ubuntu-vg/cpool ubuntu-vg/ubuntu-lv
```

Run `pvchange -x y` on the cache disk before `lvcreate` and `pvchange -x n` after it. To grow past what the disk holds, first `qm resize 102 scsi1 +<n>G` on the host, then `pvresize` the cache disk in the guest. The new cache starts cold and warms over a few hours.

LVM prints `WARNING: Data may be lost by detaching writeback cache without flushing` even in writethrough mode. It does not apply here.

## Remove the cache

```sh
lvconvert --uncache ubuntu-vg/ubuntu-lv
vgreduce ubuntu-vg /dev/disk/by-id/scsi-SQEMU_QEMU_HARDDISK_devvm-cache
pvremove /dev/disk/by-id/scsi-SQEMU_QEMU_HARDDISK_devvm-cache
```

Then on the host: `qm set 102 --delete scsi1`, which leaves the volume as `unusedN`, and `qm disk unlink 102 --idlist unusedN --force` to delete it from the SSD.

## SSD failure

dm-cache fails the whole cached LV when it cannot use its cache device, including blocks it never cached. The devvm's root filesystem then returns I/O errors. No data is lost, because every write went to the HDD, but the repair runs from outside the devvm. `DevvmReadCacheFailed` fires; if the devvm is too broken to export metrics, `DevvmDown` does.

1. On the host, open VM 102's console (Proxmox UI, or `qm terminal 102`). If the guest still runs, stop it: `qm stop 102`.
2. Detach the dead disk if it is still listed: `qm set 102 --delete scsi1`.
3. Start the VM. Without its cache device the root LV does not activate, and the boot stops in the initramfs `(initramfs)` shell, which has `lvm`. If it does not stop there, attach an Ubuntu live ISO (`qm set 102 --ide2 local:iso/<ubuntu>.iso,media=cdrom --boot order=ide2`) and boot that.
4. In the shell (in the initramfs, prefix each LVM command with `lvm`):

   ```sh
   vgchange -ay ubuntu-vg || true
   lvconvert --yes --force --uncache ubuntu-vg/ubuntu-lv
   vgreduce --removemissing --force ubuntu-vg
   vgchange -ay ubuntu-vg
   e2fsck -f /dev/ubuntu-vg/ubuntu-lv
   ```

5. If you used the ISO, put the boot order back: `qm set 102 --boot order=scsi0 --delete ide2`. Reboot. It runs uncached, at HDD speed, until a new cache is built.

The recovery was tested on loop devices on 2026-09-12: the LV came back linear with identical data and a clean fsck.

## Add the T3 data disk

On the host:

```sh
qm set 102 --scsi2 local-lvm:40,discard=on,iothread=1,aio=threads,serial=devvm-t3data,mbps_rd=60,mbps_wr=60
```

Then apply the playbook with `--tags read-cache`. It formats the disk once (label `t3data`), mounts it at `/srv/t3-data` and makes a 0700 directory per user. Its fstab lines carry `nofail`, so a missing disk does not stop the boot; T3 then does not start for the listed users, because `t3-serve@` requires its data mount.

## Move a user's T3 data

Do this before the user's bind mount goes into `devvm_t3_data_users`, and before the cache is built. It stops that user's T3 for a few minutes and interrupts their running threads.

```sh
u=<user>
exec 9>>/run/t3-autoupdate.lock && flock 9     # keeps t3-autoupdate, t3-migrate-idle and t3-watchdog from restarting T3
systemctl stop t3-provision-users.timer t3-browser-cookies@$u.timer   # both write to userdata or start T3 without the lock
systemctl stop t3-serve@$u
rsync -aHAX --numeric-ids /home/$u/.t3/userdata/ /srv/t3-data/$u/
cmp /home/$u/.t3/userdata/statev2.sqlite /srv/t3-data/$u/statev2.sqlite
mv /home/$u/.t3/userdata /home/$u/.t3/userdata.pre-move-$(date +%Y%m%d)
install -d -o $u -g $u -m 0700 /home/$u/.t3/userdata
mount --bind /srv/t3-data/$u /home/$u/.t3/userdata   # the playbook makes it permanent
systemctl start t3-serve@$u
systemctl start t3-provision-users.timer t3-browser-cookies@$u.timer
flock -u 9
```

Then apply the playbook with the `read-cache` tag. It adds the fstab bind mount. It skips a user whose userdata directory still holds data, so it never hides data that has not moved. T3 re-runs interrupted turns a few minutes after it starts. Check with `t3 thread show <id>`, and if a thread stays idle, send it a message with `t3 thread send <id> "<message>"`. Delete `userdata.pre-move-*` once the move has run for a week.

To undo: stop T3, `umount /home/$u/.t3/userdata`, rsync `/srv/t3-data/$u/` back into `~/.t3/userdata`, remove the user from `devvm_t3_data_users` and the fstab line, start T3.
