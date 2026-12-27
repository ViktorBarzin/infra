# R730 disk operations by owner, 2026-12-27

Viktor asked to cut the R730's disk operations, starting with fixes that apply
to every Kubernetes node. These four read-only investigations measured
operations per second, not bytes, because operations are what limit the HDD
pairs. They extend `docs/research/2026-12-26-write-sources.md`, which measured
bytes. Paths under `/tmp/` in them point to scratch data from the session and
no longer exist.

| File | Question | Answer in one line |
|---|---|---|
| `node-disk-writes.md` | What writes to the node system disks | etcd on k8s-master (32-34 ops/s), containerd `meta.db` syncs at pod starts, and container-log writeback every 5 s on the kernel 6.8 nodes |
| `node-disk-reads.md` | What reads from them | containers pinned at their memory limit re-reading their own files, about 100 reads/s averaged over 7 days |
| `postgres-reads.md` | What reads from the shared Postgres primary's disk | batch jobs (backup, Dawarich, Wrongmove); app traffic is 4-5 reads/s |
| `pve-root.md` | What reads from the Proxmox host's root LV | a one-off load test; steady load is 7 writes/s |

Changes made from these the same day: the Alloy DaemonSet and alloy-journal
keep their read positions in RAM, the NFS CSI sidecars and the gpu-operator
renew their leases less often or not at all, three memory limits were raised,
and the `ContainerMemoryThrashing` alert was added. A
`vm.dirty_writeback_centisecs` 500 to 3000 canary on k8s-node5 was
inconclusive and was not rolled out.
