# devvm T3 data volume

Each T3 user's database lives on its own HDD volume, separate from the devvm root LV. T3's SQLite rewrites the same blocks all day; on its own disk those writes get their own QEMU caps and stay out of the root LV's I/O.

| Piece | Where |
|---|---|
| T3 data disk | VM 102 `scsi2`, storage `local-lvm` (HDD), serial `devvm-t3data`, same 60 MB/s caps as `scsi0`, ext4 label `t3data` on the whole disk, mounted at `/srv/t3-data` |
| T3 data | `/srv/t3-data/<user>`, bind-mounted at `/home/<user>/.t3/userdata` for the users in `devvm_t3_data_users` (`playbooks/devvm.yml`) |
| T3 runtime | `/srv/t3-data/<user>/runtime`, bind-mounted at `/home/<user>/.t3/runtime` for the same users: the releases T3's launcher stages and the database copy it takes before each update (`docs/architecture/t3-user-service.md`). `t3-cutover-user-service` moves it; until then the playbook reports it "unmoved" and skips the bind |
| T3 memory floors | `devvm_t3_memory_low` (`playbooks/devvm.yml`): `MemoryLow` on each listed `t3-serve@` unit, with the T3 slice and `system.slice` raised to match, so each T3 database stays in the page cache. Its reads are small random pages that the HDD serves slowly |

The live devvm is not in Terraform. The disk is added on the host with `qm set`, as below; a rebuilt devvm needs the same command.

## The SSD read cache (removed 2026-12-21)

From 2026-12-17 to 2026-12-19 the root LV had a writethrough dm-cache on the R730's Samsung 850 EVO. It cut root LV read await from 13 ms to 2 to 3.5 ms at p50. It also wrote the SSD at about 0.9 GB for each 1 GB written to the root LV: 51 GB a day with agents' temp files on the root LV, against a 22.6 GB/day wear budget. A 60-hour uncached test from 2026-12-19 gave 15 ms p50 reads and 35 minutes of daytime io stalls, and Viktor noticed no difference. He chose to remove the cache on 2026-12-21. The build, resize and rescue steps are in this file's history before that date.

## Add the T3 data disk

On the host:

```sh
qm set 102 --scsi2 local-lvm:40,discard=on,iothread=1,aio=threads,serial=devvm-t3data,mbps_rd=60,mbps_wr=60
```

Then apply the playbook with `--tags t3-data`. It formats the disk once (label `t3data`), mounts it at `/srv/t3-data` and makes a 0700 directory per user. Its fstab lines carry `nofail`, so a missing disk does not stop the boot; T3 then does not start for the listed users, because `t3-serve@` requires its data mount.

## Move a user's T3 data

For a user moving to the T3 user service, `t3-cutover-user-service` does this move itself (`docs/runbooks/t3-user-service.md`). The steps below are for a user who stays on `t3-serve@`.

Do this before the user's bind mount goes into `devvm_t3_data_users`. It stops that user's T3 for a few minutes and interrupts their running threads.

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

Then apply the playbook with the `t3-data` tag. It adds the fstab bind mount. It skips a user whose userdata directory still holds data, so it never hides data that has not moved. T3 re-runs interrupted turns a few minutes after it starts. Check with `t3 thread show <id>`, and if a thread stays idle, send it a message with `t3 thread send <id> "<message>"`. Delete `userdata.pre-move-*` once the move has run for a week.

To undo: stop T3, `umount /home/$u/.t3/userdata`, rsync `/srv/t3-data/$u/` back into `~/.t3/userdata`, remove the user from `devvm_t3_data_users` and the fstab line, start T3.
