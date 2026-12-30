# What generates disk operations on the Sofia R730 (2026-12-29)

Measured read-only on 2026-12-29, after the Dec 27-29 IOPS programme (`docs/plans/2026-12-27-iops-ci-programme.md`) landed. The dev machine (VM 102) was out of scope.

Steady load on the HDD pairs (sdc + sdd) is about 500 operations per second: about 350 outside the dev machine and 150 on it.

| Owner | Ops/s | Detail |
|---|---|---|
| Postgres, primary and replica (SAS) | ~116 | `sas.md` |
| Kubernetes node disks | ~97 | `nodes.md` |
| Other SAS volumes: Garage, buildkitd, ClickHouse, Renovate cache, MySQL, Redis | ~70 | `sas.md` |
| Host LVs and small VMs: thin-pool metadata, root, Vault, Windows VM, Loki, NFS | ~48 | `host.md` |
| Nightly backups and the Immich integrity check, averaged over the day | ~18 | `host.md` |

Each report ends with candidate cuts and their estimated savings; together about 80 ops/s. `brief.md` is the shared brief the three investigations worked from. Their scratch scripts lived in /tmp and were not kept.

Two counting rules from this work: guest flushes on the write-through PERC mirrors show up as host LV writes but cost the disks nothing (`sas.md`), and per-LV history must be joined through `node_disk_device_mapper_info` at every step, because dm numbers are reused (`host.md`).

## Results: first day after the 2026-12-29 cuts (measured 2026-12-30)

The database mirror (sdd) carries about half the operations it did before: a median of 49 ops/s, against 95-163 in the same hours on 12-22, 12-23 and 12-28. Postgres's steady writes fell by about 70%. The HDD mirror (sdc) did not fall. Two other sessions' work fills it: the dev machine (median 274 ops/s) and VM 301's data copy (median 112 ops/s until it finished on 12-30 at about 00:00).

| Owner (median ops/s per 10 min) | 12-22 / 12-23 / 12-28 | After, 12-29 to 12-30 | Change against 12-28 |
|---|---:|---:|---:|
| Postgres, both copies | 64 / 68 / 66 | 19 | -70% |
| Postgres writes only | 54 / 56 / 60 | 16 | -73% |
| Other SAS volumes | 45 / 84 / 49 | 24 | -52% |
| Kubernetes node disks | 161 / 1,027 / 236 | 92 | -61% |
| Host LVs, registry and small VMs | 94 / 74 / 172 | 82 | -53% |
| Dev machine (VM 102) | 179 / 188 / 241 | 274 | +14% |
| VM 301 data copy | 0 / 0 / 0 | 112 | new |
| Physical sdd | 95 / 163 / 120 | 49 | -59% |
| Physical sdc | 477 / 1,040 / 705 | 656 | -7% |

Per cut, where the data can separate it:

- Postgres `synchronous_commit=off` and `wal_writer_delay=1s`: Postgres volume writes fell from a median of 54-60 to 16 ops/s, about 40 ops/s at volume level against an estimate of about 20. Part of this was flushes that cost the write-through mirror nothing, so the physical saving is smaller. The sdd row is the physical bound.
- MySQL idle flushing, Redis `appendfsync no` and the ClickHouse batching: the other SAS volumes fell from 45-84 to 24. The data does not split this between the three changes.
- Node writeback every 30 s, Flatcar data disks `commit=60`, the OpenEBS log flag and the etcd 5 s backend batch: summed median writes on the six node disks fell from about 96 (12-28) to 46, and k8s-master's from 25 to 17. 12-28 still had Ubuntu CI workers that were rebuilt as Flatcar that night, with their OS disks moved to the SSD. That move and these cuts cannot be told apart.
- Host root `noatime,commit=60`, promtail and `LogLevelMax`: the root LV median fell from 6.0 to 2.5 ops/s, against an estimate of 2-3.
- Immich integrity checks weekly: not measurable yet. The weekly run was on 12-30 at 03:00 UTC, inside the gap below.

Method: per-LV `node_disk_{reads,writes}_completed_total` rates over 10-minute steps, joined to `node_disk_device_mapper_info` at every step and mapped to owners through each LV's PV claim, as in the sections above. The same hours of the day are compared, 12:40-02:00 and 09:10-12:00 UTC, because Prometheus has no data on 12-30 from 02:00 to 09:00. That gap covers the planned cold-start test (all six Kubernetes VMs restarted at 03:31 UTC) and the loss of 06:30-09:00 when prometheus-server was replaced at about 09:00 (its WAL is on tmpfs). Medians are used because one-off pulls and rebuilds move the means by several times. Single days are noisy (memory #13161), so the three reference days are shown as a range.

Checked live on 2026-12-30, after the cold-start test, and all still in place: `vm.dirty_writeback_centisecs=3000` on all six nodes, `commit=60` on the Flatcar data disks and node roots, etcd `--backend-batch-interval=5s`, trivy-operator `OPERATOR_SCANNER_REPORT_TTL=168h`, OpenEBS `--logtostderr=true`, Postgres `synchronous_commit=off` and `wal_writer_delay=1s` on primary and replica with no per-database override, MySQL `innodb_idle_flush_pct=0` and `innodb_flush_log_at_trx_commit=2`, Redis `appendfsync no`, Renovate every 3 h (`RUN_EVERY_HOURS=3`), host root `noatime,commit=60`, promtail `sync_period: 60s`, `LogLevelMax=5` on the three minutely units, Wrongmove `enrich.images.prune` at `17 6 * * *`, and the Immich missing-file and untracked-file checks at `0 03 * * 3`. Landing commits: 047fde083, a92f7361f, 4d07763ca, a51154361 (then 25d31116a), 504c953dc, bde367783, e426dd0f6, 8b02c2b1e, 27de7e54f, 3df98e8fe.

Not measured: the Flatcar `rebuild_pending` output (the read timed out); the live mounts above show the result it tracks.
