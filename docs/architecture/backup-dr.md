# Backup & Disaster Recovery Architecture

Last updated: 2026-12-28

> **Names.** The Synology (192.168.1.13) is in Sofia with the R730, so it holds
> an On-site copy: it survives the loss of one machine, not the loss of the
> Site. None of the three copies below is an Off-site copy. `offsite-sync-backup`
> (`offsite-sync` for short), its Pushgateway job `offsite-backup-sync`, the
> `offsite_*` metrics and the `Offsite*` alerts are legacy names for the On-site
> copy job. They keep those names so metric history and alerts carry on.

> **Rule (Viktor, 2026-11-22): every backup on sda belongs to a periodic job
> that expires its own copies.** When a job retires, delete its data on sda the
> same day; the monthly full pass then removes the Synology copy. Do
> not keep a retired job's last copies as a floor. On 2026-11-22 sda was at
> 87.6% (`BackupDiskFull`), and 363 GB of it was data no job expired: the three
> retired vzdump images (258 GB) and the retired devvm-home generations
> (~105 GB). Deleting them, and the retired pfSense backups (4.9 GB), took sda
> to 50%. Hand-made copies such as `manual-upgrade-*/` are removed by hand once
> the upgrade is settled.

> **2026-12-05: less data sent to the Synology twice.** On 2026-12-05 about 37 GB
> left the host during offsite-sync Step 1, and Step 1 walked all of
> `/mnt/backup` every night. Three changes:
>
> 1. `daily-backup` skips the raw volumes of five services whose own job
>    already writes a restorable copy that reaches the Synology:
>    `immich-postgresql-data` (`immich/postgresql-backup`),
>    `rybbit-clickhouse-data` (`rybbit/clickhouse-backup`),
>    `garage-data` (`garage/garage-backup`),
>    `claude-sessions-data` (`claude-sessions/clickhouse-backup`) and
>    `mailserver-data` (`mailserver/mailserver-backup`). They were 72.7k of
>    the 75.2k files and 11.6 of the 17.5 GB that daily-backup wrote on
>    2026-12-05, and `garage-data` hit the 30-minute rsync timeout on
>    12-03, 12-04 and 12-05, which failed the run. `garage-meta` stays. Their
>    LVM snapshots are unchanged.
> 2. `daily-backup` adds only the files it wrote to `.changed-files`, not
>    every file of the week's folder (570k-870k lines). The list had tripped
>    the 500k cap every night, so Step 1 never used it. On the first run of a
>    week, daily-backup sets `.force-full-sync`, so Step 1 walks everything
>    with `-H` once a week and rebuilds that week's hard links on the
>    Synology. A failed full walk now keeps the flag. (Replaced on
>    2026-12-28 by the new-week link in Step 1, below.)
> 3. `nfs-mirror` and offsite-sync Step 1 fill a new
>    `cloud-buckets/<YYYY-MM-DD>/` with hard links to their own `current/`
>    copies before they sync it (`rsync --link-dest=../current`). That is
>    where `garage-backup` moves each object it overwrites or deletes, and
>    rsync used to copy those objects again: 30k objects, 2.5 GB, on
>    2026-12-05.
> 4. `nfs-mirror` builds its part of `.changed-files` from rsync's own list of
>    what it wrote, not `find -cnewer` (Layer 3a, "Sync manifest"). A new
>    hard link changes the ctime of every path of that file, so the
>    `chrome-service-backup` generations alone put 135,799 paths (10.6 GB
>    apparent) in the list for 4,255 written files (0.43 GB). That CronJob
>    now runs once a day and keeps 14 generations instead of 4 a day and 120.
>
> Step 2 of offsite-sync also keeps the Immich change-log entries until a sync
> succeeds (`/var/lib/offsite-sync-backup/nfs-changes.pending`). Before, a
> failed night emptied the log anyway. The change tracker itself was checked
> and misses nothing: 165 of 168 Immich library files written from 11-21 to
> 12-05 reached the Synology the night after (the other 3 were written after
> the last run), as did all 183 thumbnails written from 11-28 and every
> database dump.

