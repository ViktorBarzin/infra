# R730 disk operations: the Dec 27 baseline research

These notes were measured on 2026-12-26 and 27, before the IOPS programme (`docs/plans/2026-12-27-iops-ci-programme.md`) changed anything. The plan's baselines come from them: 149 node-disk writes/s in the median hour, 8.6 etcd writes/s, 3,438 CronJob pods a day, about 4.1M Postgres primary reads a day, and 278 Postgres client backends.

| File | What it measured |
|---|---|
| `writes.md`, `reads.md` | Kubernetes node system-disk writes and reads, by operation |
| `host-root.md` | the Proxmox host's root LV |
| `etcd-cuts.md` | etcd writes by resource, and the cuts |
| `cronjob-list.md` | every CronJob, its pods a day, and the schedule cuts |
| `pg-reads.md`, `pg-memory.md` | the shared Postgres primary's disk reads and memory |
| `pooler-facts.md`, `pooler-reeval.md` | Postgres connections and the pooler options |
| `ci-waste.md`, `ci-design-facts.md`, `ci-volume-options.md` | CI pods, the relay pipelines and CI scratch volumes, which led to ci-route |
| `result-2026-12-29.md` | the programme measured against this baseline, one night after its last unit |

They lived in /tmp/node-iops while the programme ran; the capture scripts and raw data there were not kept. The follow-up after the programme is `docs/research/2026-12-29-r730-host-io/`.
