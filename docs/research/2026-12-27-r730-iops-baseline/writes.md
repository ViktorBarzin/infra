# What still writes to the k8s node system disks, by operation (2026-12-27)

Goal: cut write IOPS on the Sofia R730 by finding what writes to the six node system disks and which node-wide settings cut those writes. Read-only investigation. Every number has a node, a window and a unit. "Ops" means disk requests the guest issued: data writes plus standalone flushes, which is what guest `/proc/diskstats` counts as writes.

## Method

- bpftrace on all six nodes at once, 300 s each, tracing:
  - `block_rq_issue` on the root disk: every request, with rwbs, sector and comm.
  - `block_bio_queue`, tagged with the inode of the enclosing `ext4_writepages` call, which ties each writeback request to a file.
  - `ext4_sync_file_enter` and `ext4_sync_fs`, with cgroup.
  - `jbd2_start_commit` and `jbd2_run_stats`.
  - `ext4_mark_inode_dirty`, by inode and calling function.
  - `inode_update_time` (7.0) or `generic_update_time` (6.8): atime against mtime/ctime.
  - File names from the in-memory dentry chain. `debugfs ncheck` was not used because it would scan 0.2-4 M inodes from the HDDs.
- Each write request is classified by sector against the fs layout: `dumpe2fs -g`, plus the journal extents from `debugfs -c -R 'ex <8>'`. The classes are journal, inode table, block/inode bitmap, group descriptors, superblock and other. An inode-table write is attributed to the inodes in that 4 KiB block that were dirtied in the 120 s before it.
- Scripts are in `/tmp/node-iops/trace/`: `iops.bt`, `run.sh`, `analyze.py`, `writers.py`, `model.py`. Raw output is in `n0..n5` (window 3), `n0b n1b` (window 2) and `n4a n5a` (window 1). Per-node reports are in `*/report.txt`.
- Windows (UTC):

| Window | Time | Nodes |
|---|---|---|
| w1 | 14:20:39-14:25:54 | node4, node5 |
| w2 | 14:28:14-14:33:26 | master, node1 |
| w3 | 14:35:30-14:40:43 | all six |

  The 0.25 runs failed in w1, and a logind `RemoveIPC` cleanup of `/dev/shm` broke four nodes in w2. So w3 is the one window with all six nodes at once, and four nodes have a second window.

### Reconciliation with the disk

Guest diskstats counts an fsync's empty PREFLUSH write as a completed write. The block layer finishes it without issuing it; the device sees it only as the `FF` flush. A jbd2 commit block (`WFSM`, FUA) carries its own preflush. So:

disk writes = data write requests + (flush requests - FUA commit writes)

With that rule the trace matches diskstats in every window:

| node | w | diskstats writes | trace (data + standalone flush) | match |
|---|---|---|---|---|
| master | w3 | 9441 | 7645 + 1764 | 99.7% |
| master | w2 | 8428 | 6606 + 1803 | 99.8% |
| node1 | w3 | 2290 | 2274 + 0 | 99.3% |
| node1 | w2 | 3281 | 3089 + 181 | 99.7% |
| node2 | w3 | 3250 | 2939 + 300 | 99.7% |
| node3 | w3 | 633 | 607 + 22 | 99.4% |
| node4 | w3 | 1696 | 1684 + 12 | 100.0% |
| node4 | w1 | 1716 | 1666 + 48 | 99.9% |
| node5 | w3 | 7978 | 7226 + 740 | 99.8% |
| node5 | w1 | 8248 | 7722 + 495 | 99.6% |

Without the flush rule, master reconciled at only 78%. The missing 22% is etcd's empty flushes.

### Guest against host

The host LV counts more operations than the guest: host/guest is 1.20-2.55 over 24 h and 1.20-2.19 over 3 h, per node.

| node | host/guest, 24 h | host/guest, 3 h |
|---|---|---|
| master | 1.20 | 1.20 |
| node1 | 2.55 | 1.47 |
| node2 | 1.84 | 1.51 |
| node3 | 1.79 | 2.19 |
| node4 | 1.52 | 1.23 |
| node5 | 1.99 | 1.57 |

