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