> **2026-11-10 — the night runs as one ordered chain.** `nightly-chain` on the
> PVE host (`scripts/nightly-chain.sh`, `nightly-chain.timer` at 00:00 UTC) is
> now the only thing that starts the night's backups, each when the previous
> one ends, instead of at hand-staggered times that collided (2026-11-02:
> upgrade-chain drains during nfs-mirror leaked Proxmox CSI slots):
>
> 1. take kured's node lock (`scripts/kured-lock.sh`, the
>    `weave.works/kured-node-lock` annotation on `kured/kured`), waiting up to
>    2 h, so no kured reboot or k8s-version-upgrade drain overlaps the night;
> 2. the DB and app dumps: every CronJob annotated
>    `backup.viktorbarzin.me/nightly-chain=daily` (or `=sunday`, on Sundays),
>    3 at a time, via `kubectl create job --from=cronjob/...`. The 18 CronJobs
>    are suspended; a Job created from a CronJob still moves its
>    `lastSuccessfulTime`, so the `*BackupStale` alerts are unchanged;
> 3. nfs-mirror, 4. lvm-pvc-snapshot, 5. daily-backup,
>    6. t3-state-pull (since 2026-11-11, see "T3 snapshots"),
>    7. offsite-sync-backup, each its own unit, started with
>    `systemctl start --wait`; a failed step is reported and the rest still run;
> 8. release the lock.
>
> **2026-12-29: the volume steps run alongside the dumps.** lvm-pvc-snapshot,
> daily-backup and t3-state-pull read LVM snapshots and the devvm, never
> `/srv/nfs`, so the chain starts them, one after the other, as the dumps
> start. nfs-mirror still waits for every dump; offsite-sync-backup waits for
> nfs-mirror and the volume steps. On 2026-12-29 the dumps took about 8 min and
> the volume steps about 8 min more after them. The early Synology batch
> still skips the first night of a week, judged by whether that week's
> `pvc-data/` directory existed when the chain started.
>
> **2026-11-12: devvm-home-backup retired.** It was step 6. The devvm is
> disposable now (`docs/plans/2026-11-11-disposable-devvm.md`) and the second
> rebuild drill passed with nothing lost, so the file copy of `/home` stopped.
> Its script and units still ship, disabled. Its last generations stay in
> `/mnt/backup/devvm-home/` and the Synology copy until 2026-11-22, when the
> sda copy was deleted under the rule above (the Synology copy goes at the
> next monthly full pass).
>
> The six step timers are disabled (`DISABLED_TIMERS` in
> `scripts/ci/pve-scripts-sync.sh`). daily-backup, offsite-sync-backup and
> lvm-pvc-snapshot moved to the idle IO class like nfs-mirror and
> devvm-home-backup. The chain checks the cluster API's `/readyz` every 30 s
> (`NIGHTLY_CHAIN_API_POLL`) for up to 20 minutes (`NIGHTLY_CHAIN_API_TRIES`,
> 41 checks) before it gives
> up on the dumps. etcd shares the HDD with bulk IO, and on 2026-12-27 its
> timeouts from 00:00:01 to 00:00:08 failed the single check then in place,
> so that night had no dumps. If the API is still not ready after the wait,
> the dumps are skipped and the host steps still run. Once the dumps run, the
> chain reads each running Job every 5 s (`NIGHTLY_CHAIN_DUMP_POLL`, since
> 2026-12-28), so a finished dump frees its slot within 5 s; at the old 30 s
> the etcd dump that ended at 00:07:38 was seen at 00:08:25. The API check
> keeps its 30 s, so a down API is not asked every 5 s. A dump whose Job cannot be created is tried again
> every 180 s, 5 tries in all (`NIGHTLY_CHAIN_START_TRIES`,
> `NIGHTLY_CHAIN_RETRY_DELAY`), while the other dumps go on. Before
> 2026-11-12 a failed start was final: that night the host lost its route to
> the API from 00:01:56 to about 00:06 and 8 of 12 dumps were skipped.
> While it follows a dump, only a NotFound answer means its Job is gone (and
> is then judged by the CronJob's `lastSuccessfulTime`). A timeout or other
> API error on the Job or the CronJob means "look again next poll", bounded
> by `NIGHTLY_CHAIN_DUMP_TIMEOUT` (2 h); a failed create whose check also
> errors is followed on its last try. Before 2026-12-27 any error read as
> gone: with the host disk at 100% one slow `get job` ended the wait on the
> running postgresql dump, and nfs-mirror started while it still wrote.
> Since the same day the postgresql and mysql dumps are written as
> `<name>.part` and renamed when complete, and nfs-mirror skips `*.part` in
> those two trees. Alerts: `NightlyChainNotSucceeding` (30 h),
> `NightlyChainStepFailed`, `NightlyChainRanWithoutLock` (info). Test one
> piece by hand with `nightly-chain --only backup-etcd,t3-state-pull`.
> The times in the older sections below are the pre-chain schedule.

> **2026-12-27: the host chain.** The changes below are in the scripts; the
> first nights they run on are not recorded here.
>
> - **One chain at a time.** `nightly-chain` holds `flock` on
>   `/run/nightly-chain.lock`; a second start logs "another chain is active"
>   and exits 1. nfs-mirror also locks with `flock` now, so a killed run leaves
>   no stale lock file.
> - **Dumps.** The dump list is read with the same tries as a Job start, and
>   an API error or a cut-off answer fails the night
>   (`nightly_chain_dump_list_ok 0`) instead of reading as "no dumps". Dumps
>   start longest first, from each one's last run time in
>   `/var/lib/nightly-chain/dump-seconds`; a dump with no record goes first.
>   Each dump's result is kept (complete, failed, timeout, unstarted).
>   Per-step timings: `nightly_chain_dump_seconds`,
>   `nightly_chain_dump_queue_seconds`, `nightly_chain_dumps_seconds`,
>   `nightly_chain_step_seconds`.
> - **Early Synology batch.** After nfs-mirror, the chain may start
>   `offsite-sync-backup` with `OFFSITE_MIRROR_BATCH=1` (nice 10, idle IO, 2 h
>   cap, `MemoryHigh=4G` on the chain unit) while lvm-pvc-snapshot and
>   daily-backup run. It starts only when all of these hold: the kured lock
>   is held, every dump completed, the dump list was read, no `--only`, not
>   Sunday, not days 1-7, this week's `pvc-data/<YYYY-WW>/` exists, no
>   `.force-full-sync`, and host IO pressure `full avg10` is under 0.5. The
>   batch sends only completed mirror trees (`claude-sessions-backup`,
>   `cloud-buckets`, `postgresql-backup`, `mysql-backup`,
>   `clickhouse-backup`, `etcd-backup`). The chain waits for it before the
>   final offsite-sync, and earlier if IO pressure rises. A failed batch
>   leaves its paths queued for the final pass. `NIGHTLY_CHAIN_OVERLAP=0`
>   in a drop-in (`systemctl edit nightly-chain`, `Environment=`) turns it
>   off. Metrics `nightly_chain_mirror_batch_ran` and
>   `nightly_chain_step_ok{step="mirror-batch"}`.
> - **Target.** An ordinary night, through the Synology, under 13 minutes.
>   The monthly full walk and the first night of a week (Monday) are
>   counted on their own. No measured night is claimed here; check the step
>   metrics. PostgreSQL dump schedules stay as they are until three restore
>   tests in a row pass (`docs/runbooks/restore-postgresql.md`).
> - **Mirror handoff.** nfs-mirror writes
>   `/var/lib/nfs-mirror/manifest-pending` before its rsync and removes it
>   after it appends to the manifest. A run that dies between the two leaves
>   the file; the next nfs-mirror sets `.force-full-sync`, and offsite-sync
>   refuses to run (status 1) while the file exists. nfs-mirror skips
>   ClickHouse generations under `claude-sessions-backup/` whose source and
>   destination identity match the record from the last clean run
>   (`/var/lib/nfs-mirror/clickhouse-generations`); a full walk, a missing
>   record or any change copies the generation again.
> - **Manifest acknowledgement.** offsite-sync works from a private copy of
>   `.changed-files`. After a successful pass it removes from the queue only
>   the prefix it copied, under the manifest lock, and only if that prefix is
>   unchanged; lines appended during the pass stay. A failed pass removes
>   nothing.

> **2026-12-26: the backup units require their mounts** (spec 008,
> `specs/008-host-boot/`). `/srv/nfs`, `/srv/nfs-ssd` and `/mnt/backup`
> mount with `nofail,x-systemd.device-timeout=10min` (`playbooks/pve-host.yml`),
> so a volume that does not appear fails its own mount after 10 min and the
> host still boots, instead of stopping in emergency mode. `nofail` also means
> `local-fs.target` no longer waits for these mounts, so each unit that uses
> one says so with `RequiresMountsFor`. When the mount is missing, systemd
> fails the unit and the script never runs:
>
> | Unit | Requires | Why |
> |---|---|---|
> | `nightly-chain`, `daily-backup`, `t3-state-pull`, `router-config-backup`, `devvm-home-backup` | `/mnt/backup` | they write there; an empty mount point is a directory on the root filesystem |
> | `nfs-mirror` | `/mnt/backup`, `/srv/nfs` | it mirrors `/srv/nfs` with `--delete`, so an empty source would empty the mirror |
> | `offsite-sync-backup` | `/mnt/backup`, `/srv/nfs`, `/srv/nfs-ssd` | its monthly `--delete` pass over an empty source would empty the Synology copy |
> | `nfs-change-tracker` | all three | started first, it would watch the empty mount points and miss every change |
> | `vzdump-vms`, `vm300-rest-server`, `vm300-restic-prune` | `/mnt/backup` | had it already |
>
> nfs-server keeps its requirement on `/srv/nfs` and `/srv/nfs-ssd` through
> the unit `nfs-server-generator` writes from `/etc/exports`. The chain's
> failed step shows in `NightlyChainStepFailed` as for any other failure.
> Check with `systemctl show -p RequiresMountsFor nfs-mirror`.

> **2026-06-01 — regenerable services carved back out** (the Synology hit
> 97%; the `Backup` share had grown +670 G in a week, traced to the 2026-05-26
> change below that started mirroring large regenerable data to the Synology):
> - **`nfs-mirror` re-excludes** `ollama` (20 G), `prometheus-backup` (64 G),
>   `audiblez` (24 G), `ebook2audiobook` (11 G). Live copy stays on sdc; no
>   sda/Synology copy. `--delete` reaps them from sda on the next run.
>   `*-backup` DB dumps (sqlite-backup etc.) are KEPT — real DB safety copies.
> - **`offsite-sync` Step 2 nfs-ssd → immich-only**: `ollama` (59 G) +
>   `llamacpp` (26 G) on the SSD no longer ship to Synology (re-pullable
>   models). Was a blanket `/srv/nfs-ssd/` sync; now immich-only like nfs/.
> - **`daily-backup` skips `nextcloud/nextcloud-data-proxmox`** — orphaned
>   pre-encryption PV (Released, Retain) that was still backed up weekly.
> - **Nextcloud backup shrunk**: the dedicated nextcloud-backup CronJob
>   (`stacks/nextcloud`) kept 7 full copies incl. a 10 GB+ `nextcloud.log`
>   (87 G total). Now: `log_rotate_size=10 MB` caps the log at source, backup
>   excludes `nextcloud.log*` + preview cache, retention 7 → 1 (pvc-data holds
>   the version history). Footprint < 5 G.
> - **Nextcloud image pinned to `32.0.9`** in chart_values — the 2026-05-26
>   Keel bump (32.0.3 → 32.0.9, data migrated to 32.0.9.2) was never pinned in
>   TF, so this session's apply rolled a 32.0.3 pod and CrashLooped on the
>   downgrade. Pinning eliminates the drift.
> - **One-off Synology delete** of the existing copies above + emptied the
>   `Backup`/`Emo shared` recycle bins (~31 G). ~340 G total; reclaims as the
>   3-day `Backup`-share snapshots roll off (or via manual snapshot expiry).

> **2026-05-26 — bypass list pruned to a single path** (follow-up to the
> 2026-05-24 changes below):
> - `nfs-mirror` now copies ollama, audiblez, ebook2audiobook, and every
>   `*-backup` CronJob output onto sda. Previously these went sdc → Synology
>   DIRECT via Step 2; now they ride leg 1 like everything else.
> - **Bypass list (leg 2)** is now just `/srv/nfs/immich/` — too big for sda
>   (1.5 T), no other choice.
> - **frigate and temp**: dropped from BOTH legs — intentionally not backed up.
>   frigate is a 14-day camera ring, temp is scratch space. User explicit ask
>   2026-05-26.
> - **prometheus, loki, alertmanager**: live-orphan dirs that no longer
>   exist on `/srv/nfs`. Dropped from the exclude/include lists as no-ops.
> - `/mnt/backup/anca-elements` (423 G) deleted — canonical copy lives in
>   Immich since the 2026-05-24 ingest.
> - **`nfs-mirror.timer`: weekly Mon 04:00 → daily 02:00.** Steady-state
>   delta is 10-20 min of mostly-metadata rsync, so the IO cost is
>   negligible. RPO for non-CronJob app data (nextcloud shared files,
>   audiobookshelf library, mailserver Maildir, real-estate-crawler scraped
>   data, etc.) drops from 7 days to ~24h.
> - Aftermath: sda 87% → 46% used; Synology `/Viki/nfs/` shrinks to
>   immich-only on next monthly `--delete` pass (or manual cleanup —
>   see runbook).
>
> **2026-05-24 session — what changed**:
> - **anca-elements archive direction inverted** — Synology `/Backup/Anca/Elements` (770G) deleted; PVE `/srv/nfs/anca-elements` is now source of truth. `anca-elements-sync.sh` retired.
> - **`anca-elements-mirror.{sh,service,timer}` retired**, subsumed into the new **`nfs-mirror`** weekly job covering all critical NFS subtrees (anca-elements + ~80 services) → sda.
> - **Synology `/Backup/Viki/nfs/<svc>/` orphan cleanup** — 84 dirs renamed in-place (btrfs metadata-only) to `/Backup/Viki/pve-backup/<svc>/` so daily-incremental Step 1 sees them as pre-existing and only ships deltas. No re-transfer.
> - **Synology snapshot retention 7d → 3d**, all 8 backlog snapshots deleted via `sudo synosharesnapshot delete Backup ...`. Reclaimed ~800G btrfs (98% → 83% used). DSM API was blocked by 2FA; `sudo` over the existing `Administrator` SSH key worked with the Vault-stored password.
>   **⚠️ CORRECTION (2026-08-06): the retention half of this never took effect.** It was set via
>   `snap_auto_remove_keep_days` in `sharesnap.conf`, which is inert — the authoritative policy
>   (`synoretention/Share#/Backup/policy`) stayed at `retainDay=7`. The identical near-full
>   incident recurred on 2026-08-06. That day retention was set to 3 for real via
>   `synoretentionconf --set-policy`, then **deliberately restored to 7 by Viktor** — the space
>   problem was the un-collapsed hardlinks (`-H`, commit `f88742ba`) and the absent capacity
>   alerting, not the retention depth. **Live value is 7.** The snapshot deletion half of this
>   entry was real; the credential pointer is also stale (see the snapshot-management section).
> - **Manifest mechanism extended**: `nfs-mirror` now appends its transferred file list to `/mnt/backup/.changed-files` so daily Step 1 incremental picks it up (was previously only fed by `daily-backup`).

## Overview

The homelab runs a 3-2-1 strategy with a **two-leg** path to Synology so every NFS byte takes exactly one route to the Synology (no duplication, no gaps):

```
sdc /srv/nfs/<svc>/   ──nfs-mirror (nightly chain)──→  sda /mnt/backup/<svc>/   ──offsite-sync Step 1──→  Synology /Backup/Viki/pve-backup/<svc>/  [leg 1]
sdc /srv/nfs/immich/  ──inotify (nfs-change-tracker)──→  offsite-sync Step 2  ──→  Synology /Backup/Viki/nfs/immich/                          [leg 2]
sdc /srv/nfs/immich/postgresql-{wal,base}/  ──whole folders, nightly──→  offsite-sync Step 2  ──→  Synology /Backup/Viki/nfs/immich/   [leg 2]
sdc PVCs (LVM thin)   ──daily-backup~snapshot~rsync──→  sda /mnt/backup/{pvc-data,opnsense,pve-config}/  ──Step 1──→  Synology /Backup/Viki/pve-backup/
```

The **bypass list** (leg 2) is just `/srv/nfs/immich/` — too big for sda (1.5 T). **Not backed up at all**: `/srv/nfs/frigate/` (camera ring buffer), `/srv/nfs/temp/` (scratch), `/srv/nfs/bite-to-watch-video/` (a Child's meal video, kept 90 days by the app; since 2026-12-13), `/srv/nfs/poison-fountain/cache/` (filler the poison-fountain fetcher refills; since 2026-12-26), `/srv/nfs/servarr/lidarr/music/` and `/srv/nfs/servarr/lidarr/soulseek/` (Lidarr's re-downloadable library and downloads; since 2026-12-28), `/srv/nfs/speedtest/log/` (the speedtest app's own log; since 2026-12-30). Everything else rides leg 1 via `nfs-mirror`.

`/srv/nfs/ha-london-backup/` (since 2026-11-11) holds ha-london's own encrypted Home Assistant backups (since 2026-11-28 without history: ha-london's recorder is the `ha_london` database on the shared CNPG cluster, in the nightly `postgresql-backup` dumps; the SQLite file of the cutover is kept there as `pre-postgres-2026-11-28.db.gz`), which the Pi in London writes through Supervisor network storage over the WireGuard tunnel (`docs/architecture/london-site.md`, "Backups"). It has no exclude in `scripts/nfs-mirror.sh`, so it rides leg 1 like any service directory; `HomeAssistantLondonBackupStale` pages when its newest archive is over 8 days old.

`/srv/nfs/ha-sofia-backup/` (since 2026-12-12) holds HA Sofia's encrypted automatic backups, written through Supervisor network storage (mount `proxmox`) alongside the Synology copy, so the 2 GB archive no longer lands on the VM's SSD disk (`docs/architecture/home-automation.md`, "Disk and backups"). Since 2026-12-30 `nfs-mirror` copies one automatic backup a week to sda, not all three daily ones (Viktor's decision: the configuration is also in the `ViktorBarzin/ha-sofia-config` GitHub repo, and about 95% of each archive is the history database). When the newest `automatic_backup_*.tar` is at least 6.5 days newer than the one on sda, it is copied and the older one goes; otherwise none is. Manual backups (`pre_updates_*`) are copied as before. HA keeps its 3 daily copies in `/srv/nfs/ha-sofia-backup/` and on the Synology share. `HomeAssistantSofiaBackupStale` covers a failed backup.

**3-2-1 Breakdown**:
- **Copy 1** (live): all PVC data + VM disks on Proxmox sdc thin pool (10.7TB RAID1 HDD); all NFS data at `/srv/nfs[-ssd]/`
- **Copy 2** (local backup): sda `/mnt/backup` (1.1TB RAID1 SAS) — **50% used** on 2026-11-22 after the retired vzdump, devvm-home and pfSense data was deleted (was 87.6%)
- **Copy 3** (On-site copy): Synology NAS at 192.168.1.13, in Sofia with the R730. It survives the loss of the R730, not the loss of the Sofia Site
  - `Synology/Backup/Viki/pve-backup/` — sda contents (PVC backups + nfs-mirror output: ~90 service dirs incl. `*-backup` DB dumps. **ollama/audiblez/ebook2audiobook/prometheus-backup excluded 2026-06-01** — regenerable, live-only)
  - `Synology/Backup/Viki/nfs/` — immich only (post-2026-05-26)
  - `Synology/Backup/Viki/nfs-ssd/` — **immich-ML only (2026-06-01)**; ollama/llamacpp dropped (re-pullable models, live-only on the SSD)

**VM image backups (added 2026-06-09, RETIRED 2026-09-15)**: no VM is imaged any more. The timer is disabled on purpose and `scripts/ci/pve-scripts-sync.sh` keeps it disabled (`DISABLED_TIMERS`), because each weekly run read all 228 GiB of devvm's disk and took sdc read latency from 0.23 ms to 107.26 ms. The devvm restore path is now the devvm playbook plus `devvm-home-backup`. The three images it left on `/mnt/backup/vzdump/` (2026-08-30 to 2026-09-13, 258 GB) were deleted on 2026-11-22 under the rule at the top. The rest of this paragraph describes it as it ran. The hand-managed Linux VMs (those NOT in Terraform — see `compute.md`) were historically **not imaged at all** — only their *contents* reached backup if they happened to host a PVC/NFS path. `vzdump-vms` takes a weekly (Sunday 01:00) live `vzdump --mode snapshot` of each configured VMID → `/mnt/backup/vzdump/` (Copy 2), carried to the Synology by the monthly offsite-sync full pass (Copy 3). It was nightly until 2026-08-16; day-to-day cover for devvm is now `devvm-home-backup` (daily 03:30), and the image is the bare-metal restore floor. **Currently enabled for VMID 102 (devvm)** — the shared workstation, whose per-user home dirs + local-only git repos are otherwise irreplaceable. Extend via `VZDUMP_VMIDS` in the unit. See "VM Image Backups (vzdump)" under How It Works.

## Architecture Diagram

### Data Routing — where each path goes (post-2026-05-26)

```mermaid
flowchart LR
    classDef live fill:#e1f5ff,stroke:#01579b
    classDef sda fill:#fff9c4,stroke:#f57f17
    classDef syn fill:#c8e6c9,stroke:#1b5e20
    classDef none fill:#ffcdd2,stroke:#b71c1c

    subgraph sdc["sdc /srv/nfs/ — Tier 1 live"]
        IMM["immich/ 1.5T"]:::live
        FRI["frigate/ 131G"]:::live
        TMP["temp/ 12G"]:::live
        ANE["anca-elements/ 771G<br/>legacy"]:::live
        APP["everything else<br/>(mysql, postgresql, nextcloud,<br/>mailserver, servarr, audiobookshelf,<br/>ollama, audiblez, ebook2audiobook,<br/>*-backup CronJob outputs, …)"]:::live
    end

    subgraph sdcssd["sdc /srv/nfs-ssd/"]
        IMM_ML["immich/ 62G"]:::live
        OLL_S["ollama/ 59G"]:::live
        LLA["llamacpp/ 26G"]:::live
    end

    SDA[("sda /mnt/backup/<br/>Tier 2 local")]:::sda
    SYN_PVE[("Synology<br/>/Viki/pve-backup/")]:::syn
    SYN_NFS[("Synology<br/>/Viki/nfs/")]:::syn
    SYN_SSD[("Synology<br/>/Viki/nfs-ssd/")]:::syn
    NOPE([NOT BACKED UP]):::none

    APP -- "nfs-mirror (nightly chain)" --> SDA
    SDA -- "offsite-sync Step 1<br/>nightly chain, last" --> SYN_PVE
    IMM -- "Step 2 inotify direct<br/>nightly chain, last" --> SYN_NFS
    IMM_ML --> SYN_SSD
    OLL_S --> SYN_SSD
    LLA --> SYN_SSD
    FRI --- NOPE
    TMP --- NOPE
    ANE --- NOPE
```

### Overall Backup Flow

```mermaid
graph TB
    subgraph Proxmox["Proxmox Host (192.168.1.127)"]
        sdc["sdc: 10.7TB RAID1 HDD<br/>VG pve, LV data (thin pool)<br/>65 proxmox-lvm PVCs"]
        sda["sda: 1.1TB RAID1 SAS<br/>VG backup, LV data (ext4)<br/>/mnt/backup"]

        subgraph Layer1["Layer 1: LVM Thin Snapshots"]
            Snap["Nightly chain, alongside the dumps<br/>3-day retention<br/>excludes dbaas+monitoring"]
        end

        subgraph Layer2a["Layer 2a: Daily NFS Mirror (nfs-mirror)"]
            NFSMirror["Nightly chain, after the dumps<br/>/srv/nfs/* → /mnt/backup/<svc>/<br/>excludes: immich, frigate, temp, anca-elements"]
        end

        subgraph Layer2b["Layer 2b: Daily PVC File Backup (daily-backup)"]
            PVCBackup["PVC File Copy<br/>Nightly chain, after the snapshots<br/>4 weekly versions via --link-dest<br/>/mnt/backup/pvc-data/<YYYY-WW>/"]
            SQLiteBackup["Auto SQLite Backup<br/>magic number check + ?mode=ro<br/>from PVC snapshots"]
            PfsenseBackup["OPNsense Backup<br/>config.xml via scp<br/>newest 14 kept"]
            PVEConfig["PVE Config<br/>/etc/pve + scripts"]
        end

        sdc --> Snap
        sdc --> NFSMirror
        sdc --> PVCBackup
        NFSMirror --> sda
        PVCBackup --> sda
        SQLiteBackup --> sda
        PfsenseBackup --> sda
        PVEConfig --> sda
    end

    subgraph NFS_Storage["Proxmox NFS (/srv/nfs)"]
        NFS_Backup["NFS *-backup dirs<br/>(populated by in-cluster CronJobs)"]

        subgraph AppBackups["App-Level Backup CronJobs"]
            CronDaily["Nightly chain dumps<br/>MySQL, etcd and other dumps; PostgreSQL weekly<br/>14d retention, PostgreSQL 28d, etcd 7d"]
            CronWeekly["Weekly Sunday<br/>Vault, Redis<br/>Vaultwarden 6h<br/>30d retention"]
        end

        CronDaily --> NFS_Backup
        CronWeekly --> NFS_Backup
        NFS_Backup --> NFSMirror
    end

    subgraph Layer3["Layer 3: On-site copy (offsite-sync-backup, nightly chain)"]
        PVEOffsite["Step 1: sda → Synology<br/>/Viki/pve-backup/<br/>incremental via manifest"]
        NFSOffsite["Step 2: sdc/immich + nfs-ssd → Synology<br/>/Viki/nfs/ + /Viki/nfs-ssd/<br/>inotify change-tracked"]
    end

    sda --> PVEOffsite
    NFS_Storage -. "/srv/nfs/immich only" .-> NFSOffsite

    Synology["Synology NAS<br/>192.168.1.13<br/>520 GB free / 5.3 TB total"]

    PVEOffsite --> Synology
    NFSOffsite --> Synology

    subgraph Monitoring["Monitoring & Alerting"]
        Prometheus["Prometheus Alerts<br/>PostgreSQLBackupStale, MySQLBackupStale<br/>NfsMirrorStale, OffsiteBackupSyncStale<br/>LVMSnapshotStale, BackupDiskFull<br/>VaultwardenSQLiteCorrupt"]
        Pushgateway["Pushgateway<br/>backup script metrics<br/>vaultwarden integrity"]
    end

    PVCBackup -.->|push metrics| Pushgateway
    NFSMirror -.->|push metrics| Pushgateway
    PVEOffsite -.->|push metrics| Pushgateway
    Snap -.->|push metrics| Pushgateway
    Pushgateway --> Prometheus

    style Layer1 fill:#c8e6c9
    style Layer2a fill:#ffe0b2
    style Layer2b fill:#ffe0b2
    style Layer3 fill:#e1f5ff
    style Monitoring fill:#f3e5f5
```

### Daily Backup Timeline (EEST)

```mermaid
graph LR
    subgraph Continuous["Continuous"]
        INO["nfs-change-tracker<br/>inotify on /srv/nfs[-ssd]<br/>writes /mnt/backup/.nfs-changes.log"]
    end

    subgraph Nightly["Nightly chain (00:00 UTC, each step starts when the previous ends)"]
        T0000["00:00 UTC take kured's node lock<br/>(waits up to 2 h for a reboot or upgrade drain)"]
        T0015["DB and app dumps, 3 at a time<br/>18 suspended CronJobs annotated nightly-chain=daily|sunday"]
        T0200["nfs-mirror<br/>sdc /srv/nfs/* → sda /mnt/backup/<svc>/<br/>now includes tonight's dumps"]
        T0300["lvm-pvc-snapshot<br/>thin snapshots of Proxmox CSI PVCs"]
        T0500["daily-backup<br/>mount the snapshots ro<br/>rsync PVC files → /mnt/backup/pvc-data/<br/>+ sqlite + opnsense + pve-config"]
        T3P["t3-state-pull<br/>devvm /var/backups/t3-state → sda /mnt/backup/t3-state/<user>/"]
        T0600["offsite-sync-backup<br/>Step 1: sda → Synology /Viki/pve-backup/<br/>Step 2: sdc/immich + nfs-ssd → /Viki/nfs[-ssd]/"]
        T0700["release the lock"]
    end

    T0000 --> T0015 --> T0200 --> T0300 --> T0500 --> T3P --> T0600 --> T0700
    INO -.->|change events feed Step 2| T0600

    style Nightly fill:#ffe0b2
    style Continuous fill:#e1f5ff
```

### Physical Disk Layout

```mermaid
graph TB
    subgraph PVE["Proxmox Host (192.168.1.127)"]
        subgraph sda["sda: 1.1TB RAID1 SAS — 50% used (2026-11-22)"]
            sda_vg["VG: backup<br/>LV: data (ext4)<br/>/mnt/backup"]
            sda_content["pvc-data/<YYYY-WW>/<ns>/<pvc>/<br/>opnsense/, pve-config/<br/>+ daily mirror of /srv/nfs/<svc>/ via nfs-mirror"]
        end

        subgraph sdb["sdb: 931GB SSD"]
            sdb_vg["VG: pve<br/>LV: root (ext4)<br/>PVE host OS"]
        end

        subgraph sdc["sdc: 10.7TB RAID1 HDD — 2.8 TB used"]
            sdc_vg["VG: pve<br/>LV: data (thin pool)<br/>/srv/nfs/* (live NFS)<br/>65 proxmox-lvm PVCs<br/>+ VM disks"]
        end

        sda_vg --> sda_content
    end

    sdc -. "daily snapshot ro + nfs-mirror" .-> sda
    sdc -. "immich only<br/>(inotify, nightly chain)" .-> Synology
    sda -. "nightly chain<br/>incremental rsync" .-> Synology

    Synology["Synology NAS 192.168.1.13<br/>91% used / 520 GB free<br/>/Backup/Viki/{pve-backup, nfs (immich), nfs-ssd}"]

    style sda fill:#fff9c4
    style sdb fill:#c8e6c9
    style sdc fill:#e1f5ff
```

### Restore Decision Tree

```mermaid
graph TB
    Start["Data loss detected"]:::start
    Age{"How old is<br/>the lost data?"}
    Type{"What type<br/>of data?"}

    Start --> Age

    Age -->|"< 12 h"| LVM["LVM thin snapshot on sdc<br/>lvm-pvc-snapshot restore <lv> <snap><br/>RTO: <5 min<br/>(7-day retention, 2x daily)"]:::fast
    Age -->|"12 h - 4 weeks"| FileBackup["sda file backup<br/>/mnt/backup/pvc-data/<YYYY-WW>/ (PVCs)<br/>/mnt/backup/<svc>/ (NFS dirs)<br/>RTO: <15 min"]:::med
    Age -->|"> 4 weeks or<br/>R730 lost"| Offsite["Synology /Viki/pve-backup/<br/>(or /Viki/nfs/immich for photos)<br/>RTO: <4 hours"]:::slow

    LVM --> Type
    FileBackup --> Type
    Offsite --> Type

    Type -->|"Postgres pg-cluster-v18"| PITR["WAL archive point-in-time restore<br/>any second of the last 14 days<br/>restore-postgresql.md"]:::db
    Type -->|"Database (logical)"| AppBackup["App-level dump<br/>/srv/nfs/<service>-backup/<br/>OR Synology /Viki/pve-backup/<service>-backup/<br/>RTO: <10 min (single-DB or full)"]:::db
    Type -->|"PVC binary state"| Proceed["Proceed with<br/>selected restore method"]
    Type -->|"NFS files (nextcloud,<br/>audiobookshelf, …)"| NFSRestore["sda /mnt/backup/<svc>/<br/>OR Synology /Viki/pve-backup/<svc>/<br/>RTO: varies by size"]:::med
    Type -->|"Immich photos"| ImmichRestore["Synology /Viki/nfs/immich<br/>(the only backup copy)<br/>RTO: varies by size"]:::slow

    classDef start fill:#ffcdd2,stroke:#b71c1c
    classDef fast fill:#c8e6c9,stroke:#1b5e20
    classDef med fill:#fff9c4,stroke:#f57f17
    classDef slow fill:#e1f5ff,stroke:#01579b
    classDef db fill:#e1bee7,stroke:#4a148c
```

### Vaultwarden Enhanced Protection

```mermaid
graph LR
    subgraph Every6h["Every 6 hours"]
        VWBackup["backup task of the Loop<br/>in the vaultwarden pod"]
        Step2["1. sqlite3 .backup<br/>/srv/nfs/vaultwarden-backup/"]
        Step3["2. PRAGMA integrity_check<br/>on the fresh copy (fail → remove copy)"]
        Metric["Push metric to Pushgateway:<br/>vaultwarden_sqlite_integrity_ok"]
        Step4["3. Copy RSA keys, attachments,<br/>sends, config.json"]
        Step5["4. Rotate backups (30d)"]

        VWBackup --> Step2 --> Step3 --> Step4 --> Step5
        Step3 --> Metric
    end

    Metric -.->|Prometheus scrape| Alert["Alert if integrity_ok == 0"]

    style Every6h fill:#fff9c4
    style Hourly fill:#e1bee7
```

## Components

| Component | Version/Schedule | Location | Purpose |
|-----------|-----------------|----------|---------|
| LVM Thin Snapshots | Nightly chain, alongside the dumps, 3d retention | PVE host: `lvm-pvc-snapshot` | CoW snapshots of 62 proxmox-lvm PVCs |
| Daily PVC Backup | Nightly chain, after the snapshots, 4 weeks | PVE host: `daily-backup` | File-level PVC copy to sda |
| Auto SQLite Backup | Nightly chain (daily-backup) | PVE host: magic number check + ?mode=ro + VACUUM INTO | Safe SQLite backup from PVC snapshots |
| NFS Change Tracker | Continuous (inotifywait) | PVE host: `nfs-change-tracker.service` | Logs changed NFS file paths to `/mnt/backup/.nfs-changes.log` |
| OPNsense Backup | Nightly chain (daily-backup) | PVE host: `scp` over SSH | `/conf/config.xml`, newest 14 copies kept |
| Site-router config | Weekly, Sunday 04:30 | PVE host: `router-config-backup` | `sysupgrade -k -b` archive (settings plus installed-package list) per OpenWrt router (mladost3-openwrt, flint-sofia), 8 kept |
| Sync to Synology (On-site copy) | Nightly chain, last | PVE host: `offsite-sync-backup` | Two-step: sda→pve-backup + NFS→nfs/nfs-ssd via inotify |
| VM Image Backup (vzdump) | **Retired 2026-09-15** (timer disabled) | PVE host: `vzdump-vms` | Was a weekly live `vzdump` of devvm → `/mnt/backup/vzdump/`. Its last three images were deleted on 2026-11-22; the devvm is rebuilt from code (`docs/plans/2026-11-11-disposable-devvm.md`) |
| devvm /home (incremental) | **Retired 2026-11-12** (removed from the nightly chain; last generations deleted 2026-11-22) | PVE host: `devvm-home-backup` | `rsync --link-dest` hardlink generations of devvm `/home` → `/mnt/backup/devvm-home/` |
| T3 snapshots | Nightly chain, after daily-backup, keep 3 per user | PVE host: `t3-state-pull` | devvm `/var/backups/t3-state/<user>/` daily snapshots → `/mnt/backup/t3-state/<user>/`, gzipped; restored by `t3-restore-state` on the devvm |
| Windows machine app data (restic) | Nightly 04:30 Sofia on the shared Windows machine (VM 301 since 2026-12-29); prune daily 10:00 UTC on the host; 7d/4w/12m | Windows task `\vm300\backup` → PVE host `vm300-rest-server` | restic with a VSS snapshot → append-only rest-server → `/mnt/backup/vm300-restic/vm300`; see "VM 300 app data" |
| PostgreSQL Backup (per-db) | Nightly chain, Sunday run only (weekly since 2026-12-28), 28d retention | CronJob in `dbaas` namespace | pg_dump -Fc (zstd:1) per database → `/backup/per-db/<db>/`; Cloud `p_*` databases → `/backup/cloud-per-db/<db>/` |
| PostgreSQL WAL archive | Continuous WAL, base Wednesday 13:00 UTC, 14d | Barman Cloud plugin (`cnpg-system`), ObjectStore and ScheduledBackup in `dbaas` | WAL and base backups of `pg-cluster-v18` → Garage bucket `pg-cluster-v18-wal`; weekly restore test `dbaas/pg-restore-test` |
| Garage buckets (Cloud Buckets) | Nightly chain dumps, current plus 7 dated directories | CronJob `garage-backup` in `garage` namespace | `rclone sync --backup-dir` of every bucket → `/srv/nfs/cloud-buckets/current/<bucket>/`, overwritten or deleted objects → `/srv/nfs/cloud-buckets/<YYYY-MM-DD>/<bucket>/`; `docs/architecture/garage.md` |
| MySQL Backup (full) | Daily 00:30, 14d retention | CronJob in `dbaas` namespace | mysqldump --all-databases |
| MySQL Backup (per-db) | Daily 00:45, 14d retention | CronJob in `dbaas` namespace | mysqldump per database → `/backup/per-db/<db>/` |
| etcd Backup | Nightly chain dumps, 7d | CronJob `backup-etcd` in `default` (`stacks/infra-maintenance`) | etcdctl snapshot, gzip then age → `/srv/nfs/etcd-backup/etcd-snapshot-<ts>.db.gz.age` |
| Vaultwarden Backup | Every 6h, 30d retention | task `backup` of the Loop in the `vaultwarden` pod (ADR-0069) | sqlite3 .backup, then PRAGMA integrity_check on the copy → metric |
| Vault Backup | Sundays in the nightly chain (about 00:40 UTC), 30d | CronJob in `vault` | raft snapshot |
| Redis Backup | Weekly Sunday 03:00, 30d | CronJob in `redis` | BGSAVE + copy |
| ~~TrueNAS Cloud Sync~~ | **DECOMMISSIONED 2026-04-13** | Was TrueNAS Cloud Sync Task 1 | Replaced by offsite-sync-backup + inotify change tracking on Proxmox host NFS |

## How It Works

### Layer 1: LVM Thin Snapshots (Fast Local Recovery)

Native LVM thin snapshots provide crash-consistent point-in-time recovery for the Proxmox CSI PVCs no other backup covers, plus Garage's two volumes. These are CoW snapshots — instant creation, minimal overhead, sharing the thin pool's free space.

**Script**: `/usr/local/bin/lvm-pvc-snapshot` on PVE host (source: `infra/scripts/lvm-pvc-snapshot.sh`, unit `infra/scripts/lvm-pvc-snapshot.service`, timer `infra/scripts/lvm-pvc-snapshot.timer`). **Deploy is CI, not a person** — see "Deploying the PVE host scripts" below.
**Schedule**: Nightly chain, alongside the dumps, 3-day retention
**Discovery**: Auto-discovers PVC LVs matching `vm-*-pvc-*` pattern in VG `pve` thin pool `data`

**Coverage**: All proxmox-lvm PVCs **except** `dbaas` and `monitoring` namespaces. These are excluded because:
- MySQL InnoDB, PostgreSQL, and Prometheus are high-churn (50%+ CoW divergence/hour)
- They already have app-level dumps (Layer 2)
- Including them causes ~36% write amplification; excluding them reduces overhead to ~0%

Single PVCs that rebuild themselves are excluded too, by `LVM_SNAP_EXCLUDE_PVC_RE`: woodpecker `buildkitd-cache` and the `wp-*` pipeline workspaces (since 2026-12-26), Renovate's three caches and `immich-memories-cache-encrypted` (since 2026-12-27). With no snapshot, `daily-backup` skips them as well.

Since 2026-12-29 the volumes another backup covers get no snapshot either: the 13 that `scripts/pvc-backup-policy.sh` lists with snapshot `no` (each entry names its covering job). That file is the one list `lvm-pvc-snapshot` and `daily-backup` both source, keyed by `<namespace>/<pvc>`; before, the list lived only in daily-backup, and their daily snapshots made 99% of the sas pool's copy-on-write copies and 22% of pve's (`docs/research/2026-12-29-r730-host-io/host.md`). Garage's data and metadata volumes are listed with snapshot `keep`: daily-backup does not copy them, but their snapshots stay as a fast rollback. A volume whose LV has no PV cannot match the list and is snapshotted. `lvm-pvc-snapshot selection` prints the choice for every volume without changing anything.

**Order in a run** (since 2026-12-28): prune the snapshots older than 3 days in every VG, then check each pool's free space, then snapshot. A pool under 10% free (`MIN_FREE_PCT`) after the prune is skipped and its volumes are listed `nospace`. Before, the check ran first and the prune last: on 2026-12-28 the sas pool had 9.93% free, its 6 volumes got no snapshot and daily-backup failed, and the prune then freed about 9 points.

**Monitoring**: Pushes metrics to Pushgateway via NodePort (30091). Alerts: `LVMSnapshotStale` (>30h since last run + 30m `for:`), `LVMSnapshotFailing`, `LVMThinPoolLow` (<15% free), `StorageForecastFull` (the pool's 7-day or 28-day trend fills it within 30 days). `lvm_snapshot_thinpool_free_pct` is free percent, read after the prune.

**Restore**: `lvm-pvc-snapshot restore <pvc-lv> <snapshot-lv>` — auto-discovers K8s workload, scales down, swaps LVs, scales back up. See `docs/runbooks/restore-lvm-snapshot.md`.

### VM Image Backups (vzdump)

> **Retired 2026-09-15 (`d05be720`), alerts removed 2026-09-23.** The timer is disabled and `scripts/ci/pve-scripts-sync.sh` keeps it that way. Each run read all 228 GiB of devvm's disk; measured during the 2026-09-13 run, sdc read latency went from 0.23 ms to 107.26 ms and etcd write latency from 1.36 ms to 22.07 ms, and `--ionice 7` did nothing because sdc runs mq-deadline, which ignores ionice classes. Recovering a devvm now means the devvm playbook plus `devvm-home-backup`. The three images on `/mnt/backup/vzdump/` (newest 2026-09-13) are a frozen floor. Reviving it: enable the timer, drop it from `DISABLED_TIMERS`, and restore the three `Vzdump*` rules from git history. The rest of this section describes the job as it ran.

The hand-managed Linux VMs are **intentionally not in Terraform** (telmate/bpg provider bugs — see `compute.md`) and were historically **not imaged at all**: nothing took a whole-disk backup of the VM itself. For most that is acceptable — k8s nodes are reprovisioned from cloud-init and their data lives in PVCs covered above. But **devvm** (the shared multi-user Claude Code workstation, VMID 102) holds irreplaceable state that lives nowhere else: per-user home dirs (`~/.claude`, `~/.t3`, shell history), manually-installed tooling, and **local-only git repos** — the monorepo root at `/home/wizard/code` has no git remote. A lost devvm disk = unrecoverable.

**Script**: `/usr/local/bin/vzdump-vms` on PVE host (source: `infra/scripts/vzdump-vms.sh`). Deploy: land it on master; the next infra apply run (ADR-0064) starts `.woodpecker/pve-scripts-sync.yml`, which copies the script and its units to the host (see "Deploying the PVE host scripts" below). It was `scp` by hand until 2026-09-03.
**Schedule**: **Weekly, Sunday 01:00** via systemd timer — ahead of the other backup jobs so a fresh image is on sda before offsite-sync runs. Nightly until 2026-08-16, when a full `.vma` re-reading devvm's whole 228 GiB disk every night turned out to be ~40% of all reads on sdc; `devvm-home-backup` took over the daily job.
**Mode**: `vzdump --mode snapshot` — live, no downtime. devvm has the qemu guest agent enabled (`agent: 1`), so the snapshot is **filesystem-consistent** (fs-freeze) rather than merely crash-consistent. Runs `Nice=10` + `IOSchedulingClass=idle` + `--ionice 7` so it never starves etcd on the contended sdc IO domain.
**Scope**: VMIDs in `VZDUMP_VMIDS` (default `102` = devvm). Add VMIDs there to image other hand-managed VMs.
**Retention**: `KEEP=3` newest dumps per VMID on sda (`/mnt/backup/vzdump/`); each devvm image is ~35-50 GB zstd.
**Critical dependency**: `nfs-mirror` MUST keep `--exclude='/vzdump/'` **and `--exclude='/devvm-home/'`**. Its nightly `rsync -rlt --delete /srv/nfs/ → /mnt/backup/` treats any `/mnt/backup` dir with no `/srv/nfs` counterpart as an orphan and deletes it — this silently reaped the first two vzdump images at 02:00 on 2026-06-10 before the exclude was added (same reason `pvc-data`/`pfsense`/`pve-config`/`sqlite-backup`/`routers` are excluded). Any new top-level folder under `/mnt/backup` needs its exclude in `scripts/nfs-mirror.sh` in the same commit: devvm-home (2026-09) and vzdump (2026-06) were both emptied nightly before theirs was added. `t3-state` (2026-11-11) got its exclude in the commit that created it.

**It happened again.** `devvm-home-backup` landed 2026-08-16 without a matching exclude, so `nfs-mirror` reaped its generations nightly for the next 19 days. Measured 2026-09-04: generations `2026-08-31` through `2026-09-03` held **0 entries under `wizard/`** against 87 in `2026-09-04`, and their mtimes (02:05-02:11) sat just after this job's 02:00 slot. Only the current night's generation ever survived, so retention was **1 day, not 14**. Fixed the same day by adding `/devvm-home/`. **Anything new written under `/mnt/backup/` needs its own exclude line here on the same commit** — that is the whole lesson from both incidents.

A third case on 2026-10-15: the autonomous upgrade run wrote its pre-upgrade dumps to `/mnt/backup/manual-upgrade-20261015/<item>/`, and the mirror run that finished at 23:28 UTC the same night deleted the whole directory. `scripts/nfs-mirror.sh` now excludes `/manual-upgrade-*/`, so any `manual-upgrade-<date>/` directory is left alone. Those directories are not pruned by any job; delete them by hand once the upgrade they guard is settled. The MySQL 8.4.8 dumps were re-taken from the read-only 8.4.8 server on 2026-10-16 after the exclude was deployed.
**Synology**: deliberately **NOT** appended to the incremental sync manifest — it never deletes, so daily multi-GB images would accumulate unbounded on Synology. Instead the **monthly offsite-sync full pass** mirrors all of `/mnt/backup` (including `vzdump/`) to Synology with `--delete`, bounded to local retention. So Copy 2 (sda) refreshes **weekly**; Copy 3 (Synology) refreshes **monthly**.
**Monitoring**: pushes `vzdump_last_run_timestamp` / `vzdump_last_status` / `vzdump_last_success_timestamp` to Pushgateway job `vzdump-backup`. The alerts `VzdumpBackupStale`, `VzdumpBackupNeverRun` and `VzdumpBackupFailing` were **removed on 2026-09-23**: with the job retired they could only report the retirement, and `VzdumpBackupStale` had started firing once the last image passed 8 days old.
**Restore**: on the PVE host, `qmrestore /mnt/backup/vzdump/vzdump-qemu-<vmid>-<ts>.vma.zst <vmid>` — restore to a spare VMID first if the original still exists, then swap disks; or use the PVE UI (add `/mnt/backup` as a dir storage with content=backup → Restore).

### T3 snapshots

Added 2026-11-11 for the disposable-devvm plan (`docs/plans/2026-11-11-disposable-devvm.md`):
T3 threads are one of the kept places, so their copy has to live off the VM.

All of a user's T3 state (threads and messages, `t3 project add` registrations, paired
devices and sessions) is one SQLite file, `~/.t3/userdata/statev2.sqlite`, on the devvm's
own disk. Three pieces carry it:

| Piece | Where | What it does |
|---|---|---|
| `t3-backup-state` | devvm, own timer, Sundays ~03:30 UTC + up to 20 min jitter (daily until 2026-12-05; a week-old copy is enough) | Online-backup-API copy per user (python3 `sqlite3` `backup(pages=-1)`: one read snapshot, page copy, no temp files; `VACUUM INTO` until 2026-12-01, when a 6.5 GB DB outgrew it, infra#234) → `/var/backups/t3-state/<user>/state-<YYYYMMDD-HHMMSS>.sqlite.gz`, keep 3 (6 until 2026-12-05). The copy is gzipped in the same run and the uncompressed file deleted, so the database is read once more for the gzip instead of a second night-time pass (until 2026-12-05 `devvm-cleanup` gzipped the previous copy, a second full read). The unit caps reads at 100 IOPS on `/` (`IOReadIOPSMax`), runs at idle IO priority, and the script timeout is 3 h. Skipped with a `backup SKIPPED` line (exit 1) when free space is below the source size plus 2 GiB (`T3_BACKUP_HEADROOM_MB`), so the copy cannot fill the root fs. Each copy is written as a hidden `.state-<ts>.partial` and renamed when complete, so no other tool sees a half-written snapshot (since 2026-11-14, after `devvm-cleanup` gzipped an unfinished copy on 2026-11-12 and left a truncated `state-20261112-034332.sqlite.gz`). Updates need no copy from here: T3's launcher takes its own database copy in `~/.t3/runtime` before each update (`docs/architecture/t3-user-service.md`) |
| `t3-state-pull` | PVE host, nightly chain, after daily-backup | pulls the newest 3 weekly snapshots per user to `/mnt/backup/t3-state/<user>/`, always stored as `.sqlite.gz` |
| `t3-restore-state` | devvm, `/usr/local/bin` | puts the newest snapshot back as the user's live database |
| `devvm-bootstrap` step 4c | a Terraform-built devvm's first boot | copies `/mnt/backup/t3-state` from the host back into `/var/backups/t3-state` before provisioning |

**What the pull takes.** Only `state-<ts>.sqlite[.gz]` files; any other name, journals
and `-wal`/`-shm` files are skipped. The devvm writes its daily
snapshots as `.gz` since 2026-12-05; an uncompressed `.sqlite` (an older box, or a hand
copy) is gzipped by the host before it is kept. A snapshot already on sda is not fetched again.
A file modified in the last 30 minutes is left for the next night, because the chain can
reach this step while `t3-backup-state` is still writing. Every file is
checked (SQLite header, or `gzip -t`) before it is kept. New files go into
`/mnt/backup/.changed-files`, so the same night's incremental sync to the Synology carries them; the
monthly full pass reaps pruned ones on the Synology. `nfs-mirror` excludes `/t3-state/`.

**Shrink guard.** Pruning holds, and the step fails, when the newest snapshot is under a
quarter of the size of the largest one kept. That is what a rebuilt devvm whose T3 state
was never restored would send: a fresh, nearly empty database that would push every real
generation out within three nights.

**Access.** Pull, like `devvm-home-backup`. The host key `/root/.ssh/id_devvm_t3_state`
is authorised on the devvm's root account pinned to
`command="/usr/bin/rrsync -ro /var/backups/t3-state",restrict`, so it reads that one
directory and nothing else. The authorisation is declared in `playbooks/devvm.yml`
(tag `t3-snapshot`); the public key text is Vault `secret/devvm-authorized-keys`, field
`root-t3-state-pull`, like the admin's keys, because this repo is publicly mirrored.
The snapshots hold live T3 session tokens, so the host keeps them root-only (0700/0600).

**Freshness.** Since 2026-12-05 the devvm writes a snapshot once a week, on Sundays at
~03:30 UTC, and the chain pulls it the next night. The newest copy off the VM is up to
~7.9 days old, so a rebuild loses at most about a week of T3 history; Viktor accepted that
on 2026-12-05. Alerts: `T3SnapshotOffVmStale` (newest snapshot of a user
older than 9 days, page; ancamilea is excluded by name because her copy is frozen on
purpose since she left the roster on 2026-08-17; there is no age cut-off, so a missed page
keeps firing) and `T3SnapshotPullNeverReported`
(no metric for 48 h, page). A failed run also shows as `NightlyChainStepFailed`.
Pushgateway job `t3-state-pull`.

**Not covered.** Only the database. `~/.t3/userdata/secrets/` (T3 cloud link keys and the
asset-signing key), `attachments/`, `settings.json` and `keybindings.json` are not in the
snapshot. On a rebuild T3 generates new keys and the user re-links T3 Cloud if they used it.
`devvm-home-backup` still copies all of `~/.t3` while it runs.

**Restore on a rebuilt devvm.** Automatic for a devvm built from `stacks/devvm`:

1. `scripts/devvm-bootstrap` puts up a hold file, `/var/lib/t3-restore/awaiting-snapshots`,
   before the playbook. The playbook enables the daily provisioning timer (it also fires 2 min after boot), which could
   otherwise start an empty T3 for each user before the snapshots are in.
2. After the playbook (step 4c) it reads Vault `secret/devvm-t3-seed` with its bootstrap
   token and copies `/mnt/backup/t3-state/` from the host into `/var/backups/t3-state/`.
   The fields are `private_key`, `public_key` and `known_hosts` (the host's key, so ssh
   checks it on first contact). On the host the key is pinned in root's
   `authorized_keys` to
   `command="/usr/bin/rrsync -ro /mnt/backup/t3-state",restrict,from="10.0.10.0/24"`,
   declared in `playbooks/pve-host.yml` (tag `t3-snapshot`). It can read that one
   directory and nothing else, and only from VLAN 10, where a new devvm arrives
   from with its own address since ADR-0049. `192.168.1.2`, OPNsense's SNAT
   address before that, left the list on 2026-12-23 (step 7 of
   `docs/plans/2026-12-15-sofia-network-simplification.md`).
   The key file lives in a root-only temp directory for the copy and is deleted after.
   `/var/backups/t3-state` is left root 0755. The per-user directories stay root 0700
   until that user's first nightly `t3-backup-state` takes them over.
3. On success it removes the hold. Provisioning (step 5) calls
   `t3-restore-state --if-missing <user>` before it installs or starts the user's T3
   (`t3code.service`), so each user's newest snapshot is their database from the first start.
4. If the copy fails, the build carries on and the status reads
   `ok (T3 held: snapshots not copied from the Proxmox host)`. While the hold is up,
   `--if-missing` exits 3 for a user with no snapshot and no database, and provisioning
   leaves that user's T3 stopped. Nobody gets an empty T3 that a later restore would have
   to move aside.

Copy by hand, after a failed step 4c or onto a box not built by `stacks/devvm`, from a
machine that holds the admin's SSH key. Archive the user directories, not `.`: the host's
`/mnt/backup/t3-state` is root 0700, and extracting `.` as root gives the target that mode,
which stops every weekly snapshot on the new box.

```bash
# 1. host -> new devvm, into the directory t3-restore-state reads
ssh root@192.168.1.127 'cd /mnt/backup/t3-state && tar -cf - --exclude=.incoming */' \
  | ssh wizard@<new-devvm> 'sudo install -d -m 0755 /var/backups/t3-state && sudo tar -C /var/backups/t3-state -xf - --no-same-owner'
# 2. release the hold, then run the provisioner, which restores and starts each serve
sudo rm -f /var/lib/t3-restore/awaiting-snapshots
sudo systemctl start t3-provision-users.service   # or wait for the timer
# 2b. a user whose serve already made an empty database: restore explicitly; the
#     empty database is kept beside it as statev2.sqlite.before-restore-<ts>
sudo t3-restore-state --dry-run --all
sudo t3-restore-state --all            # or: sudo t3-restore-state <user>
```

`t3-restore-state` picks the newest `state-<ts>.sqlite[.gz]` in `/var/backups/t3-state/<user>/`
(`--snapshot FILE` names another). Root decompresses it in `/var/lib/t3-restore` (root
0700) and checks it with `PRAGMA quick_check` before touching anything. Every step inside
the user's home runs as the user, so a symlink the user planted there reaches only what
they could write anyway. It stops a running `t3code.service` (`systemctl --user -M <user>@`), moves the live database and
its WAL aside, installs the snapshot as `statev2.sqlite` (mode 0600) and starts the serve
again. `--if-missing` does nothing for a user who has any T3 database. If the box ran a
night before the restore, its own nightly snapshot of the empty database is now the newest
file there: pass `--snapshot` with the pulled one, one user at a time (`--all` takes no
`--snapshot`).

**After a rebuild, on the host.** Nothing to do for the host key. The box that replaces
the devvm installs the live devvm's SSH host keys from Vault
`secret/workstation/devvm/ssh-host-keys` at first boot (`scripts/devvm-bootstrap` step
2b), so the line the host's `/root/.ssh/known_hosts` holds for 10.0.10.10 still matches
and the next night's `t3-state-pull` runs. Only if the bootstrap status ends
`(host keys not installed: ...)` does the box answer with a new key and the pull fail
(`NightlyChainStepFailed` pages); install the keys by hand as in
`docs/runbooks/devvm-drill.md`, "Building the real replacement", rather than trusting
the new key on the host.

**ancamilea.** Her snapshots are pulled and kept, but she left the roster on 2026-08-17,
so a rebuilt box has no account for her: provisioning and `--all` skip her. Her data is the
pre-0.1.0 `state.sqlite` schema (migration 40); `t3-restore-state` installs every snapshot
as `statev2.sqlite`, and whether T3 0.1.x accepts an old-schema file under that name has not
been tested. If she is added back, restore her with `sudo t3-restore-state ancamilea` and
check her threads; if T3 refuses the file, put it back as `~/.t3/userdata/state.sqlite`
instead so T3 runs its own import.

### Windows machine app data

Added 2026-12-23 (ADR-0056). The shared Windows machine at 192.168.1.230 holds app data that exists nowhere else: iVMS-4200, BabyWare, the users' files and app profiles. It is VM 301 (`WINSRV`) since 2026-12-29; VM 300's snapshots (host `WIN10Pro-DS32`, with the SQL Server databases, last one `1921c1bd` of 2026-12-29) stay in the same repository as their own group, which the prune's keep rules never empty. Restore steps and the path list: `docs/runbooks/vm300-restore.md`.

| Piece | Where | What it does |
|---|---|---|
| `\vm300\backup` | the Windows machine, scheduled task as SYSTEM, daily 04:30 Sofia time | `scripts/vm300/backup.ps1`: `restic backup --use-fs-snapshot` (VSS) of the paths in `backup-include.txt`. Writes `vm300_backup_*` to windows_exporter's textfile folder |
| `vm300-rest-server` | PVE host, `192.168.1.127:8443`, user `vm300-rest` | restic rest-server with `--append-only --private-repos`, TLS (self-signed, pinned on the machine) and a bcrypt htpasswd. The machine can add snapshots and cannot delete them (a forget gets HTTP 403) |
| `vm300-restic-prune` | PVE host, timer daily 10:00 UTC | `restic unlock` (removes only stale locks, which a restic killed on the machine leaves behind and which block prune's exclusive lock), then `forget --prune --keep-daily 7 --keep-weekly 4 --keep-monthly 12` with the repository password, then appends the repository files written in the last 25 h to `/mnt/backup/.changed-files` for offsite-sync Step 1, also when prune failed. Pushes `vm300_restic_prune_*` to the Pushgateway |

All of it is in Ansible: the VM side in `playbooks/vm300.yml`, the host side in `playbooks/pve-host.yml` (tag `vm300-backup`). `nfs-mirror` excludes `/vm300-restic/` and `/vm300-installers/`. Secrets: Vault `secret/vm300-backup`. The first run read 3.6 GiB and stored 1.27 GiB in 16 minutes.

### Layer 2: Weekly File-Level Backup (sda Backup Disk)

**Backup disk**: sda (1.1TB RAID1 SAS) → VG `backup` → LV `data` → ext4 → mounted at `/mnt/backup` on PVE host. Dedicated backup disk, independent of live storage.

**Script**: `/usr/local/bin/daily-backup` on PVE host (source: `infra/scripts/daily-backup.sh`, unit + timer alongside it). **Deploy is CI** — see "Deploying the PVE host scripts" below.
**Schedule**: Daily 05:00 via systemd timer
**Retention**: 4 weekly versions (weeks 0-3 via `--link-dest` hardlink dedup)

#### What Gets Backed Up

**1. PVC File Copies** (`/mnt/backup/pvc-data/<YYYY-WW>/`):
- Mount each LVM thin LV ro on PVE host → rsync files (not block) → unmount
- 62 PVCs covered (all except dbaas + monitoring)
- Organized as `/mnt/backup/pvc-data/<YYYY-WW>/<namespace>/<pvc-name>/`
- 4 weekly versions with `--link-dest` hardlink dedup (unchanged files share inodes)
- Each volume's rsync has a 30-minute timeout. A volume that times out is copied once more, and the second rsync skips what the first one wrote (2026-12-08, after `nextcloud/nextcloud-data-encrypted`, normally 3-4 minutes, hit the limit once). Only a second timeout counts the volume as failed.
- **Skipped** (2026-12-05), because their own job writes a restorable copy that reaches the Synology: `immich/immich-postgresql-data-encrypted` (`immich/postgresql-backup` dumps), `rybbit/rybbit-clickhouse-data-proxmox` (`rybbit/clickhouse-backup`), `garage/garage-data-encrypted` and, since 2026-12-28, `garage/garage-meta-encrypted` (`garage/garage-backup`; the metadata indexes data blocks that no off-host copy holds, so it restores nothing alone), `claude-sessions/claude-sessions-data-encrypted` (`claude-sessions/clickhouse-backup`), `mailserver/mailserver-data-encrypted` (`mailserver/mailserver-backup`). Also skipped: `nextcloud/nextcloud-data-proxmox` (orphaned) and `repowise/repowise-workspace` (regenerable). Since 2026-12-28, volumes that are a second copy of data another backup covers: `vault/audit-vault-{0,1,2}` (the `audit-tail` sidecar ships every audit line to Loki, `{job="vault/audit-tail"}`, 26 weeks; `vault-audit-rotate` archives the log to `/srv/nfs/vault-backup/audit/`, 30 days), `vault/data-vault-1` and `data-vault-2` (Raft followers of `data-vault-0`, which stays; `vault-raft-backup` snapshots), `technitium/technitium-{secondary,tertiary}-config-encrypted` (replicas: zones by catalog zone and AXFR from the primary, settings by the `technitium-config` Job; the primary's volume stays) and `chrome-service/chrome-service-profile-encrypted` (`chrome-service/chrome-service-backup`, 14 daily `--link-dest` generations in `/srv/nfs/chrome-service-backup/`). The list is `scripts/pvc-backup-policy.sh`, shared with `lvm-pvc-snapshot`, with the covering job named on each entry. Since 2026-12-29 only Garage's two volumes keep their LVM snapshots; the others get none (Layer 1). `nextcloud-data-proxmox` and `repowise-workspace` left the list that day: their PVs no longer exist.
- **Left out of a volume** (`pvc_rsync_filters` in `daily-backup.sh`, since 2026-12-28): Nextcloud's `html/` (app code the image reinstalls), `custom_apps/` (apps from the app store, which `occ app:install` downloads again; `eurooffice` and `office_hosts` are mounted from an image and a ConfigMap, so they need no install) and `data/appdata_*/preview/` (thumbnails). They were 11,286 + 136k of the volume's 155k files. This copy is Nextcloud's only file backup: the Sunday `nextcloud-backup` CronJob, which copied the same files to `/srv/nfs/nextcloud-backup/`, was retired on 2026-12-28. Since 2026-12-30 also Paperless's search index, `index/` of `paperless-ngx/paperless-ngx-data-encrypted`, which `document_index reindex` rebuilds from the database (its merges rewrote 0.51 GB one night).
- **Encrypted snapshots** are opened read-write, so the read-only mount replays the ext4 journal, as for the unencrypted ones. Until 2026-12-28 they were opened `--readonly` and mounted `noload`, and a file written just before the snapshot could be unreadable (Redis's `acl/users.acl`, a partial copy on 5 nights).
- **Sync manifest**: only the files rsync wrote (`--out-format`, items `>f`, `hf`, `cL`; the 11-character `%i` field is skipped by width, because an unchanged hard link prints `hf` and 9 spaces) and the fresh SQLite exports go to `/mnt/backup/.changed-files`, about 2.5k lines a night. The first run of a week no longer sets `/mnt/backup/.force-full-sync`: offsite-sync links the new week on the Synology itself (see "New week" below).

- **Redis's append-only log is compacted first** (since 2026-12-30): `lvm-pvc-snapshot` starts the suspended CronJob `redis/redis-aof-compact` (`stacks/redis/modules/redis/compact_aof.sh`, `BGREWRITEAOF` as the ACL user `backup`) and waits up to 120 s before it takes the snapshots. By midnight the log's incr file holds a day of writes (466 MB against a 32 MB base on 2026-12-30), which daily-backup copied whole. A compaction that fails or times out only makes that night's copy bigger; the run logs a warning and snapshots anyway. The log itself stays in the copy: with `appendonly yes` and no `appendonlydir/`, Redis starts empty and ignores `dump.rdb`.

**2. SQLite exports** (in place in `pvc-data`, since 2026-12-30):
- Detects SQLite databases in PVC snapshots via magic number check (`SQLite format 3`)
- Opens each database with `?mode=ro`, plus `&immutable=1` when no `-wal` or `-journal` is beside it (a closed WAL-mode database otherwise needs a `-shm` the read-only snapshot cannot hold), and runs `VACUUM INTO`. If that fails, copies the `.db` with its `-wal` and `-journal`, replays them in the copy and folds them in with `journal_mode=DELETE` (method `raw+wal`)
- Each copy is built in `<dest>.partial` and replaces the last copy only after `PRAGMA quick_check` passes. It runs before the volume's rsync and takes the raw database's place in `pvc-data/<week>/<ns>/<pvc>/`, with the raw file's owner and mode; rsync filter rules keep rsync off it (`H` on the sender, `P` on the receiver) and leave out the raw `-wal`, `-shm` and `-journal`. So a restore of the volume's folder restores a checked database. Until 2026-12-30 the export went to `sqlite-backup/<week>/` and `pvc-data` held the raw files too: the same database twice, 0.24 GB a night. `sqlite-backup/<week>/` folders from before then stay until `pvc-data` drops the same week
- A database with no checked export gets no filter rules: rsync copies its raw files as before, the error text is logged, and the run fails
- Covers the SQLite files to depth 3 of every copied PVC, except the databases of a Chromium profile (`chromium-data/`, `Default/`, `first_party_sets.db`, `.pki/nssdb/` in the `proxy/proxy-profile-*`, `chrome-emo` and `chrome-service` volumes): a browser profile is restored whole from `pvc-data`
- **Exported once per change** (since 2026-12-28): `pvc-data/<week>/.sqlite-exported` (`sqlite-backup/<week>/.exported` until 2026-12-30) records each export with the size and modification time of the `.db`, `-wal` and `-journal` it read. A database whose files are the same on the next night's snapshot is not exported again that week. The week's folder starts empty, so the first run of a week exports every database. Until then every database was exported every night: 54 exports, 436 MB, of which 166-291 MB came from volumes where rsync wrote 0 bytes

**3. OPNsense Backup** (`/mnt/backup/opnsense/`, ADR-0038):
- `scp root@10.0.20.1:/conf/config.xml` to `config-<date>.xml`; root on the PVE host logs in with the Ed25519 key `/root/.ssh/id_opnsense_backup` (`OPNSENSE_SSH_KEY`, `IdentitiesOnly=yes`), authorized by `playbooks/opnsense.yml --tags users`
- The newest 14 copies are kept
- The configuration source is also in git (`playbooks/files/opnsense/*.yml`), so this copy is for a fast restore of the exact running state
- Replaced the pfSense step, which took config.xml via the API plus a weekly filesystem tar, at the 2026-11-10 cutover. The last pfSense backups in `/mnt/backup/pfsense/` were deleted on 2026-11-22. pfSense VM 101 was destroyed on 2026-12-15; its last `config.xml` and `/cf/conf` tree are in `/mnt/backup/routers/pfsense-vm101/` (copied to the Synology with the router backups). `nfs-mirror` protects `/opnsense/` since 2026-11-22: before that its nightly `--delete` removed all but the newest copy, so sda held 1 copy, not 14

**Site-router config backups** (`router-config-backup`, separate from daily-backup):
- **Script**: `/usr/local/bin/router-config-backup` on the PVE host (source `infra/scripts/router-config-backup.sh`, unit + timer alongside). Deploy is CI, like the others (see "Deploying the PVE host scripts").
- **Schedule**: weekly, Sunday 04:30 EET, on its own timer, `Persistent=true`. It is light (one small archive per router) and not part of the nightly chain; if it lands after that night's offsite-sync, the next night ships it.
- **What**: each router in `ROUTERS` (today `mladost3-openwrt=root@10.3.2.7` over the site-to-site tunnel, and `flint-sofia=root@192.168.1.1`, the Sofia home router and perimeter firewall, on the PVE host's own LAN) streams `sysupgrade -k -b -`, the standard OpenWrt config backup with the installed-package list (`etc/backup/installed_packages.txt`), into `/mnt/backup/routers/<name>/backup-<name>-<YYYYMMDD>.tar.gz` (mode 0600: the archives hold WireGuard private keys and root password hashes). An archive is kept only if it is valid gzip and contains `etc/config/network`.
- **Synology**: each new archive is appended to `/mnt/backup/.changed-files`, so the next daily offsite-sync copies just that file to `Synology:/Backup/Viki/pve-backup/routers/`; the monthly full pass mirrors the folder too.
- **Retention**: 8 per router on sda (about two months), plus the Synology's daily snapshots of the Backup share.
- **Auth**: dedicated key `/root/.ssh/id_router_backup` on the PVE host. On the router it is pinned in `/etc/dropbear/authorized_keys` as `command="sysupgrade -k -b - 2>/dev/null",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty`, so it can only produce a backup (verified: asking it to run `id; cat /etc/shadow` returns the backup stream instead). Mladost 3's tunnel firewall rule admits the PVE host (`192.168.1.127`) next to 10.0.0.0/8. On the Flint, `scripts/sofia-flint/provision.sh` pins the key and records the Flint's host key in the PVE host's `known_hosts`.
- **Adding a router**: authorize the key with the same pinned line, allow 192.168.1.127 to its SSH port, and append `name=root@<tunnel-ip>` to `ROUTERS` in the script.
- **Monitoring**: Pushgateway job `router-config-backup`, one `instance` per router, `backup_last_status` / `backup_last_success_timestamp` / `backup_last_bytes`, pushed on success and failure. Alerts `RouterConfigBackupStale` (>9d) and `RouterConfigBackupFailing`.
- **Restore**: copy the archive to the router and `sysupgrade -r <file>`; on a fresh firmware, install the packages in `etc/backup/installed_packages.txt` from the archive. Mladost 3 also has a one-time full snapshot (raw flash, the stick's files, a ready stick image, firmware with the packages built in) in `/mnt/backup/routers/mladost3-openwrt/full-20261127/`; steps in `docs/runbooks/mladost3-router-restore.md`.

**4. PVE Config** (`/mnt/backup/pve-config/`):
- `/etc/pve/` (cluster config, VM definitions)
- `/usr/local/bin/` (custom scripts)
- `/etc/systemd/system/` (timers)
- Single copy (no rotation)

**Snapshot inventory** (since 2026-12-27): `lvm-pvc-snapshot` writes `/var/lib/lvm-pvc-snapshot/inventory`, renamed into place whole, with one line per PVC volume it meant to snapshot: `snap`, `failed` or `nospace`, and an `end <count>` line. daily-backup copies exactly the `snap` volumes it lists. A `failed` or `nospace` volume is counted as missing: its earlier copies stay and the run fails. A missing, cut-short or malformed inventory, or one older than 20 h (`DAILY_BACKUP_SNAP_MAX_AGE`), copies nothing and fails the run. Before, daily-backup took each origin's newest snapshot, so a volume the snapshot run skipped was copied silently from an older run. Any new PVC LV matching `vm-*-pvc-*` is still included automatically, through the inventory.

**rsync exit 23** (partial transfer) now counts the volume as partial and fails the run; the files rsync could not read keep their earlier copy.

**Snapshot Pruning**: Deletes LVM snapshots older than 7 days (safety net for snapshots that outlive `lvm-pvc-snapshot` timer).

**Monitoring**: Pushes `daily_backup_last_run_timestamp`, `daily_backup_last_status`, and `daily_backup_bytes_synced` to Pushgateway (job `daily-backup`). Since 2026-12-27 `daily_backup_bytes_synced` is the bytes this run wrote (rsync's literal data plus the SQLite exports), not `du -sb` of the week's folder, which is capacity used, not work done. Also pushed: `daily_backup_duration_seconds`, `daily_backup_rsync_bytes`, `daily_backup_sqlite_bytes`, `daily_backup_pvc_{ok,partial,failed,missing}`, `daily_backup_sqlite_{ok,raw_wal,unchanged,failed}`. Alerts: `WeeklyBackupStale` (>9d on `daily_backup_last_run_timestamp`), `WeeklyBackupFailing` (`daily_backup_last_status != 0`). The metric is pushed both on clean exit AND from a `trap TERM INT` handler — a 2026-04-30 → 2026-05-09 silent-failure incident traced to systemd SIGTERMing the script before it reached its final push, leaving the alert blind.

### Layer 2b: Application-Level Backups

K8s CronJobs run inside the cluster, dumping database/state to NFS-exported backup directories. Each service writes to `/srv/nfs/<service>-backup/` (some legacy paths still use `/mnt/main/<service>-backup/`).

**Why needed**: LVM snapshots capture block-level state, but:
- Cannot restore individual databases from a PostgreSQL snapshot
- Proxmox CSI LVs are opaque raw block devices
- Need point-in-time recovery for specific apps without full LVM rollback

**Daily backups (00:00-00:30)**:
- **PostgreSQL** (`postgresql-backup`, weekly: the nightly chain's Sunday run since 2026-12-28): `pg_dumpall --globals-only` to `globals_*.sql.gz`, then `pg_dump -Fc --compress=zstd:1` of each database to `/mnt/main/postgresql-backup/per-db/<dbname>/dump_*.dump`. Each file is written as `<name>.part` and renamed when complete, so nfs-mirror, which skips `*.part` there, never copies a dump still being written; a `.part` over a day old is deleted at rotation. Cloud's Project databases (`p_*`) go to `cloud-per-db/<dbname>/` beside it, and Cloud's on-demand dumps to `cloud-manual/<dbname>/`; Cloud's backup Jobs mount only those two (docs/runbooks/cloud.md). Single-database restore via `pg_restore -d <db> --clean --if-exists`; whole-cluster restore is globals then each database. Since 2026-12-28 the `technitium` dump leaves out the rows of `dns_logs` (`--exclude-table-data`) and keeps its definition: the table is a one-day UNLOGGED query log, ClickHouse `netsec.technitium` holds every lookup (ADR-0062), and reading it was most of that database's dump. No Postgres backup holds those rows, because an UNLOGGED table is not in the WAL archive or the base backups either. 28-day rotation, four weekly dumps; the WAL archive covers the days between. Since 2026-12-27 a database's dumps are pruned only on a run where it dumped well, so a failed or empty dump never removes its last good one; a directory whose database is gone is pruned as before, unless the database list came back empty. A per-db dump must start with the `PGDMP` signature and be non-empty, and a failed or empty globals dump fails the job before rotation. Until 2026-11-03 a full `pg_dumpall` and a separate per-db job (00:15) each read every database.
- **PostgreSQL WAL archive** (since 2026-12-26, continuous): the CloudNativePG Barman Cloud plugin (`stacks/cnpg`) archives every WAL segment of `pg-cluster-v18` to the Garage bucket `pg-cluster-v18-wal` (at least every 5 minutes, `archive_timeout`), and takes a base backup on a standby every Wednesday 13:00 UTC; a restore replays WAL from that base across failovers and switchovers. Retention 14 days, so any second of the last 14 days can be restored. `garage-backup` copies the bucket to `/srv/nfs/cloud-buckets/current/pg-cluster-v18-wal` in the nightly chain, and from there it reaches sda and the Synology. CronJob `pg-restore-test` restores from that copy every Thursday and checks the result. Since 2026-12-28 the dumps run weekly (`docs/plans/2026-12-26-postgres-wal-archive.md`, step 8, brought forward by Viktor after one passing test). Runbook: `docs/runbooks/restore-postgresql.md`, "Point-in-time restore".
- Immich's Postgres also archives its WAL continuously to `/srv/nfs/immich/postgresql-wal/` (since 2026-12-27), with a base every Thursday in `/srv/nfs/immich/postgresql-base/`. offsite-sync Step 2 copies both folders whole every night (leg `immich_pg_archive`), not only what the change log lists, then counts segments missing on the Synology (`offsite_immich_wal_missing_segments`, alert `ImmichWalOffsiteGap`). With the weekly base backup and restore test of `docs/plans/2026-12-27-mysql-immich-delta-backups.md` it covers the days between the weekly `pg_dumpall` (weekly since 2026-12-28). Details: `docs/agents/storage-backup.md`.
- The PostgreSQL job above and Immich's `postgresql-backup` (00:00, `pg_dumpall` of `immich-postgresql`) run on `docker.io/library/postgres:16.15-trixie`, so the client stays on PostgreSQL 16 like `pg-cluster`. Each job pushes `backup_last_success_timestamp` to the Pushgateway (jobs `postgresql-backup`, `postgresql-backup-per-db`, `immich-postgresql-backup`) with Perl's core `HTTP::Tiny`, because the image has no curl or wget. Until 2026-10-10 the jobs ran `postgres:16.4-bullseye` and installed curl at run time; that step failed once `bullseye-pgdg` left `apt.postgresql.org`, so the dumps kept succeeding while the timestamp stopped updating around 2026-09-06. The push result is logged as `pushgateway: <status>`.
- **MySQL** (`mysql-backup`, 00:30): users and grants to `grants_*.sql.gz`, then `mysqldump --single-transaction --routines --events` of each database to `/mnt/main/mysql-backup/per-db/<dbname>/dump_*.sql.gz`, each written as `<name>.part` and renamed when complete, as for PostgreSQL. 14-day rotation. Until 2026-11-03 a full `--all-databases` dump and a separate per-db job (00:45) each read every database.
- **ClickHouse** (rybbit, 01:10): CronJob `clickhouse-backup` writes schema plus Native-format rows per table to `/srv/nfs/clickhouse-backup/<yyyymmdd-hhmm>/`, after restoring the dump into `clickhouse-local` to check it. `session_replay_events` is dumped by UTC day into a shared store, `/srv/nfs/clickhouse-backup/chunks/`, and a day already stored is reused, so a night writes only the days that changed (infra#215). 14-day rotation; chunks no retained run lists are deleted. Runbook: `docs/runbooks/restore-clickhouse.md`.
- **ClickHouse** (claude-sessions, nightly chain ~00:01): CronJob `clickhouse-backup` runs `files/snapshot.sh` (since 2026-12-27, ADR-0063 amendment): Altinity `clickhouse-backup create` freezes every table of `claude`, `langfuse` and `netsec` on the server's own volume, and the job writes `/srv/nfs/claude-sessions-backup/snap-<yyyymmdd-hhmmss>/`, one tar per data part plus `metadata.tar`. A part tar the previous snapshot already holds becomes a hard link to it, so a night writes only the parts made since the night before, and each snapshot is complete on its own: no chains, any snapshot can be deleted alone. The job runs on the ClickHouse node with the data volume mounted (pod affinity), and tar sleeps a second after each 8 MiB, so it writes under 8 MiB/s to sdc. Kept 35 days, each snapshot on its own; `keep-*` is never expired. The native `full-*`/`incr-*` chains written before the switch expire by their chain rule, the last about 2027-01-31. nfs-mirror and offsite-sync copy with `-H`, so sda and the Synology keep the links. Runbook: `docs/runbooks/restore-claude-sessions.md`.
- **Dolt** (beads-server, nightly chain on Sundays, `nightly-chain=sunday`): CronJob `dolt-backup` writes a mysqldump per database to `/srv/nfs/dolt-backup/<yyyymmdd-hhmm>/`, after restoring it into a scratch Dolt directory to check it. Current rows only, no commit history. Weekly since 2026-12-28, because the nightly history backup below also restores the current rows; 28-day rotation keeps 4 dumps. Runbook: `docs/runbooks/restore-dolt.md`.
- **Dolt history** (beads-server, nightly chain every night): CronJob `dolt-history-backup` copies each database's store from the `dolt-data` PVC (mounted read-only by a co-located pod; manifest first, chunk journal last), checks the copy with `dolt fsck`, runs `dolt backup sync-url` from the copy, and writes `<db>.tar` to `/srv/nfs/dolt-backup/history/<yyyymmdd-hhmm>/` after restoring it with `dolt backup restore` and comparing commit and branch counts. Keeps commit history, branches, tags and working sets; the live server only answers two count queries. Keeps the newest 14 runs. The Renovate rails run it before a Dolt bump. Runbook: `docs/runbooks/restore-dolt.md`.

**Daily backups (Sunday 01:00-04:00)**:
- **etcd** (nightly chain, not Sunday): CronJob `default/backup-etcd` runs `etcdctl snapshot save` into a memory-backed `emptyDir`, pipes it through gzip into age, encrypted to the offline recipient in `state/age-recipient.txt` (the one the `terraform_state` dump uses), and writes `/srv/nfs/etcd-backup/etcd-snapshot-<UTC ts>.db.gz.age`, under a hidden `.part` name until it is complete. gzip comes first because age output does not compress: a 481 MB snapshot is 165 MB on NFS, against 503 MB with age alone (the 26 GB folder of 2026-12-26 shrinks to about 5 GB as old files age out). The API server has no encryption provider, so a snapshot holds every Secret in plain text; since 2026-12-26 no plaintext snapshot reaches NFS, sda or the Synology. The plaintext `etcd-snapshot-*.db` files from before that day, and the age-only `etcd-snapshot-*.db.age` of 2026-12-26, age out under the same retention: 7 days since 2026-12-28 (30 before), pruned by the job itself after each snapshot (`find -mtime +6`). Critical for cluster recovery; runbook `docs/runbooks/restore-etcd.md`.
- **Vaultwarden**: See "Vaultwarden Enhanced Protection" below. 30-day retention.
- **Vault** (nightly chain, Sundays only): CronJob `vault/vault-raft-backup`, annotated `backup.viktorbarzin.me/nightly-chain=sunday` (its own schedule is suspended), runs `vault operator raft snapshot save /backup/vault-raft-$(date +%Y%m%d-%H%M%S).db` onto the NFS share `192.168.1.127:/srv/nfs/vault-backup` (PVC `vault-backup-host`). 30-day retention. Runbook `docs/runbooks/restore-vault.md`; `docs/runbooks/recovery-drill.md` restores the newest snapshot on a throwaway VM.
- **Redis**: `redis-cli BGSAVE` then copy RDB file. 30-day retention.

### Vaultwarden Enhanced Protection

Vaultwarden stores sensitive password vault data in SQLite on a proxmox-lvm volume. Extra safeguards prevent corruption:

**Every 6 hours** (task `backup` of the Loop in the vaultwarden pod, script in ConfigMap `vaultwarden-backup-script`; ADR-0069, `docs/agents/loops.md`):
1. `sqlite3 .backup` of the live database into `/backup/YYYY_MM_DD_HH_MM/db.sqlite3` (NFS `/srv/nfs/vaultwarden-backup`)
2. Run `PRAGMA integrity_check` on that fresh copy, not on the live database, and push `vaultwarden_sqlite_integrity_ok` (1 or 0) and `vaultwarden_sqlite_integrity_check_timestamp` to Pushgateway job `vaultwarden-integrity`
3. If the check fails → remove the copy and fail the run (VaultwardenSQLiteCorrupt, LoopTaskFailing)
4. Copy RSA keys, attachments, sends folder, config.json
5. Rotate backups older than 30 days
6. Push `backup_last_success_timestamp` and the IO stats to Pushgateway job `vaultwarden-backup` (VaultwardenBackupStale, VaultwardenBackupNeverSucceeded)

A database corrupted since the last run shows up in the next copy, so corruption is found within 6 hours, and no copy that fails the check is kept. Run it now: `kubectl -n vaultwarden exec deploy/vaultwarden -c loop -- sh /scripts/backup.sh`.

The maintenance window's Twin leaves the Loop out (spec 005 **twin.no-loop**), so the NFS backup volume does not keep Vaultwarden in Sofia; no backup runs while a window is open.

### Layer 3: On-site copy on the Synology NAS

**Script**: `/usr/local/bin/offsite-sync-backup` on PVE host (source: `infra/scripts/offsite-sync-backup.sh`, unit + timer alongside it). **Deploy is CI** — see "Deploying the PVE host scripts" below.
**Schedule**: last step of the nightly chain (see the 2026-11-10 note at the top); its own timer is disabled

Two-step sync to the Synology:

#### Step 1: sda to Synology pve-backup/

**Method**: `rsync` from `/mnt/backup/` to `synology.viktorbarzin.lan:/Backup/Viki/pve-backup/`
**Content**: PVC snapshots (`pvc-data/`), OPNsense backups, PVE config, SQLite backups, **plus the nfs-mirror output** (anca-elements + ~30 critical NFS subtrees) — see Layer 3a. After consolidation, sda is the single source for the bulk of Synology's payload.

**Modes**:
- **Incremental** (default): `rsync -rltH --force --files-from=/mnt/backup/.changed-files`. The list is what nfs-mirror, daily-backup, t3-state-pull and router-config-backup wrote since the last successful run; it is emptied only after a successful run. It does not carry deletions. `-H` links two paths only when both are in the list, so for each new hard link nfs-mirror lists the first path of its group too (Layer 3a). Before the pass, under the manifest lock, the list is cleaned: a line whose path is not on sda (a week pruned while a failed night kept the list) is dropped, because rsync fails the whole run (code 23) on it and the kept list would fail every night after. `--force` lets rsync remove a Synology directory that sda has replaced with a symlink or file; without it rsync refuses a non-empty directory ("could not make way for new symlink"), exits 23, and the kept list fails every night until the monthly `--delete` walk (seen 2026-12-20).
- **Full** `rsync -rltH --delete` of all of `/mnt/backup`: once per calendar month, and on any night that finds `/mnt/backup/.force-full-sync`. The monthly walk is due until one succeeds that month: `/var/lib/offsite-sync-backup/full-month.sda` holds the month (`YYYY-MM`) of the last successful full walk, and is written only after one, so a failed walk runs again the next night, on any day of the month (a missing file means due). The flag is set by daily-backup when the list passes 500k lines, by nfs-mirror after an interrupted run, by a mirror batch whose link donor expired, and by the new-week step below when it cannot link; it is removed only after a successful full walk. Until 2026-12-28 every night of days 1-7 walked everything (42-51 min each), and so did the first night of every week.
- **New week** (since 2026-12-28): daily-backup's first run of a week starts `pvc-data/<YYYY-WW>/` with `rsync --link-dest`, so the unchanged files are hard links into last week's folder and only what it wrote is in the list. When the newest `pvc-data` week on sda is missing on the Synology, offsite-sync first links it there to the Synology's own copy of last week: `cp -al <last> <new>.prelink && mv -T <new>.prelink <new>` over SSH, all on the Synology (GNU coreutils 8.30, DSM). The temporary name means a killed run leaves no half-linked week; the next night removes it and links again. The incremental pass then sends what changed. Before this, that night walked everything with `-H` to rebuild the links (2,205 s over 3.12M entries on 2026-12-28, for 28k files sent). The link is skipped, and the night walks everything instead, when the Synology has no copy of last week, when the list still names files of last week (a failed night left the Synology's copy stale), when the Synology's `pvc-data` cannot be listed, or when `cp` fails. The time is the `prelink` leg in the `offsite_sync_leg_*` metrics. **Scope**: a file deleted from a volume during the week, and a week that daily-backup prunes from sda, stay on the Synology until the next monthly full walk. That holds up to about four extra weeks of changed files there at the end of a month; `offsite_dest_available_bytes` and its alerts watch the space.
- **Cloud bucket dated directories** (since 2026-12-05): before either mode, each `cloud-buckets/<YYYY-MM-DD>/` that the Synology does not have yet is filled with hard links to the Synology's `current/` copies (`rsync --link-dest=../current`). `garage-backup` moves the objects it overwrites or deletes into that directory, so without this step rsync sent every one of them again. nfs-mirror does the same on sda.

**Destination**: `Synology/Backup/Viki/pve-backup/`:
- `pvc-data/<YYYY-WW>/` — 4 weekly PVC file backups
- `sqlite-backup/` — SQLite exports until 2026-12-30 (since then in `pvc-data/`); emptied as their weeks age out
- `opnsense/`: the newest 14 OPNsense `config.xml` copies; `pfsense/` holds the last pfSense backups
- `pve-config/` — latest PVE config
- `anca-elements/`, `mysql/`, `postgresql/`, `nextcloud/`, `health/`, `<other critical NFS dirs>/` — from nfs-mirror (Layer 3a)

#### Step 2: sda-bypass NFS to Synology nfs/ + nfs-ssd/ (inotify change-tracked, FILTERED)

**Role**: Carries the single path that bypasses sda — `/srv/nfs/immich/` (1.5 T, doesn't fit on sda). Plus the full `/srv/nfs-ssd/` (immich-ML + ollama + llamacpp; the SSD has no sda-mirror leg). Everything else under `/srv/nfs/` rides leg 1.

**Method**: `rsync --files-from /mnt/backup/.nfs-changes.log` with regex filter `^/srv/nfs/immich/`. The monthly full sync uses `--include='/immich/***' --exclude='*'` for the HDD leg, and a plain `--delete` for the SSD leg.

**Change tracking**: `nfs-change-tracker.service` (systemd, inotifywait) on PVE host watches `/srv/nfs` and `/srv/nfs-ssd` continuously. Changed file paths are logged to `/mnt/backup/.nfs-changes.log`. The log has two readers, nfs-mirror and Step 2, and one taker: `/usr/local/bin/nfs-changes-take` (`scripts/nfs-changes-take.sh`, since 2026-12-26). Under a lock it moves the log's lines out, appends every line to `/var/lib/offsite-sync-backup/nfs-changes.pending`, and adds each changed top-level `/srv/nfs` tree to `/var/lib/nfs-mirror/changed-trees`. Both scripts run it, so the first one to run cannot take lines the other still needs. Step 2 then transfers only the changed files matching the bypass regex. The pending file is deleted only after Step 2 succeeds, so a failed night's entries are tried again the next night (before 2026-12-05 they were dropped). Incremental syncs complete in seconds.

**Monthly full sync**: once per calendar month, runs `rsync --delete` with the immich-only include list on both legs. It is due until both legs succeed in the same night that month (`/var/lib/offsite-sync-backup/full-month.nfs`, as for Step 1); until 2026-12-28 it ran every night of days 1-7. The `--delete` pass also reaps any stale Synology `/Viki/nfs/<dir>/` from the broader pre-2026-05-26 bypass list (ollama, audiblez, ebook2audiobook, *-backup, frigate, prometheus, loki, temp, alertmanager).

**`/srv/nfs/anca-elements/` history**: had its own dedicated Synology exclusion line earlier in 2026-05-24 because the original Synology source (`/volume1/Backup/Anca/Elements`) was being preserved while we moved canonical to PVE. After the original was deleted (same day), anca-elements joined the broader "NOT bypassing sda" category and is covered by Step 1 via `nfs-mirror`.

**Layer 3a: NFS local mirror on sda (3-2-1 second copy)**: `/usr/local/bin/nfs-mirror` rsyncs `/srv/nfs/` → `/mnt/backup/<service>/` every night as a step of the nightly chain (daily since 2026-05-26, which cut non-CronJob app-data RPO from 7d to ~24h). Single rsync invocation, single destination.

**Two modes** (since 2026-12-26). On 2026-12-25 a full pass took 31.5 min: rsync walked 1,756,271 entries (426k directories) on the two HDDs to copy about 8-9k files (15.7 GB). The walk is the cost, not the copy.

- **Incremental** (most nights): rsync walks only the top-level trees of `/srv/nfs` that `nfs-change-tracker` saw change since the last successful run, about 35 of 132 on a given day. nfs-mirror runs `nfs-changes-take --claim-trees`, which moves `/var/lib/nfs-mirror/changed-trees` into `claimed-trees`; each claimed tree becomes a source `/srv/nfs/./<tree>` under `--relative`. Paths, root-anchored excludes and the manifest lines are the same as in a full walk, and `--delete` reaches only inside the listed trees: an unlisted tree, a file at the `/mnt/backup` root and the excluded receiver directories (`/pvc-data/`, `/vzdump/`, ...) are not touched (checked on rsync 3.2.8 and the host's 3.5.0, and in `scripts/nfs-mirror-incremental.test.sh`). `claimed-trees` is removed only after a successful run, so a failed night's trees come back the next night. The unit is a tree, not a file, on purpose: the tracker ignores `*-wal`/`-shm`/`-journal` files, and files written into a new directory before inotify watches it are missed, but both still mark their tree. A claimed tree that is gone from `/srv/nfs` is skipped.
- **Full walk**: the whole of `/srv/nfs`, as every night before 2026-12-26. Runs on Sunday (host local time), with `nfs-mirror --full`, when `/var/lib/nfs-mirror/last-success` is missing or unreadable, when the change log cannot be taken, and when `nfs-change-tracker` is not running or started after the last successful run (a reboot or a crash leaves a gap the log does not cover). It picks up whatever inotify missed and removes the copy of a tree deleted from `/srv/nfs`.

The skip-list (in `nfs-mirror.sh` `EXCLUDES`) is intentionally minimal:

- **immich** (1.5 T) — too big for sda; ships sdc → Synology direct (leg 2)
- **frigate** (camera ring buffer) — intentionally NOT backed up
- **temp** (scratch) — intentionally NOT backed up
- **anca-elements** (legacy) — now in Immich; `/mnt/backup/anca-elements` deleted 2026-05-26
- **poison-fountain/cache** (2026-12-26) — filler the poison-fountain CronJob refills; the 580M copies on sda and the Synology were deleted by hand, since an exclude does not remove what is already there
- **servarr/lidarr/music** and **servarr/lidarr/soulseek** (2026-12-28) — Lidarr's library and soulseek downloads, re-downloadable (Viktor's call). Lidarr's database, config and `Backups/` are still mirrored. The copies already on sda (5,375 MiB and 1,653 MiB) and the Synology stay until deleted by hand
- **/srv/nfs-ssd** entirely — its three dirs (immich-ML, ollama, llamacpp) all ship direct to Synology nfs-ssd/

Everything else under `/srv/nfs/` — nextcloud, health, audiobookshelf, servarr, technitium, ollama (HDD), audiblez, ebook2audiobook, every `*-backup` CronJob output, … — lands at `/mnt/backup/<svc>/`. Mirror size ≈ 400 GB post-2026-05-26 (was ~900 GB with anca-elements).

**Sync manifest** (since 2026-12-05): nfs-mirror runs its rsync with `--out-format='%i %n%L'` and appends to `/mnt/backup/.changed-files` the paths of its `>f` (new or changed file), `cL` (symlink) and `hf`/`hL` (new hard link) lines. rsync prints a new hard link as `<path> => <first path of its group>`, and both paths are listed. offsite-sync Step 1's `rsync -H --files-from` then sees the group's first path, which is already on the Synology and unchanged, and makes the new path a hard link to it instead of a full copy. A new `cloud-buckets/<YYYY-MM-DD>/` is listed whole, because rsync does not itemize the files it linked from `--link-dest`. The list is written even when rsync fails. Before, the list was `find /mnt/backup -cnewer <stamp>`: making a hard link changes the inode's ctime, so find listed every path of each file that gained a link. `chrome-service-backup` keeps its generations as `rsync --link-dest` hard links, and each new generation put every unchanged file of every generation in the list. `scripts/nfs-mirror.test.sh` checks that a Synology fed only by the list matches sda, hard links included.

Pushes `nfs_mirror_last_run_timestamp` + `nfs_mirror_last_status` + `nfs_mirror_bytes` + `nfs_mirror_full_walk` (1 or 0) + `nfs_mirror_trees` (trees walked in incremental mode) to Pushgateway. Alerts: `NfsMirrorStale` (>16d), `NfsMirrorFailing` (status != 0). `rsync -rlt --delete -H -8 --no-perms --no-owner --no-group`; idempotent. Nice=10, IOSchedulingClass=idle (won't compete with foreground IO). `MemoryHigh=4G` since 2026-12-12, like daily-backup, offsite-sync-backup and t3-state-pull: its page cache is reclaimed inside its own cgroup instead of pushing guest RAM into host swap (`ProxmoxHostSwapping`, 11.7 GiB swapped out at nfs-mirror's start that night; `docs/runbooks/proxmox-host.md`).

> History: `anca-elements-mirror.{sh,service,timer}` was a precursor (2026-05-24 morning) dedicated to /srv/nfs/anca-elements only. Subsumed by `nfs-mirror` later the same day to consolidate ad-hoc copy scripts into one.

**Destination**:
- `Synology/Backup/Viki/nfs/` — immich only (post-2026-05-26)
- `Synology/Backup/Viki/nfs-ssd/` — mirrors `/srv/nfs-ssd` (immich-ML, ollama, llamacpp)

**Monitoring**: Pushes `offsite_backup_sync_last_success_timestamp` to Pushgateway. Alerts: `OffsiteBackupSyncStale` (>8d), `OffsiteBackupSyncFailing`. Since 2026-12-27 the script pushes with POST, and `backup_last_success_timestamp` moves only when every leg succeeded; a run that stops early (Synology unreachable, unfinished mirror handoff) pushes `offsite_sync_last_status 1` and leaves the timestamp alone. Before, an unreachable Synology pushed the timestamp as 0. Each leg pushes `offsite_sync_leg_{ran,duration_seconds,files_transferred,literal_bytes,failed,exit_code}` from rsync `--stats`; literal bytes are what was sent, not the size of the copy. The final run reports the early batch and itself together.

#### ~~TrueNAS Cloud Sync~~ — DECOMMISSIONED 2026-04-13

> TrueNAS Cloud Sync was decommissioned along with TrueNAS (2026-04-13). The current path to the Synology is inotify-change-tracked rsync from the Proxmox host NFS (`/srv/nfs`, `/srv/nfs-ssd`) to Synology.

### Synology snapshot management

Synology DSM keeps daily btrfs snapshots of every shared folder (the `Backup` share most importantly). Retention is configured per-share in DSM's Snapshot Replication app.

> ### ⚠️ Two config files. Only one of them does anything.
>
> **AUTHORITATIVE** — `/usr/syno/etc/synoretention/Share#/<share>/policy`, managed by
> `/usr/syno/bin/synoretentionconf`. This is what `synoretainer` actually enforces:
>
> ```bash
> synoretentionconf --get "Share#" Backup                  # read
> synoretentionconf --set-policy "Share#" Backup retain_by_day 7   # write
> ```
>
> **INERT** — `snap_auto_remove_keep_days` / `snap_auto_remove_enable` in
> `/usr/syno/etc/sharesnap/sharesnap.conf`. These read like the retention knob and are
> *not*. Setting them changes nothing.
>
> **This cost us a repeat incident.** On 2026-05-24 retention was "tightened 7d → 3d" by
> setting `snap_auto_remove_keep_days=3` — and documented here as done. The real policy
> stayed at `retainDay=7`, so the volume kept 7 days of snapshots and hit 99% again on
> 2026-08-06 (103 GiB free, ~1 day from stopping the Synology leg). Both the 2026-05-24 note
> above and this section asserted 3 days for ~10 weeks while the system did 7.
>
> Whenever you touch retention, verify with `synoretentionconf --get` — never trust
> `sharesnap.conf`, and never trust the docs alone.

**Current settings** (`Backup` share, verified 2026-08-06 via `synoretentionconf --get`):
daily snapshot, `Policy type: 64 (Retain by day)`, **`RetainDay=7`**. Contrast: `homes` and
`Emo shared` are `retainDay=28`, `music` is 7.

> **7 days is a deliberate choice, not the old bug.** During the 2026-08-06 incident retention
> was briefly set to 3, then **restored to 7 by Viktor the same day** — 7 days of rollback depth
> on the On-site copy is worth the space. The earlier 7 was an *accident* (the 3 never applied);
> this 7 is a decision. Don't "fix" it back to 3.
>
> What makes 7 affordable now, where it wasn't before:
> 1. **`-H` on the Synology rsync** (commit `f88742ba`) — the weekly `pvc-data` generations were
>    landing as independent full copies (124G real vs 300G apparent). That ~176 GiB of pure
>    duplication was the bulk of what 7 days of snapshots had to pin.
> 2. **Real capacity alerts** (below) — the volume is no longer unmonitored, so a refill is
>    caught days out instead of surfacing at 99%.
>
> If it fills again *with* those in place, the honest next lever is capacity (the DS218 is a
> 2-bay at 5.3 TB and the Immich mirror grows), not shaving retention.

**Snapshot count runs at retention+1** — the daily snapshot is created at the same 00:00 tick
that `synoretainer` prunes, so `RetainDay=7` steady-state shows 8. Don't read that as drift.

Snapshots are CoW — deleting a file from the live filesystem does NOT free its blocks while any retained snapshot references them. Reclaim only happens after ALL referencing snapshots roll off.

**DSM Web API is gated by 2FA (FIDO/OTP)** — programmatic snapshot management has to go via SSH + sudo instead:

**The password is in VAULTWARDEN, not HashiCorp Vault** (corrected 2026-08-06 — the old
`vault kv get -field=synology_admin_password secret/viktor` documented here returns EMPTY and
no such key exists under `secret/`; that dead pointer cost a handoff mid-incident). Note there
are TWO Vaultwarden items named `nas.viktorbarzin.me` — disambiguate on `username=Administrator`
(the other is Anca's).

```bash
PW=$(homelab vault get e993c4e1-6e22-4fe8-a52d-2a5214d9d0c0 --field password)

# Pass the secret on ssh STDIN, never inside the remote command string:
# `ssh host "echo '$PW' | sudo -S ..."` FAILS ("no password was provided") and would
# also leak the password into the remote process args.
printf '%s\n' "$PW" | ssh Administrator@192.168.1.13 \
  'sudo -S -p "" /usr/syno/sbin/synosharesnapshot list Backup'

# Delete specific snapshots (space-separated; keep the newest few)
printf '%s\n' "$PW" | ssh Administrator@192.168.1.13 \
  'sudo -S -p "" /usr/syno/sbin/synosharesnapshot delete Backup GMT-2026.08.01-21.00.02 ...'

# Read / change retention (AUTHORITATIVE — not sharesnap.conf)
printf '%s\n' "$PW" | ssh Administrator@192.168.1.13 \
  'sudo -S -p "" /usr/syno/bin/synoretentionconf --get "Share#" Backup'
printf '%s\n' "$PW" | ssh Administrator@192.168.1.13 \
  'sudo -S -p "" /usr/syno/bin/synoretentionconf --set-policy "Share#" Backup retain_by_day 7'
```

For a multi-line remote script, feed the password as line 1 and the script after it —
`sudo` consumes the first line, `bash -s` reads the rest:

```bash
{ printf '%s\n' "$PW"; printf '%s' "$SCRIPT"; } | ssh Administrator@192.168.1.13 'sudo -S -p "" bash -s'
```

**Reclaim is ASYNCHRONOUS.** `synosharesnapshot delete` prints `Success!` instantly, but the
btrfs cleaner frees extents in the background — `df` lags by minutes (2026-08-06: deleting 5
snapshots took the volume 99% → 90% in ~3 min and settled at 83%/957 GiB free over the next
hour; 2026-05-24 saw ~300 MB/s sustained with 800 GB bursts). Don't treat a flat `df` as failure.

**Sizing tip**: use `df` or `btrfs qgroup show` — a `du` over `/volume1` does NOT finish on the
DS218 (runs killed at 900 s and 2400 s on 2026-08-06). Measure hardlink-aware sizes from the
PVE side instead (`du -sh` vs `du -slh` on `/mnt/backup/pvc-data`).

> Memory: id=2673-2676 (Synology snapshot retention gotcha — deletion vs reclaim timing).

### Power watchdog

rpi-sofia keeps the R730 safe through power cuts and checks each of its
boots. It is one Go program, `scripts/server_safe_poweroff`
(`powercheck-armv7`), run by `powercheck.timer` on the Pi every 5 min
(`playbooks/rpi-sofia-watchdog.yml`). The Pi is on the UPS and outside
every VM, so it sees the whole outage and the whole boot. Each run reads
its state file, checks, takes at most one action, saves its state and
exits; a run that finds another still going exits at once. The power logic
goes first. A routine run writes nothing to the Pi's SD card: state and
issue queue live in RAM and reach disk only on a change
(`quiet_store.go`), and the logs go to the journal, which is in RAM there.
Until 2026-12-30 it ran as a DSM task on the Synology, whose Task
Scheduler wrote to the NAS disks on every run and kept them from
hibernating.

```
UPS (SNMP 192.168.1.5) ──┐
iDRAC (Redfish .1.4) ────┼──> power watchdog on rpi-sofia, every 5 min
:8006, DNS, HA :8123 ────┤      1. power logic: GracefulShutdown on battery,
host wrapper (ssh) ──────┘         power On when the UPS gate passes
                                2. boot watchdog: boot window, one heal
                                ──> Slack #alerts: one thread per boot
                                ──> Forgejo viktor/infra: an issue per heal
```

- **Power logic** (since 2026-07-19): with the host On and the UPS on
  battery, it sends an iDRAC `GracefulShutdown` when the runtime left
  drops below 20 min. With the host Off, it sends `On` only when the UPS
  is on mains, the charge is at least 50% and mains has been stable for
  10 min, so short outages that never let the UPS recharge cannot cycle
  the host. `decision_test.go` covers both.
- **Boot watchdog** (since 2026-12-26, spec 008): a **boot window** opens
  when iDRAC goes Off then On, when the host's boot ID changes, or when
  `:8006` and the host's ssh both go silent with iDRAC On. Inside it the
  watchdog takes one heal per run, each at most once a window, in this
  order: a Redfish `ForceRestart` when `:8006` has not answered 15 min
  after the window opened and the UPS gate passes; `qm start` of a boot
  VM (`onboot: 1`) still stopped 10 min after Proxmox came up; `qm reset`,
  then `qm resume` if paused, of a boot VM hung for 15 min (paused, guest
  agent silent, OPNsense not answering DNS on 10.0.20.1:53, Home
  Assistant not answering on :8123); and a reset of a node's VM when the
  node is NotReady 30 min after its VM started. The window closes when
  all are healthy, or at 2 h with "needs a human". Outside a window it
  acts on nothing. `powercheck.disable` and an open maintenance window
  turn heals into "would" lines.
- **Guards against a false heal**:
  - a window whose host has been up 30 min longer than the window closes
    as "not a boot", so a network blip or a stale state file heals nothing;
  - no ForceRestart while OPNsense or Home Assistant answer or a boot VM
    runs: the host runs its VMs, so it reports "needs a human" instead
    (pmxcfs down takes root's `authorized_keys` and so the wrapper with it),
    and the VM and node heals go on; if the VMs go quiet too, the host heal
    returns 15 min after they did; a window that closes this way holds new
    windows while the VMs still answer;
  - no ForceRestart while an iDRAC firmware, BIOS or RAID job runs, such as
    a flash in the Lifecycle Controller, for at most 45 min after the job
    was first seen;
  - a slow boot is timed from its own start, which the wrapper's uptime
    gives, not from the old boot's shutdown;
  - a silent host is power-cycled only when it shows it rebooted or is up
    without sshd: a reset in the iDRAC lifecycle log since it last answered
    (marked at each new boot and every 30 min), or its kernel refusing TCP
    on :22. A network cut shows neither, so it gets "needs a human", not a
    ForceRestart; an unreadable log makes the heal wait a run;
  - a host that hangs after it answered in an open window gets the same
    heal, 15 min after it went silent; a drill window gives way to it;
  - a refused ForceRestart is retried, up to 3 times a window, then
    "needs a human" without a hold;
  - a window that sent its ForceRestart and closes with the host still
    silent stops new windows until the host answers or powers Off, so one
    hang gets one ForceRestart;
  - a guest agent never heard from in the window gets 1 h before a reset,
    since Windows installs updates before its agent starts, and one that
    answered gets 30 min of silence; a node must read NotReady on two runs
    in a row;
  - OPNsense and Home Assistant are judged by their DNS and HTTP answers
    only, although both run the guest agent for the break-glass host: a
    dead agent does not reset a firewall that routes
    (`watchdog.service-vm-ignores-agent`);
  - a VM is reset only when it looks hung on two runs in a row, and an
    agent ping whose ssh call fails counts as unknown;
  - no node VM is reset when more than half the nodes are NotReady;
  - a heal is saved to the state file before it is sent, and a drill never
    sends a ForceRestart.
- **Report**: every milestone (power Off and On, Proxmox up, VMs up,
  nodes Ready, apps released, each heal, "needs a human", the app check
  30 min after the apps came back) is a reply in one #alerts thread per
  boot, posted with the bot token. A post that fails waits in the state
  file and goes out later with its time. Each heal and "needs a human"
  files a `broken` issue with the timeline, the journal excerpt and the
  iDRAC lifecycle log; the issue waits in `boot-issues.json` until
  Forgejo, which runs in the cluster, answers. A repeat of the same
  failure comments on the open issue.
- **Access**: the host wrapper and its key, `docs/architecture/security.md`
  ("The boot watchdog's root key"). Credentials: Vault
  `secret/boot-watchdog`, and `secret/viktor` `slack_bot_token` and
  `monitoring_idrac_password`.
- **Operate**: deploy, schedule, pauses and drills are in
  `docs/runbooks/proxmox-host-restart.md`, "The power watchdog". The
  watchdog replaced the restart watcher, `restart_watch.sh`, that the
  restart runbook armed by hand. `PowercheckWatchdogStale` fires when no
  run has pushed metrics for 30 min, `PowercheckBootWatchdogBlind` when
  the host's wrapper has not answered for 30 min outside a boot window,
  `PowercheckBootReportStuck` when posts or issues have waited 3 h, and
  `PowercheckBootLogBlind` when the iDRAC lifecycle log has not been read
  for 2 h while the host answers.

### Deploying the PVE host scripts

`lvm-pvc-snapshot`, `daily-backup`, `offsite-sync-backup`, `devvm-home-backup`,
`vzdump-vms`, `nfs-mirror`, `router-config-backup`, `nightly-chain`, `t3-state-pull`,
`immich-synology-pull` and `vm300-restic-prune` (also installed by `playbooks/pve-host.yml`) deploy from git through Woodpecker, not by hand. Land a change to any of their files under
`infra/scripts/` (`<name>.sh`, `<name>.service`, `<name>.timer`) on master, and the next
infra apply run (the hourly Scheduled run or a Run now, ADR-0064) starts
`.woodpecker/pve-scripts-sync.yml`, which copies the script to `/usr/local/bin/<name>.new`, runs
`bash -n` on it and renames it over `/usr/local/bin/<name>`, copies the units to
`/etc/systemd/system/`, then runs `systemctl daemon-reload` and prints the timer list.
Failures post to Slack. The rename leaves a job that is running on the old file, so a
deploy during the nightly chain no longer breaks the step in progress; the next run picks
up the new script.

The pipeline follows `pve-nfs-exports-sync.yml` and uses the same `pve_ssh_key` repo
secret (private key mirrored in Vault `secret/woodpecker/pve_ssh_key`).

Why it exists: these scripts carried an `scp` invocation in this document and depended on
someone remembering to run it, so a committed change could sit undeployed. Added
2026-09-03 (code-kpk0) for the first three, after `lvm-pvc-snapshot.service` turned out to
exist on the host and in no repository at all (code-3ni). All nine files were
byte-identical between repo and host when the pipeline landed, so its first run changed
nothing.

`devvm-home-backup` and `vzdump-vms` joined the same day. `devvm-home-backup` had no
deploy path at all — neither CI nor Ansible carried it — so its repo copy was the one
nobody kept in step with the host. `vzdump-vms` was byte-identical to the host copy
(md5 `e1b06d5b3862fa62edf826e274e4b1fc`), so adding it closed a drift window rather than
changing anything.

`nfs-mirror` joined 2026-09-04, the last one still deployed by hand. All three of its
files were byte-identical between repo and host when it joined.

`nfs-changes-take` (2026-12-26) is a helper like `kured-lock`: no units, copied to
`/usr/local/bin/nfs-changes-take` before the scripts that call it (nfs-mirror and
offsite-sync-backup).

`t3-state-pull` joined 2026-11-11 with its timer in `DISABLED_TIMERS` from the start.

Nothing in this set is deployed by hand any more.

## Configuration

### Key Files

| Path | Purpose |
|------|---------|
| `/usr/local/bin/lvm-pvc-snapshot` | PVE host: LVM snapshot creation + restore |
| `/usr/local/bin/daily-backup` | PVE host: PVC file copy + auto SQLite backup + OPNsense config |
| `/usr/local/bin/offsite-sync-backup` | PVE host: two-step rsync to Synology (sda + NFS via inotify) |
| `/usr/local/bin/vzdump-vms` | PVE host: live `vzdump` image of devvm → `/mnt/backup/vzdump/`. **Retired 2026-09-15**, still deployed so reviving it is one `systemctl enable` |
| `/usr/local/bin/devvm-home-backup` | PVE host: daily incremental `rsync --link-dest` of devvm `/home` → `/mnt/backup/devvm-home/`. ~29 GB per generation after the 2026-09-03 exclude fix (was 37 GB — virtualenvs and four SDK caches were slipping through) |
| `/mnt/backup/` | PVE host: sda mount point (1.1TB backup disk) |
| `/mnt/backup/vzdump/` | PVE host: vzdump VM images (keep 3 per VMID). Empty since 2026-11-22: the job is retired and its images were deleted |
| `/mnt/backup/devvm-home/` | PVE host: devvm `/home` hardlink generations (keep 14). Deleted 2026-11-22: the job is retired |
| `/mnt/backup/.nfs-changes.log` | NFS change log from inotifywait, taken by `nfs-changes-take` for nfs-mirror and offsite-sync |
| `/var/lib/offsite-sync-backup/nfs-changes.pending` | offsite-sync Step 2: change-log lines taken out of the log and not yet synced; deleted after a successful Step 2 |
| `/usr/local/bin/nfs-changes-take` | the one taker of `.nfs-changes.log`, run by nfs-mirror and offsite-sync (source `infra/scripts/nfs-changes-take.sh`) |
| `/var/lib/nfs-changes/inbox` | lines `nfs-changes-take` moved out of the log and has not handed out yet; normally absent |
| `/var/lib/nfs-mirror/changed-trees` | top-level `/srv/nfs` trees changed since nfs-mirror last claimed them |
| `/var/lib/nfs-mirror/claimed-trees` | trees nfs-mirror took for its current or last failed run; removed after a successful run |
| `/var/lib/nfs-mirror/last-success` | start time (epoch) of nfs-mirror's last successful run; missing or unreadable forces a full walk |
| `/mnt/backup/.changed-files` | sync manifest: files written to sda since the last successful offsite-sync run (nfs-mirror, daily-backup, t3-state-pull, router-config-backup, vm300-restic-prune) |
| `/mnt/backup/vm300-restic/` | PVE host: the Windows machine's restic repository, owned by `vm300-rest`, served by `vm300-rest-server` (`playbooks/pve-host.yml`) |
| `/mnt/backup/vm300-installers/` | PVE host: the installers `playbooks/vm300.yml` copies to the Windows machine when an app is missing (root, 0700); written once, listed in the sync manifest |
| `/usr/local/bin/vm300-restic-prune` | PVE host: daily prune of VM 300's repository and its sync manifest lines (source `infra/scripts/vm300-restic-prune.{sh,service,timer}`, installed by `playbooks/pve-host.yml` and, since 2026-12-27, also by `.woodpecker/pve-scripts-sync.yml` when an infra apply run sees them change) |
| `/usr/local/bin/immich-synology-pull` | PVE host: first Friday of a month, 12:00 UTC, pulls the Synology's copy of `immich/postgresql-{wal,base}` over SSH into `/srv/nfs/immich-synology-copy/` for the Immich restore test (source `infra/scripts/immich-synology-pull.{sh,service,timer}`; nfs-mirror excludes that folder) |
| `/mnt/backup/.force-full-sync` | set by daily-backup (manifest over 500k lines), nfs-mirror (interrupted run), a mirror batch (expired link donor) or offsite-sync (new week it could not link): the next offsite-sync Step 1 walks everything |
| `/var/lib/offsite-sync-backup/full-month.sda`, `full-month.nfs` | month (`YYYY-MM`) of the last successful full `--delete` pass of offsite-sync Step 1 and Step 2; a pass is due while it is not this month |
| `/etc/systemd/system/nfs-change-tracker.service` | inotifywait watcher for `/srv/nfs` + `/srv/nfs-ssd` (source `infra/scripts/nfs-change-tracker.service`, installed by `playbooks/pve-host.yml` since 2026-12-26) |
| `/usr/local/bin/nightly-chain` | PVE host: runs the night's dumps and the six host steps in order, holding kured's node lock (source `infra/scripts/nightly-chain.{sh,service,timer}`, helper `kured-lock.sh`) |
| `/etc/systemd/system/nightly-chain.timer` | 00:00 UTC daily, the only nightly backup timer |
| `/etc/systemd/system/lvm-pvc-snapshot.timer` | **Disabled since 2026-11-10**: nightly-chain, alongside the dumps |
| `/etc/systemd/system/daily-backup.timer` | **Disabled since 2026-11-10**: nightly-chain, after lvm-pvc-snapshot |
| `/etc/systemd/system/offsite-sync-backup.timer` | **Disabled since 2026-11-10**: nightly-chain, last |
| `/etc/systemd/system/devvm-home-backup.timer` | **Disabled since 2026-11-10**; the step itself retired from the nightly chain 2026-11-12 |
| `/usr/local/bin/t3-state-pull` | PVE host: nightly-chain, after daily-backup, the devvm's daily T3 snapshots → `/mnt/backup/t3-state/<user>/` (source `infra/scripts/t3-state-pull.{sh,service,timer}`; timer disabled, the chain starts it) |
| `/mnt/backup/t3-state/` | PVE host: newest 3 T3 snapshots per user as `state-<ts>.sqlite.gz`, mode 0700/0600, carried to the Synology nightly through the manifest |
| `/usr/local/bin/t3-restore-state` | devvm: puts a user's newest snapshot back as `~/.t3/userdata/statev2.sqlite` (source `infra/scripts/t3-restore-state.sh`, installed by `playbooks/devvm.yml`) |
| `/etc/systemd/system/vzdump-vms.timer` | **Disabled since 2026-09-15** on purpose (`DISABLED_TIMERS` in `scripts/ci/pve-scripts-sync.sh`) |
| `/etc/systemd/system/vzdump-vms.service` | oneshot: `vzdump-vms` (source `infra/scripts/vzdump-vms.{sh,service,timer}`) |
| `/usr/local/bin/nfs-mirror` | PVE host: nightly-chain, after the dumps, mirror of /srv/nfs/* → sda /mnt/backup/<svc>/ (Layer 3a) |
| `/etc/systemd/system/nfs-mirror.timer` | **Disabled since 2026-11-10**: nightly-chain, after the dumps |
| `stacks/dbaas/` | Terraform: PostgreSQL/MySQL backup CronJobs |
| `stacks/vault/` | Terraform: Vault backup CronJob |
| `stacks/vaultwarden/` | Terraform: Vaultwarden backup + integrity CronJobs |
| `stacks/monitoring/` | Terraform: Prometheus alerts |
| `synology:Administrator@192.168.1.13` | Synology SSH; sudo password = Vault `secret/viktor` `synology_admin_password`; DSM API itself gated by 2FA |
| `/usr/syno/sbin/synosharesnapshot` | Synology: btrfs snapshot CLI — must run as root via sudo |

### Vault Paths

| Path | Contents |
|------|----------|
| `secret/viktor/synology_ssh_key` | SSH key for Synology NAS SFTP access |
| `secret/boot-watchdog` | Boot watchdog on rpi-sofia: `ssh_private_key` and `ssh_public_key` (its forced-command root key on PVE), `forgejo_token` (`write:issue`) |
| `secret/vm300-backup` | VM 300 restic: `repo_password`, `rest_user`, `rest_password` |
| `secret/viktor/pfsense_api_key` | pfSense API key + secret, used by the pfSense backup step until the 2026-11-10 cutover; the OPNsense step uses SSH |

### Terraform Stacks

Each backup CronJob is defined in the application's stack:
- PostgreSQL/MySQL: `stacks/dbaas/backup.tf`
- Vault: `stacks/vault/backup.tf`
- Vaultwarden: `stacks/vaultwarden/backup.tf`
- etcd: `stacks/infra-maintenance/modules/infra-maintenance/main.tf`

## Decisions & Rationale

### Why 3-2-1 Strategy?

**3 copies**:
- Live PVCs (zero RTO for recent data)
- sda local backup (fast recovery without network)
- Synology On-site copy (protects against losing the R730, not the Sofia Site)

**2 media types**:
- sdc SSD (live, low latency)
- sda HDD (backup, cost-effective bulk storage)

**1 off-site**: not met. The Synology is in the same building as the R730, so a fire, flood or theft in Sofia loses all three copies. Viktor decided against building an Off-site copy (2026-11-21, again 2026-12-26).

### Why File-Level + Block-Level Snapshots?

**LVM snapshots** (Layer 1):
- Near-instant (<1s), zero overhead
- Point-in-time recovery for entire PVCs
- BUT: Cannot restore individual files, no copy off the thin pool, 7-day retention

**File-level backup** (Layer 2):
- Can restore single files or directories
- Copies to the Synology with rsync
- Longer retention (4 weeks local, unlimited on the Synology)
- BUT: Slower RTO (rsync), higher storage overhead

Both together provide flexibility: fast local rollback for recent changes, granular recovery for older data.

### Why Dedicated Backup Disk (sda)?

**Isolation**: If sdc fails (thin pool corruption, controller failure), sda is independent (different disk, different VG).

**Performance**: Backup I/O doesn't compete with live PVC I/O.

**Simplicity**: Single mount point (`/mnt/backup/`) for all backup data, easy to monitor disk usage.

### Why Not Velero/Longhorn Backup?

Evaluated K8s-native backup solutions (Velero, Longhorn):
- **Velero**: Requires object storage backend, complex restore, doesn't handle databases well
- **Longhorn**: High overhead (replicas, snapshots in-cluster), no backup outside the cluster by default

**Current approach wins** because:
- Leverages existing Proxmox LVM infrastructure (already running)
- Database-native backups (pg_dump/mysqldump) are battle-tested
- Simple restore procedures (documented runbooks)
- Lower resource overhead (no in-cluster replicas)

### Why Hybrid Incremental + Full Sync?

**Incremental alone** (rsync --files-from via inotify change log) is risky:
- Deleted files on source never deleted on destination
- Renamed paths create duplicates
- No cleanup of orphaned files

**Full sync alone** (rsync --delete) is slow:
- 30-60 min per run (all files scanned)
- 7d RPO → 14d if a sync fails

**Hybrid approach**:
- Fast incremental weekly via inotify change tracking (completes in seconds)
- Monthly full `rsync --delete` for cleanup (tolerates longer runtime)
- nfs-mirror uses the same split one level up (2026-12-26): nightly it walks only the changed top-level trees, each with `--delete`, so deletions inside a changed tree are carried; a weekly full walk catches inotify misses and deleted trees

### Why 6h Vaultwarden Backup vs Daily for Others?

Vaultwarden stores **password vault data** — highest-value target:
- User creates 10 new passwords → disaster 5h later → daily backup loses all 10
- 6h RPO acceptable for password vaults (industry standard is 1-24h)
- Each backup copy is integrity-checked, and a copy that fails is removed, so a corrupt database is found within 6h and never replaces a good backup

Other services (MySQL, PostgreSQL):
- Mostly application data (not authentication secrets)
- Daily RPO acceptable per user tolerance
- Lower change velocity

## Troubleshooting

### LVM Snapshot Restore Issues

See `docs/runbooks/restore-lvm-snapshot.md`.

### Weekly Backup Failing

**Symptom**: `WeeklyBackupStale` or `WeeklyBackupFailing` alert

**Diagnosis**:
```bash
ssh root@192.168.1.127
systemctl status daily-backup.service
journalctl -u daily-backup.service --since "7 days ago"
df -h /mnt/backup
```

**Common causes**:
- Backup disk full (check `df -h /mnt/backup`, alert: `BackupDiskFull`)
- LV mount failed (check `lvs pve`, `dmesg | grep backup`)
- NFS mount failed (check `showmount -e 192.168.1.127`)

**Fix**:
1. If disk full: Clean up old weekly versions manually, adjust retention
2. If LV mount failed: `lvchange -ay backup/data && mount /mnt/backup`
3. If NFS failed: Check Proxmox NFS availability (`showmount -e 192.168.1.127`), verify exports
4. Manually trigger: `systemctl start daily-backup.service`

### Synology Sync Failing

**Symptom**: `OffsiteBackupSyncStale` or `OffsiteBackupSyncFailing` alert

**Diagnosis**:
```bash
ssh root@192.168.1.127
systemctl status offsite-sync-backup.service
journalctl -u offsite-sync-backup.service --since "7 days ago"
wc -l /mnt/backup/.nfs-changes.log  # verify change log exists
systemctl status nfs-change-tracker.service  # verify inotify watcher
wc -l /var/lib/offsite-sync-backup/nfs-changes.pending  # lines taken, not yet synced
```

A failed `nfs-changes-take` leaves its lines in the log, or in `/var/lib/nfs-changes/inbox` when it died after emptying the log; the next take hands those out first.

If the journal says `mirror did not finish its manifest, waiting for recovery`, an nfs-mirror run died between its rsync and its manifest append and left `/var/lib/nfs-mirror/manifest-pending`. Do not delete the file by hand. Run `/usr/local/bin/nfs-mirror` while the chain is idle (or wait for the next night): it sets `.force-full-sync` and removes the file when it finishes, and the next offsite-sync then walks everything with `-H --delete`. A successful offsite-sync removes only the manifest lines it copied, so `wc -l /mnt/backup/.changed-files` after a good night counts what arrived during the pass, not what was lost.

### nfs-mirror: force a full walk

nfs-mirror walks only changed trees on most nights (Layer 3a). If you suspect the change log missed something, or you deleted a whole tree from `/srv/nfs` and want its copy gone before Sunday, run `/usr/local/bin/nfs-mirror --full` on the PVE host while the nightly chain is idle (`systemctl is-active nightly-chain`). Removing `/var/lib/nfs-mirror/last-success` makes the next chain run a full walk instead. The log line `mode: ...` in `/var/log/nfs-mirror.log` says which mode a run used and why.

**Common causes**:
- Synology NAS unreachable (network, SFTP down)
- SSH key auth failed (permissions, expired key)
- nfs-change-tracker.service stopped (no change log)

**Fix**:
1. Verify Synology: `ping 192.168.1.13`, `ssh root@192.168.1.13`
2. Verify SSH key: `ssh -i /root/.ssh/synology_backup root@192.168.1.13`
3. Verify change tracker running: `systemctl status nfs-change-tracker.service`
4. Manually trigger: `systemctl start offsite-sync-backup.service`

### PostgreSQL Backup Stale Alert

**Symptom**: `PostgreSQLBackupStale` firing in Prometheus

**Diagnosis**:
```bash
kubectl get cronjob -n dbaas
kubectl logs -n dbaas job/postgresql-backup-<timestamp>
```

**Common causes**:
- Pod OOMKilled (increase memory limit)
- NFS mount unavailable (check Proxmox NFS)
- pg_dumpall command failed (check PostgreSQL connectivity)

**Fix**:
1. If OOM: Increase `resources.limits.memory` in `stacks/dbaas/backup.tf`
2. If NFS: Verify the mount on the worker node. Never restart the NFS server on the Proxmox host: it breaks NFS mounts in every pod
3. Manually trigger: `kubectl create job --from=cronjob/postgresql-backup manual-backup -n dbaas`

### Vaultwarden Integrity Check Failing

**Symptom**: `VaultwardenSQLiteCorrupt` alert, `vaultwarden_sqlite_integrity_ok=0`: the newest backup copy failed `PRAGMA integrity_check` and was removed.

**Diagnosis**: read the run, then check the live database from the Loop container, which has sqlite3:
```bash
kubectl -n vaultwarden logs deploy/vaultwarden -c loop | grep 'LOOP_TASK=backup'
kubectl -n vaultwarden exec deploy/vaultwarden -c loop -- sqlite3 /data/db.sqlite3 "PRAGMA integrity_check;"
```

**Critical**: If integrity check fails, database is corrupt.

**Recovery**:
1. Stop writes: `kubectl scale deployment/vaultwarden --replicas=0 -n vaultwarden`
2. Restore from latest backup (see `restore-vaultwarden.md`)
3. Verify integrity on restored DB
4. Scale back up: `kubectl scale deployment/vaultwarden --replicas=1 -n vaultwarden`

### OPNsense Backup Failing

**Symptom**: `OpnsenseBackupStale` alert: no successful copy for 9 days, job `opnsense-backup`

**Diagnosis**:
```bash
ssh root@192.168.1.127
journalctl -u daily-backup.service --since -2d | grep -i opnsense
```

**Common causes**:
- SSH key rejected: the public half of the PVE host's `/root/.ssh/id_opnsense_backup` is not in OPNsense root's authorized keys. The host's `id_rsa` is no longer authorized there (removed 2026-12-06)
- Host key mismatch: the host's `known_hosts` entry for 10.0.20.1 must hold OPNsense's key, which replaced pfSense's at the cutover
- OPNsense unreachable

**Fix**:
1. From the PVE host: `ssh -o BatchMode=yes root@10.0.20.1 true`
2. Re-apply the authorized keys: `playbooks/opnsense.yml --tags users`; the keys are in `playbooks/files/opnsense/authorized_keys.yml`
3. Access and everyday commands: `docs/runbooks/opnsense.md`

### Backup Disk Full

**Symptom**: `BackupDiskFull` alert, `df -h /mnt/backup` >85%

**Fix**:
```bash
ssh root@192.168.1.127

# Check space usage by component
du -sh /mnt/backup/pvc-data/*
du -sh /mnt/backup/opnsense /mnt/backup/clickhouse-backup /mnt/backup/claude-sessions-backup

# Clean up old weekly versions (keep latest 2)
find /mnt/backup/pvc-data -maxdepth 1 -type d -name "????-??" | sort | head -n -2 | xargs rm -rf
```

A `du` of all of `/mnt/backup` takes more than 7 minutes. Size one top-level directory at a time, each with its own `timeout`. Look first for data that no job expires (a retired job, a hand-made copy) and for a job whose retention kept a burst of large runs: on 2026-11-22 the rybbit `clickhouse-backup` held 54 GB of 14-day-old full dumps, 30 GB of them test runs.

### Missing Backup for New Service

**Symptom**: Added new service using proxmox-lvm storage, no backup exists

**Fix**: The service is automatically covered by:
1. **LVM snapshots** (if not in dbaas/monitoring namespace) — automatic, no config needed
2. **Weekly file backup** — automatic, no config needed

**If the service has a database that needs app-level dumps**:
Add backup CronJob in service's Terraform stack (see template below).

**Template**:
```hcl
resource "kubernetes_cron_job_v1" "backup" {
  metadata {
    name      = "${var.service_name}-backup"
    namespace = kubernetes_namespace.service.metadata[0].name
  }
  spec {
    schedule = "0 3 * * 0"  # Weekly Sunday 03:00
    job_template {
      spec {
        template {
          spec {
            container {
              name  = "backup"
              image = "appropriate/image:tag"
              command = ["/bin/sh", "-c"]
              args = [
                <<-EOT
                TIMESTAMP=$(date +%Y%m%d)
                # Dump command here (sqlite3 .backup, pg_dump, etc.)
                find /backup -mtime +30 -delete
                EOT
              ]
              volume_mount {
                name       = "data"
                mount_path = "/data"
              }
              volume_mount {
                name       = "backup"
                mount_path = "/backup"
              }
            }
            volume {
              name = "data"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.data.metadata[0].name
              }
            }
            volume {
              name = "backup"
              persistent_volume_claim {
                claim_name = module.nfs_backup.pvc_name
              }
            }
          }
        }
      }
    }
  }
}

module "nfs_backup" {
  source     = "../../modules/kubernetes/nfs_volume"
  name       = "${var.service_name}-backup"
  namespace  = kubernetes_namespace.service.metadata[0].name
  nfs_server = var.nfs_server
  nfs_path   = "/srv/nfs/${var.service_name}-backup"
}
```

## Monitoring & Alerting

```
┌────────────────────────────────────────────────────────────────┐
│                     Prometheus Alerts                           │
│                                                                 │
│  PostgreSQLBackupStale      > 8d since last success             │
│  MySQLBackupStale           > 36h since last success            │
│  PGWalArchivingFailing      archive failing or idle 15 min      │
│  PGBaseBackupStale          > 8d  since last base backup        │
│  PGRestoreTestFailed/Stale  failed, or > 8d since last pass     │
│  EtcdBackupStale            > 8d  since last success            │
│  VaultBackupStale           > 8d  since last success            │
│  VaultwardenBackupStale     > 24h since last success            │
│  RedisBackupStale           > 8d  since last success            │
│  ~~CloudSyncStale~~         REMOVED (TrueNAS decommissioned)    │
│  ~~CloudSyncNeverRun~~      REMOVED (TrueNAS decommissioned)    │
│  ~~CloudSyncFailing~~       REMOVED (TrueNAS decommissioned)    │
│  VaultwardenSQLiteCorrupt   integrity_ok == 0 (backup copy)     │
│  LVMSnapshotStale           > 30h since last snapshot           │
│  LVMSnapshotFailing         snapshot creation failed            │
│  LVMThinPoolLow             < 15% free space in thin pool       │
│  StorageForecastFull        7d/28d trend full within 30 days    │
│  ThinPoolFillingFast        1h trend full within 24 hours       │
│  WeeklyBackupStale          > 8d  since last success            │
│  WeeklyBackupFailing        backup script exited non-zero       │
│  OpnsenseBackupStale        > 9d  since last success            │
│  OffsiteBackupSyncStale     > 8d  since last success            │
│  BackupDiskFull             > 85% usage on /mnt/backup          │
│  T3SnapshotOffVmStale       > 72h newest T3 snapshot on sda     │
│  T3SnapshotPullNeverReported no t3-state-pull metric for 48h    │
└────────────────────────────────────────────────────────────────┘
```

**Metrics sources**:
- Backup CronJobs: Push `backup_last_success_timestamp` to Pushgateway on completion
- LVM snapshot script: Pushes `lvm_snapshot_last_run_timestamp`, `lvm_snapshot_last_status`, `lvm_snapshot_created_total`, `lvm_snapshot_failed_total`, `lvm_snapshot_pruned_total`, `lvm_snapshot_thinpool_free_pct` (job `lvm-pvc-snapshot`)
- Daily backup script: Pushes `daily_backup_last_run_timestamp`, `daily_backup_last_status`, `daily_backup_bytes_synced` (job `daily-backup`). Disk-fullness alert (`BackupDiskFull`) does NOT use a script-pushed metric; it derives from node-exporter `node_filesystem_avail_bytes{job="proxmox-host", mountpoint="/mnt/backup"}`.
- OPNsense backup (step 3 of `daily-backup`): Pushes `backup_last_run_timestamp`, `backup_last_status`, and `backup_last_success_timestamp` (only on success) under job `opnsense-backup`. Pushed in BOTH success and failure paths so `OpnsenseBackupStale` doesn't go silent when SSH to OPNsense breaks. The pfSense step and its `pfsense-backup` job were removed at the cutover.
- `offsite-sync-backup` script: Pushes `backup_last_success_timestamp`, `offsite_sync_last_status` (job `offsite-backup-sync`)
- Prometheus backup (sidecar in prometheus-server pod, monthly 1st-Sunday 04:00 UTC): Pushes `prometheus_backup_last_success_timestamp` (job `prometheus-backup`)
- ~~CloudSync monitor~~: Removed (TrueNAS decommissioned)
- Vaultwarden integrity: Pushes `vaultwarden_sqlite_integrity_ok` hourly

**Pushgateway persistence**: The Pushgateway is configured with
`--persistence.file=/data/pushgateway.bin --persistence.interval=5m`
on a 2Gi `proxmox-lvm-encrypted` PVC (helm values:
`prometheus-pushgateway.persistentVolume`). Without this, every pod
restart drops in-memory metrics. Once-per-day pushers (offsite-sync,
weekly backup) are otherwise invisible for up to 24h if the
Pushgateway restarts between pushes — which is exactly what triggered
the 2026-04-22 backup_offsite_sync FAIL (node3 kubelet hiccup at
11:42 UTC terminated the Pushgateway 8h after the 03:12 UTC push).
The file is saved every 5 minutes (1 minute until 2026-12-10; each save
rewrites the whole file, ~0.57 GB/day at 1m), so a crash loses at most the
pushes of the last 5 minutes.

**Alert routing**:
- All backup alerts → Slack `#infra-alerts`
- Vaultwarden integrity fail → Slack `#infra-critical` (immediate action required)

## Service Protection Matrix

| Service | LVM Snapshots (7d) | File Backup (4w) | App Backup | Synology | Storage |
|---------|:------------------:|:----------------:|:----------:|:-------:|---------|
| **Databases** |
| PostgreSQL (all DBs) | — | — | ✓ weekly dumps, continuous WAL (14d point-in-time) | ✓ | proxmox-lvm |
| MySQL (all DBs) | — | — | ✓ daily | ✓ | proxmox-lvm |
| **Critical State** |
| Vault | ✓ | ✓ | ✓ weekly | ✓ | proxmox-lvm |
| etcd | — | — | ✓ nightly, age-encrypted | ✓ | k8s-master VM disk |
| Vaultwarden | ✓ | ✓ | ✓ 6h + integrity | ✓ | proxmox-lvm |
| Redis | ✓ | ✓ | ✓ weekly | ✓ | proxmox-lvm |
| **Applications (65 proxmox-lvm PVCs)** |
| Prometheus | — | — | — | excluded | proxmox-lvm |
| Nextcloud | ✓ | ✓ | — | ✓ | proxmox-lvm |
| Calibre-Web | ✓ | ✓ | — | ✓ | proxmox-lvm |
| Forgejo | ✓ | ✓ | — | ✓ | proxmox-lvm |
| ActualBudget | ✓ | ✓ | — | ✓ | proxmox-lvm |
| NovelApp | ✓ | ✓ | — | ✓ | proxmox-lvm |
| Headscale | ✓ | ✓ | — | ✓ | proxmox-lvm |
| Uptime Kuma | ✓ | ✓ | — | ✓ | proxmox-lvm |
| **Other apps not enumerated above** | ✓¹ | ✓¹ | varies | ✓ | proxmox-lvm / proxmox-lvm-encrypted |
| **Hand-managed VMs (not in Terraform)** |
| devvm (workstation, VMID 102) | — | — | ✓ daily `/home` rsync + daily T3 snapshots (`t3-state-pull`); the weekly vzdump image is retired | ✓ `/home` monthly, T3 snapshots nightly | local-lvm (sdc) |
| Other hand-managed VMs (HA 103, registry 220, k8s nodes) | — | — | — gap² | — | local-lvm — see note² |
| **Media (NFS)** |
| Immich (~800GB) | — | — | — | ✓ | NFS |
| Audiobookshelf | — | — | — | ✓ | NFS |
| Servarr | — | — | — | ✓ | NFS |
| Navidrome | — | — | — | ✓ | NFS |

**Legend**:
- ✓ = Protected at this layer
- — = Not needed (other layers cover it, or data is regenerable/disposable)
- excluded = Too large/regenerable, not worth sending to the Synology

**Note**: All proxmox-lvm and proxmox-lvm-encrypted PVCs get LVM snapshots (except `dbaas` and `monitoring` namespaces, excluded for write-amplification reasons) + file-level backup, except the volumes in `scripts/pvc-backup-policy.sh` (Layer 2, "Skipped"): Immich Postgres, the rybbit and claude-sessions ClickHouse data, Garage, mailserver-data and the others listed there rely on their own app backup, and all but Garage's two volumes have no LVM snapshot since 2026-12-29. NFS-backed media syncs directly to Synology `nfs/` and `nfs-ssd/` via inotify change tracking.

² **Hand-managed VMs** — **no VM is imaged since 2026-09-15**, when `vzdump-vms` was retired; devvm (102) was the only one, and its protection is now the devvm playbook plus `devvm-home-backup`. The k8s nodes are deliberately uncovered (reprovisioned from cloud-init; their data lives in the PVCs already backed up above). **home-assistant (103) and docker-registry (220) are a documented gap** — add their VMIDs to `VZDUMP_VMIDS` to image them (registry content is also re-pullable from upstreams; HA has its own add-on backups). OPNsense (100) is covered separately by `daily-backup` (config.xml), and its configuration source is in git; pfSense (101) is stopped and kept as the rollback.

¹ **"Other apps not enumerated above"** — the table only enumerates services worth calling out. The default backup posture for any service using `proxmox-lvm` or `proxmox-lvm-encrypted` (outside `dbaas`/`monitoring`) is **automatic** Layer 1 (LVM thin snapshots, 7d retention) + Layer 2 (file backup, 4 weekly versions on sda) + Layer 3 (On-site copy on the Synology). Auto-discovery is by LV name pattern (`vm-*-pvc-*`), so adding a new service to the cluster gets it covered without any explicit registration. Layer 2 also exports every SQLite file it finds with a safe copy, so an app whose volume holds only files or SQLite needs no backup CronJob of its own. broker-sync, drone-logbook, the stremio library and Roundcube dropped theirs on 2026-12-28 for that reason (they wrote a second copy of what daily-backup already copies, at a cost of up to 300 s a night in the dump step). Run `ssh root@192.168.1.127 lvs --noheadings -o lv_name pve | grep '^vm-.*-pvc-' | grep -v _snap_ | wc -l` to see the live count.

**Known gaps** — services with PVCs not on the proxmox-lvm path lose Layer 1+2:
- **Prometheus, Alertmanager, Pushgateway** — `monitoring` namespace excluded by policy; loss is acceptable (metrics regenerable, silences ephemeral, Pushgateway has on-disk persistence for 24h gap tolerance).

## Recovery Procedures

Detailed runbooks in `docs/runbooks/`:

- **`restore-lvm-snapshot.md`** — Instant rollback of a PVC using LVM snapshot (RTO <5 min)
- **`restore-pvc-from-backup.md`** — Restore a PVC from sda file backup (when snapshots expired)
- **`restore-postgresql.md`** — Point-in-time restore from the WAL archive (scratch cluster, off-host copy, whole server), individual database (from per-db `pg_dump -Fc`) or full cluster (from `pg_dumpall`)
- **`restore-mysql.md`** — Restore individual database (from per-db `mysqldump`) or full cluster (from `mysqldump --all-databases`)
- **`restore-vault.md`** — Restore Vault from raft snapshot
- **`recovery-drill.md`**: restore Vault, the `terraform_state` database and etcd on an isolated throwaway VM and list every Tier-1 state (`scripts/recovery-drill.sh`)
- **`restore-vaultwarden.md`** — Restore password vault from sqlite3 backup
- **`restore-etcd.md`** — Restore etcd cluster from snapshot
- **`restore-full-cluster.md`** — Disaster recovery: rebuild cluster from the Synology backups

**RTO estimates**:
- LVM snapshot rollback: <5 min (instant swap)
- File-level restore from sda: <15 min (depends on PVC size)
- Single PostgreSQL database: <5 min
- Full MySQL cluster: <15 min
- Vault: <10 min
- Vaultwarden: <5 min
- etcd: <20 min (requires cluster rebuild)
- Full cluster from the Synology: <4 hours (NFS restore + K8s bootstrap + app deploys)

## Related

- **Architecture**: `docs/architecture/storage.md` (NFS/Proxmox storage layer)
- **Reference**: `.claude/reference/service-catalog.md` (which services need backups)
- **Runbooks**: `docs/runbooks/restore-*.md` (step-by-step recovery procedures)
- **Monitoring**: `stacks/monitoring/alerts/backup-alerts.yaml` (Prometheus alert definitions)