On master, where etcd's small synced writes dominate, the ratio is a steady 1.20. That fits each guest flush, including a commit's preflush, also arriving as a host write (inferred). The higher ratios on the workers probably come from large writeback bursts being split on the host (guess, not traced). So a guest op saved is worth about 1.2-1.5 host ops for the small writes discussed here.

### These windows are quieter than the baseline

On a Sunday afternoon the guest disk writes in w3 summed to 83.4/s. The host LVs in the same minutes (14:34:56-14:40:56) summed to 107.7/s:

| node | guest | host |
|---|---|---|
| master | 31.1 | 36.0 |
| node1 | 7.5 | 8.2 |
| node2 | 10.8 | 19.5 |
| node3 | 2.1 | 4.2 |
| node4 | 5.7 | 6.7 |
| node5 | 26.3 | 33.0 |

The 24 h host median is 149/s. node4 ran 6.7 host writes/s against its 38.9 median, so CI was idle and the CI step pods are not in these traces. node3 ran 4.2 against 12.6. Between two windows, master moved 27.7 to 31.1, node4 5.7 to 5.7, node1 11.5 to 7.5 and node5 32.1 to 26.3. Treat each per-node figure below as one or two samples of a bursty load (memory #13161).

## Top contributors (guest ops/s)

| # | Writer | Node(s), window | Ops/s | Evidence |
|---|---|---|---|---|
| 1 | etcd WAL + db fdatasync | master w2/w3 | 32-34 | sync data 15-17, journal 5.7-7.4, standalone flush 5.9-6.0. Every WAL fdatasync forces a jbd2 commit: w2 had 862 commits and 862 `ext4_convert_unwritten_extents` calls on the WAL inode. The WAL is preallocated, so each fdatasync converts unwritten extents, which is a metadata change |
| 2 | containerd `meta.db` (bbolt fdatasync per transaction) | node5 w3 10.3; node2 w3 3.7; node1 w2 2.3, w3 0; node3 0.24; node4 0.17 | 7-17 total | 2.6 fdatasync/s on node5, about 3.6 data writes and 1 flush each. Bursty: 349 in 20 s at the 14:40 cron wave of 7 pods on node5, and 244 in 40 s around one `:latest` pull on node2 |
| 3 | Container log writeback (`/var/log/pods`) plus its inode-table share | node1 3.4-4.0, node4 2.2-2.6, node5 1.4-2.0, node2 1.3, node3 0.9, master 0.3 | 9.5-11 total | 28-41 log files per node written back at least 4 times in 300 s. On the 6.8 nodes most intervals are 4.5-6.5 s (next section) |
| 4 | Shared fs metadata: block bitmaps, group descriptors, directory and extent blocks | node5 5.8, node2 2.4, node1 1.75, node4 1.3, node3 0.4, master 0.4 | 12 total | home-location writes after each commit. Allocation from log appends, and snapshot create/delete from pod churn |
| 5 | Pod starts in general (containerd + kubelet + snapshot dirs + shared metadata) | node5 w3, about 13 pod starts in 300 s | 300-500 ops per pod start | 14.0 ops/s direct containerd/kubelet, plus up to 7.6 of shared metadata and deleted inodes. At about 3,190 Job pods/day (research doc, 7-day average) that is 11-18 ops/s cluster-wide (inferred). By bytes these pods were "<1 MB"; by ops they are not small |
| 6 | chrome-service `chrome-worker` BrowserMetrics `.pma` (mmapped) in the disk-backed `profile` emptyDir | node5 w3 2.1, w1 4.1 | 2-4 | writeback of the inode, every 5 s |
| 7 | containerd snapshotter `metadata.db` fdatasync | node5 w3 1.5, node4 w1 0.68, node1 w2 0.42 | 0.2-1.5 per node | |
| 8 | alloy-journal positions (`/tmp/alloy` in the container layer, fsync + rename every 10 s) | node4 w1/w3 | 0.23 direct, about 1.1 with what it forces | all 30 of node4's commits in each window came from it, against about 5 timer commits otherwise. The parent's 12:02 fix covered the DaemonSet, not this Deployment |
| 9 | trivy-server `fanal.db` fdatasync (emptyDir) | node2 w3 | 0.61 | 0.16 fdatasync/s |
| 10 | mailserver `check-for-changes` | node2 w3 | 0.49 | rewrite + rename every 2 s. The rename triggers ext4's replace-via-rename flush |
| 11 | paperless tika forked tmp file fsync | node2 w3 | 0.28 plus 30 forced commits | 0.10 fsync/s |
| 12 | nextcloud apache2 synced writes | node2 w3 | 0.25 | |
| 13 | eurooffice Postgres WAL inside the container rootfs | node2 w3 | 0.13 | `pg_wal` on overlay |

Also seen:

- runc exec creates and deletes `/tmp/runc-process*` once per exec probe or `kubectl exec`. That was about 1.2/s on node4 in a 90 s sample: metadata churn, cost not separated.
- A burst of about 1,200 atime updates by a `cat` process on node1 and node4 in w3. Source not identified.

## The kworker metadata writeback ("WM"), explained

- **What it is.** WM requests are ext4 metadata blocks written to their home location after a jbd2 commit has made them dirty in the block-device page cache. Per node in w3:

  | node | inode table | dir/extent | bitmaps + GDT + sb |
  |---|---|---|---|
  | node5 | 3.32/s | 3.75/s | 2.0/s |
  | node4 | 2.11/s | 0.51/s | 0.77/s |
  | node1 | 1.94/s | 0.30/s | 1.46/s |
  | node2 | 1.35/s | 1.51/s | 0.92/s |

  Each commit is followed by a burst of them at the next flusher wake-up. On node4 the bursts come every 10 s, matching alloy-journal's forced commits: 20/2/23/2 per 5 s bucket.

- **Whose inodes fill the inode-table blocks.** Container log files are the largest share on every node except node1 w3:

  | node, window | container logs |
  |---|---|
  | node1 w2 | 0.65/s |
  | node4 w1 | 0.67/s |
  | node4 w3 | 0.61/s |
  | node5 w3 | 0.64/s |
  | node5 w1 | 0.89/s |
  | node2 w3 | 0.48/s |
  | node3 w3 | 0.17/s |
  | master w3 | 0.16/s |

  Each writeback of an appended log allocates blocks under delayed allocation. That journals the inode size and extent, the block bitmap and the group descriptor. Next come kubelet files and emptyDirs: node1 w3 1.29/s, node5 w1 0.83/s, node4 w3 0.56/s. Then come deleted or unnamed inodes from snapshot and container removal (node5 0.78-1.39/s), and overlay upper dirs such as the containers' `/tmp`.

- **Timestamps alone are a small share.** Inode-table blocks whose dirtied inodes changed only through `ext4_dirty_inode`, that is atime or mtime and nothing else, were 2-8% of inode-table writes in w1/w2. In w3 they were 45-54% on node1 and node4, during the `cat` atime burst.

  | node, window | blocks dirtied by timestamps only |
  |---|---|
  | node4 w1 | 17/353 |
  | node5 w1 | 110/1342 |
  | master w2 | 7/130 |
  | node1 w2 | 27/444 |
  | node1 w3 | 262/583 |
  | node4 w3 | 344/633 |

  On the 7.0 nodes the trace saw almost no atime updates: master and node3 none, node2 under 0.01/s, against 18.8, 13.9 and 24.4 mtime/ctime updates/s. On the 6.8 nodes it saw 4.8-7.1 atime updates/s.

## The finding that drives the main lever: the 6.8 nodes write hot files every 5 s

Same sysctls on all six (`dirty_expire_centisecs=3000`, `dirty_writeback_centisecs=500`, checked at the start). Below are the intervals between writebacks of the same inode, for inodes written back at least 4 times in a window:

| node (kernel) | windows | intervals 4.5-6.5 s | 25 s or more |
|---|---|---|---|
| node1 (6.8.0-117) | w2, w3 | 695/1113, 588/965 | 62, 83 |
| node4 (6.8.0-163) | w1, w3 | 295/556, 245/464 | 113, 108 |
| node5 (6.8.0-163) | w1, w3 | 234/705, 139/520 | 76, 80 |
| master (7.0.0-56) | w2, w3 | 0/45, 0/52 | 45, 52 |
| node2 (7.0.0-56) | w3 | 0/238 | 182 |
| node3 (7.0.0-56) | w3 | 0/195 | 183 |

On 6.8, a continuously appended file stays expired once it first expires. It is then written at every flusher wake-up, which is every `dirty_writeback_centisecs`. One nginx log on node4 was written at 102, 5218, 10850, 15970 ms and so on. On 7.0, the same kind of file is written about once per `dirty_expire`. The mechanism inferred is the old `dirtied_when` being kept when an inode is redirtied during writeback. I have not bisected which kernel change fixed it. The measured effect is enough to act on: node1 wrote 3.5-4.5 data writeback ops/s for its logs, node3 wrote 0.9.

## Node-wide levers, estimated for all six nodes

Estimates come from a collapse model (`model.py`). It assumes async writeback runs once per T seconds and each dirty block is written once per window, with adjacent blocks merged. Checked against the measurement: at T=5 the model gives node1 3.36 vs 3.51 measured, node4 1.75 vs 1.76 and node4 w1 2.05 vs 2.05. It under-predicts node5, which has background writeback, by 0.5-2/s, so savings use model-to-model deltas. The ranges span the windows.

| Rank | Lever | Guest ops/s saved, six nodes | How estimated | Risk | Where |
|---|---|---|---|---|---|
| 1 | `vm.dirty_writeback_centisecs` 500 -> 3000, `dirty_expire_centisecs` stays 3000 | **5.4-7.2** (about 6.5-11 host): node1 2.2-2.7, node4 1.3-1.5, node5 1.9-3.1, the 7.0 nodes about 0 | data T5->T30, plus metadata T5/T10->T30 on the 6.8 nodes | Low. Unsynced writes reach disk up to about 30 s later. Bulk writes still flush at once through `dirty_background_ratio`. Applies to the PVC filesystems in each VM too, which saves more there (unmeasured) | `playbooks/k8s-node-tuning.yml`, sysctl play (writes `/etc/sysctl.d/99-k8s-node-tuning.conf`). Live, no reboot |
| 2 | Both at 6000 instead (T about 60 s on every node) | **9-11.6**: 6.8 nodes 7.7-10.4, 7.0 nodes about 1.2 | data and metadata T->60 | Low-medium. Up to about 1-2 min of unsynced writes lost on a crash. One larger burst a minute | same play |
| 2b | Alternative to 1 for the 6.8 nodes: run the 7.0 kernel that master, node2 and node3 already run | about the same as 1 (measured difference between kernels) | | Medium: three reboots, and node1's NVIDIA DKMS module must build for 7.0 | `playbooks/k8s-node-tuning.yml` patching/kernel tasks, plus the GPU driver play for node1 |
| 3 | `noatime`, or `lazytime` (lazytime also drops mtime-only updates) | 0.5-2.3, almost all on the 6.8 nodes | timestamp-only inode-table blocks, w1-w3 | Low. tmpfiles ageing falls back to mtime | fstab task in `playbooks/k8s-node-tuning.yml`: the `replace:` string `errors=remount-ro,commit=60` and the remount command |
| 4 | ext4 `commit=60` -> 300 | under 0.5 | timer commits are about 5 per 300 s per node. Most commits are forced by fsync: master 2.9-3.7/s (etcd), node5 0.5/s (containerd, shim, kubelet), node2 (tika), node4 (alloy-journal) | Up to 5 min of metadata lost on a crash, for almost nothing | same fstab task. **Not worth it** |
| 5 | containerd bbolt `no_sync = true` (`plugins.'io.containerd.metadata.v1.bolt'`) | 7-17 in these windows (node5 10.3, node2 3.7, node1 0-2.3); the same pages then go through collapsed writeback | `meta.db` fdatasync data + flushes | **High.** `meta.db` holds containerd's images, containers and leases. An unclean shutdown can corrupt it, and recovery is wiping containerd state and re-pulling every image. I would not take it | containerd section of `playbooks/k8s-node-tuning.yml` |
| 6 | ext4 `fast_commit` | perhaps 7-11 on master (etcd's 2 journal writes per fsync) | not measured | Medium-high: needs `tune2fs` on an unmounted fs (offline), and the feature's maturity is untested here | offline per node |
| - | kubelet `containerLogMaxSize/MaxFiles` | about 0 | a 10 MiB file at 1 KB/s rotates every 3 h. Per-file IOPS come from the writeback cadence, not size or rotation | | kubelet keys in the same playbook. No change |
| - | containerd `image_pull_with_sync_fs`, diff `sync_fs`, snapshotter `sync_remove` | 0 | already `false` on node4. The "synced writes during unpack" are bbolt `meta.db` fdatasyncs, not syncfs: syncfs counted 2-38 per window | | |

Levers 1 and 3 together leave the logs, as the largest async source, written about every 30 s on all six nodes. The forced commits stay, along with etcd, containerd `meta.db` and the per-app syncs.

## Per-app fixes worth doing (guest ops/s)

| App | Node | Ops/s | Fix | File |
|---|---|---|---|---|
| Cron and probe pods; `:latest` with `imagePullPolicy: Always` | node5, node2 mostly | 300-500 ops per pod start, about 11-18 ops/s cluster-wide (inferred) | fewer pod starts: fold the 5-10 min jobs into loops, pin by tag/digest | the stacks named in research doc section 5 (crowdsec, immich, technitium, redis, mailserver, woodpecker pvc-reaper, claude-agent fixer-tick) |
| chrome-service workers | node5 | 2-4 | `profile` emptyDir to `medium: Memory` with a size limit, or turn off persistent histograms | `stacks/chrome-service/pool.tf` (volume `profile`) |
| alloy-journal | node4 | about 1.1 | `alloy.storagePath` on a Memory emptyDir, as done for the DaemonSet | `stacks/monitoring/modules/monitoring/alloy-journal.yaml` |
| trivy-server `fanal.db` | node2 | 0.61 | Memory emptyDir for the cache, or accept it | `stacks/trivy-operator/main.tf` |
| mailserver `check-for-changes` | node2 | 0.49 | `/tmp` on a Memory emptyDir | `stacks/mailserver` |
| paperless tika tmp fsync | node2 | 0.28 + forced commits | `/tmp` on a Memory emptyDir | `stacks/paperless-ngx` |
| eurooffice Postgres in the rootfs | node2 | 0.13 | data dir on a PVC | `stacks/eurooffice` |
| etcd | master | 32-34 | none node-wide. fast_commit (lever 6) or a dedicated disk are the only structural options | |

## Gaps

- CI was idle in every window: node4 ran 5.7 guest writes/s against a 38.9 host median. CI step pods, buildkit and runner work are not measured here.
- Two windows at most per node, all within 20 minutes on one Sunday afternoon.
- Directory and extent blocks (1.5-3.75/s on node2 and node5) are not mapped to files. That needs `debugfs icheck`, which scans the inode tables from the HDDs.
- The 6.8-against-7.0 writeback difference is measured. Its kernel cause is inferred, not bisected.
- Per-pod-start cost comes from one 5-minute window on node5.
- `debugfs` without `-c` fails on node2 and node4 while mounted (bitmap checksum mid-update). Use `-c`.
- Node temp files: everything was written under `/dev/shm/iops` and removed at the end. `/dev/shm` files owned by `wizard` vanish when the last wizard session ends (`RemoveIPC`), which broke one run. Stage as root.
