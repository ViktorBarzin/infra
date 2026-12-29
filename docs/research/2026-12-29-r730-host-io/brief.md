# Shared brief: what generates disk operations on the Sofia R730 host (2026-12-29)

## Goal
Viktor wants to know what generates disk operations on the whole Sofia R730 Proxmox host, so he can pick what to cut next. The HDDs are limited by operations per second, so count operations (reads and writes per second), not bytes, though bytes matter for thin-pool writes (memory #23147: host LV write ops = guest write ops + guest bytes / 64 KiB).

OUT OF SCOPE: the dev machine, VM 102 `devvm` (vm-102-disk-0, vm-102-disk-1). Another session handles it. Do not investigate it or change anything on it.

## Disk layout (host `pve`, root@192.168.1.127, host clock is EET = UTC+2)
- sdc: 10.7 TB HDD RAID1. VG `pve`: thin pool `pve/data` (k8s node VM root disks, most Proxmox-CSI PVCs on StorageClass proxmox-lvm*), plus host LVs `root`, `swap`, `nfs-data` (ext4 at /srv/nfs, served by the host's kernel NFS server, StorageClass nfs-pve).
- sdd: 558 GB SAS RAID1. VG `sas`: thin pool `sas/data`, StorageClass proxmox-lvm-sas (Postgres, Garage, ClickHouse, buildkitd cache, renovate cache, MySQL, Redis).
- sda: 1.1 TB RAID1. VG `backup`, LV `data`, ext4 at /mnt/backup (daily-backup output, nfs-mirror copy).
- sdb: Samsung 850 EVO SSD, single disk, no mirror. VG `ssd` (nfs-ssd at /srv/nfs-ssd, some node LVs).
- VM and PVC disks use cache=none, so the host page cache does not serve them (memory #11059).

## Measured so far (read these files)
- /tmp/host-io/attr-24h.txt: per-LV mean ops/s over the last 24 h, with owner (VM name or PVC namespace/claim).
- Physical disk daily mean, HDD sdc+sdd: about 535 ops/s in a normal week (Dec 19-25), 1,532 on Dec 26, 524 so far on Dec 29. Reads are about 43%, writes 57%.
- Nightly peak around 00:00-02:00 UTC (1,000-2,600 ops/s on sdc+sdd at 01:00 on most days): backups and dumps.

## Changes that landed Dec 27 to 29 (plan: /home/wizard/code/infra/docs/plans/2026-12-27-iops-ci-programme.md)
CronJob schedule cuts and retirements, control-plane lease intervals, Postgres read cuts (indexes, dump scope, autovacuum), apps closing idle Postgres connections, ci-route replacing about 200 relay pods a day, CI scratch folders on OpenEBS hostpath, event-driven jobs. Do not re-propose these; check whether they hold.

## Prior research, measured Dec 26-27 BEFORE those changes (reuse the methods; do not repeat what still holds)
- /tmp/node-iops/writes.md (k8s node system-disk writes by operation, bpftrace and diskstats), /tmp/node-iops/host-root.md (host root LV, ftrace tracepoint method), /tmp/node-iops/pg-reads.md, /tmp/node-iops/pg-memory.md, /tmp/node-iops/etcd-cuts.md, /home/wizard/code/infra/docs/research/2026-12-12-r730-disk-wear.md, /home/wizard/code/infra/docs/research/2026-12-26-read-heavy-ssd-candidates.md (if present).
- Memories (`homelab memory get <id>`): #22936 node writes by operation, #22723 per-LV attribution Dec 26, #23147 host write cost model, #11059 cache=none, #22672 PromQL per-LV join, #13161 single-window IO measurements are worthless.

## Tools
- Prometheus: `homelab metrics query "<promql>" [--start T --end T --step 1h] [--json]`. Per-LV history: join `node_disk_*_completed_total{instance="pve-node-r730",device=~"dm-.*"}` with `node_disk_device_mapper_info{instance="pve-node-r730"}` on device (lv_name, vg_name). Bytes metrics are `node_disk_read_bytes_total` and `node_disk_written_bytes_total`.
- kubectl (read only), `homelab how "<task>"` for anything else (node shells, logs: `homelab logs query`).
- Host: `/usr/bin/ssh root@192.168.1.127` (call /usr/bin/ssh directly; a shell wrapper named ssh is broken in this session). bpftrace, blktrace and perf are NOT installed on the host; host-root.md used a private ftrace instance on block:block_bio_queue and /proc/<pid>/io.

## Rules
- READ-ONLY. No restarts, no kubectl writes, no config edits, no package installs, no deletes. Never restart NFS on the host. A temporary ftrace instance or a debug pod for reading is fine; remove it when done.
- Measure over several windows and compare with the 7-day distribution (memory #13161). Say what you could not measure.
- Someone else's API: none needed.

## Output
Write your report to the file named in your task. Lead with the answer. Then a ranked table: source, reads/s, writes/s, share of host ops, mechanism (which process, file, query or job), and evidence (the command). Then candidate cuts: what to change, estimated ops/s saved and how you estimated it, effort, risk, and anything that needs Viktor's decision. Return a summary of at most 25 lines to the caller, with the report path.
