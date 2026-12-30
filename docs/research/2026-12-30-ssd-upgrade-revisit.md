# R730 NVMe upgrade, second look: what it would buy

Status: parked by Viktor on 2026-12-30 ("not really worth it, save it for
later"). Nothing bought. This updates
`docs/research/2026-11-12-ssd-upgrade-cost-benefit.md` with measurements from
2026-12-27 to 2026-12-30 and with the Flatcar worker layout that landed on
2026-12-28. Read-only throughout: Prometheus, ClickHouse session history,
`smartctl`, and timed `curl` and `crictl pull` runs.

## Verdict

A single used 4 TB U.2 NVMe would mostly buy **calm under load, not everyday
speed**. Most apps already serve from memory. The visible gains are in node
rebuilds, drains and host restarts, where the HDD mirror today slows the whole
cluster, plus the devvm, Loki searches and cold reads in a few apps.

## The pick, if revisited

| Item | Choice | Price seen 2026-12 |
|---|---|---|
| Drive | Intel P4510 4 TB U.2, used, one drive, no mirror | KahnServers £642 inc VAT (6-month warranty); creoserver NL €877 inc VAT (12-month); eBay US sellers £446-493 plus shipping and import VAT |
| Adapter | StarTech PEX4SFF8639, PCIe slot 6 (Gen3 x8) | £22, Amazon UK |

- One CPU, so only slots 5-7 work; slot 5 holds the Tesla T4. Gen4 drives gain
  nothing on this Gen3 platform.
- No mirror, by Viktor's decision. The HDDs are the backup tier; nightly file
  backups bound the loss to about 24 hours. Thin snapshots live in the same
  pool and do not survive a drive loss.
- Power-loss protection is the reason to prefer an enterprise drive over a
  consumer 990 Pro: Postgres, MySQL and etcd fsync constantly.
- Brand new (Micron 7450 PRO 3.84 TB, £2,400-2,900) buys nothing this
  workload needs.

## What would change

| Where | Today | After |
|---|---|---|
| Node rebuild or drain | 8-15 GB re-pull per node, 20-45 min of pods waiting; unpack is HDD IOPS-bound (316-388 writes/s per node, sdc ~81% busy); etcd WAL fsync p99 1-3 s, some evictions time out | Estimated 5-10 min; unpack becomes CPU-bound; etcd stays in ms |
| Host restart | App images read cold from HDD while every node boots | Faster app return; SSD layer copies already cut Calico's network-ready time from 224 s to about 80 s |
| devvm | IO pressure 14-20% average, p95 72% | Near zero. Upper bound about 6% of agent-hours. Its QEMU caps (60 MB/s, 400 read IOPS) must go too |
| Loki | 135 ms average read | Range queries several times faster |
| Nextcloud, Forgejo, Matrix, mail | 28-132 ms cold reads | Cold folders, repos and searches open at once |
| Postgres (sas pool) | 29 ms average on buffer misses; 99% hit rate | About 0.1 ms; only heavy queries (dawarich, wrongmove) feel it |
| Registry VM 220 | Cold blob reads 18-42 MB/s (40 MB/s cap) | About 1 s per image; lift the cap too |
| Nightly backups | sdc 96-100% busy 00:00-04:00 UTC | HDDs carry backups only |

Unchanged: Home Assistant, Immich browsing (thumbnails already on SSD), small
apps that fit in memory, model and API time, CI waits, internet image fetches.

## Measurements behind the table

**Agent time, 7 days to 2026-12-27** (ClickHouse transcripts, gaps capped at
30 min, sessions overlap): 507 agent-hours. Waits on CI, deploys and polling
174 h (34%); model plus API network 146 h (29%); cluster and network commands
92 h (18%); local commands 64 h (13%); local commands stalled on disk at most
29 h (6%). The disk figure is an upper bound from devvm IO PSI "some".

**Image pulls, 2026-12-30.** Registry blob reads from HDD 18-42 MB/s, from the
VM's page cache 160-250 MB/s. Node-side pull with the registry warm: 194 MB in
9 s, 232 MB in 25-29 s, 550 MB in 31 s. A single pull on a quiet node is
CPU-bound (vmstat: user 18%, sys 15%, idle 54%, iowait 8% on 8 cores); mass
pulls are HDD-bound (above). Parallel pulls were measured twice and give no
gain on HDD.

**Worker disk layout.** Flatcar node2-5 keep only the 30 GB OS disk on the
850 EVO (about 1 GB/day each). `/var/mnt/data` (containerd, logs, kubelet,
CI scratch) is the 256 GB HDD disk, 70-110 GB/day each. node1 (Ubuntu, GPU) is
fully on HDD at 82 GB/day; Viktor chose to leave it.

**Fit and wear.** Hot set about 2.5 TB of 3.7 TB (66%). Everything together
writes about 0.8 TB/day, inside a P4510's rated endurance for many years.

## Free options checked

- **Defragmenting:** no. Reads are small and random, so seek time dominates;
  thin-pool layout cannot be defragmented in place; rewriting blocks under
  about 230 daily snapshots grows the pool.
- **850 EVO as an lvmcache for the devvm:** works (attach about 2 s, tested
  2026-09-12), but at 150-220 GB/day of devvm writes it reaches the 150 TBW
  warranty limit in about 1.2 years. Dropped.
- **Registry on the 850 EVO:** fits (66 GB, 18 GB/day) and is safe (nodes
  fall back to upstream), but saves only 5-9 s per cold image.
- **850 EVO wear today:** 44.8 TB written, 4% wear, 5-10 GB/day steady,
  about 105 TB left to the warranty limit.
