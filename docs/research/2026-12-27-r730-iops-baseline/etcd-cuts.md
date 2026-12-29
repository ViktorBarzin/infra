# etcd write cuts at the source (measured 2026-12-27)

Read-only fact-finding. Nothing was changed.

## Method

- Two 10-minute `etcdctl watch --prefix / -w json` windows in the etcd pod, keys and revisions only (`/tmp/node-iops/capture.sh`), plus a `kubectl get events -A --watch-only` stream for reasons, and `etcdctl endpoint status` (raftIndex, revision) at both ends.
  - **Window A** 19:06:24-19:16:24 UTC: CI active (infra apply pipelines; 15 Woodpecker step pods and 13 local-path helper pods created).
  - **Window B** 19:17:59-19:27:59 UTC: little CI pod churn (2 step pods), but one apply pipeline relabelled 44 namespaces (restart-group rename), which set off a Kyverno and MetalLB cascade.
- A write is counted once per distinct revision. A lease revoke that deletes 30-60 expired events is 1 write, not 60.
- 24 h view: apiserver `etcd_request_duration_seconds_count{operation=~"create|update|delete"}` by resource. This counts what the apiserver sent to etcd, including failed creates, and excludes no-op updates. etcd's own counters (`job="etcd"`) for proposals and fsyncs.
- Attribution by client: the kube-audit stream in Loki (`{job="kubernetes-audit"}`). It does not log events, leases, endpoints, endpointslices or pod status.
- Analysis scripts: `analyze.py`, `analyze_events.py`; reports: `winA/report-*.txt`, `winB/report-*.txt`.

## Totals

| | raft entries/s | revisions/s | WAL fsync/s |
|---|---|---|---|
| 24 h | 8.57 | (mvcc put 7.63 + delete 1.14) | 6.90 |
| last 3 h (after today's lease tuning) | 9.22 | | 7.75 |
| Window A | 8.63 | 7.97 | |
| Window B | 7.71 | 7.05 | |

- Raft entries without a revision run at **0.66/s**: failed creates (409), lease grants and revokes, and compaction. A failed create is still a write transaction, so it goes through raft and the WAL. An etcd watch does not show it.
- fsync per raft entry: **0.93** at night (04-07 UTC: 6.13/6.58), 0.80 over 24 h, 0.67 in the busiest CI hour. A steady periodic write therefore costs about 0.9 fsyncs, and a bursty CI write costs less. Memory #22851: each fsync is about 3.4 disk writes on k8s-master.

## 24 h writes by resource (apiserver to etcd, 8.13/s total)

| resource | writes/s | share |
|---|---|---|
| leases | 3.10 (now 2.81, after today's tuning) | 38% |
| pods (update 0.88, delete 0.13, create 0.09) | 1.09 | 13% |
| events (create 0.82, patch 0.43) | 1.25 | 15% |
| Calico IPAM (blocks 0.34, handles 0.43) | 0.77 | 9% |
| tiers (all 409) | 0.27 | 3% |
| jobs | 0.30 | 4% |
| externalsecrets | 0.18 | 2% |
| resourcequotas | 0.17 | 2% |
| endpointslices + endpoints | 0.23 | 3% |
| masterleases (`apiServerIPInfo`) | 0.09 (+0.2 lease grant/revoke) | 1% (3.5% of raft) |

The pod-churn class (pods, events, IPAM, jobs, cronjobs, quotas, endpoints, PVC/PV) is **3.9/s, 48%**.

## Leases now (both windows agree to within 0.01/s)

| lease | every | writes/s |
|---|---|---|
| cnpg-system/db9c8771.cnpg.io | 2.0 s | 0.495 |
| pvc-autoresizer/49e22f61.topolvm.io | 2.0 s | 0.495 |
| kube-node-lease x6 | 10.2 s | 0.588 |
| kyverno x3 (9 s) + kyverno-health (10 s) | | 0.435 |
| KCM, scheduler, tigera-operator, proxmox-csi x3, nfs-csi x3 | 15 s | 0.60 |
| dbaas/pg-cluster-v18 (CNPG instance manager) | 10 s | 0.100 |
| kube-system/apiserver-* (identity lease) | 10.3 s | 0.097 |
| **total** | | **2.81** |

## Cost of one pod lifecycle

Measured in both windows: about **40 etcd writes per pod created** (38.5 in A, 42.9 in B). The parts:

- the pod object: 8-13 writes;
- Calico IPAM: 9 writes (5 handle, 4 block). The cluster is dual-stack, so the block writes are 2 per address family;
- the pod's events: 4-5;
- for a Job, add the Job object (about 6 writes), 3-4 Job and CronJob events, and 2 CronJob status updates;
- in a namespace with a `tier-quota`, add 2 ResourceQuota writes.

The brief's figure of about 20 per Job is about half the measured cost.

Pods created in 24 h (audit): about 7,000. Of these:

- **3,400 are Job pods.** 126 active CronJobs make 3,206 runs/day, and Trivy adds 392 scans.
- **2,253 come from CI.** Woodpecker makes 1,241 step pods, and local-path makes 1,012 helper pods, one to create and one to delete each 10G workspace PVC.
- The rest come from reboots, rollouts, `chrome-broker` (131) and the android-emulator crashloop.

## Events

- A large share of the "events" stream is not writes. Window A's API watch showed 670 event objects, but 252 of them were TTL deletions from 7 lease revokes. The real event writes were **0.70/s in A and 0.40/s in B**.
- About 75% of event writes are pod lifecycle: Pulled, Created, Started, Scheduled, SuccessfulCreate, Pulling, Completed, SawCompletedJob. Kubelet sends 49-55% of them.
- In these windows, Unhealthy was 3 per 10 min, FailedScheduling 6 (Woodpecker, "Insufficient memory" on the two CI nodes), and Preempted 0. The brief's busy hour (Unhealthy 492, Preempted 149) came from reboots. Preemption was fixed today by infra#351, which moved CI pods to tier-4-aux with preemptionPolicy Never.
- Repeating events in the last hour:
  - an orphan Pending Woodpecker PVC, `wp-01mavx58...`, emits WaitForFirstConsumer every 15 s: 1,242 times over 5.2 h, 0.067/s. The PVC reaper only deletes after 6 h.
  - android-emulator is in CrashLoopBackOff: 40 restarts in 52 min, re-pulling `:latest` on each restart. Its pod and event writes come to about 0.08/s.
  - kube-apiserver readiness and liveness probes return 500 (87/h plus 16/h). This is a symptom of etcd latency, not a cause.
  - each ESO SecretStore emits a "Valid" event every 4 min: 20 stores, 0.03-0.08/s.

## Ranked cuts

| # | source | writes/s now | cut at the source | saving/s | risk | where | kind |
|---|---|---|---|---|---|---|---|
| 1 | CronJob pod churn (3,206 runs/day) | ~1.5 | Move the 35 CronJobs that run every 30 min or more often (2,448 runs/day) into loops inside long-running pods, or run them at least an hour apart. The biggest are crowdsec `lapi-reconcile` and `ipv6-ban-widen` every 5 min (576 runs/day, 0.27/s); then immich-search-probe every 9 min, and redis-acl-sync and claude-agent fixer-tick every 10 min | 0.75 if hourly, 1.1 as loops | low per job, behaviour of each job changes | each stack's `kubernetes_cron_job_v1` | policy |
| 2 | CNPG operator lease | 0.49 | Drop `--leader-elect` (the flag defaults to false), set replicaCount 1 and use Recreate. This reverses the 2026-12-26 decision to run 2 replicas for webhook availability. The alternative is an upstream retry-period flag: 1.30 has none | 0.49 | Cluster create webhook down while its node reboots | `stacks/cnpg/modules/cnpg/main.tf` | policy |
| 3 | pvc-autoresizer lease | 0.49 | `LeaderElection: true` is hardcoded in `cmd/run.go`; there is no flag and no upstream issue. Upstream PR adding `--leader-elect`, then 1 replica; or replace with a PVC-usage alert | 0.49 | low, needs upstream | `stacks/pvc-autoresizer` | policy |
| 4 | CI local-path helper pods (1,012/day) | ~0.47 | Use a workspace provisioner that creates directories in-process. No Woodpecker setting controls the volume (`stacks/woodpecker/main.tf`) | ~0.47 | medium, new provisioner | `stacks/woodpecker` | design |
| 5 | node leases | 0.59 | kubelet `nodeLeaseDurationSeconds` 40 -> 120 (renew every 30 s), and KCM `--node-monitor-grace-period` 50 s -> 150 s | 0.39 | a dead node is noticed after ~2.5 min instead of 50 s | `playbooks/k8s-node-tuning.yml`, `stacks/rbac/.../kubelet-config-tuning.tf`, KCM args in kubeadm ClusterConfiguration | policy |
| 6 | dual-stack pod IPAM | 0.77 | Give pods single-stack addresses | ~0.35 | high, network architecture | `stacks/calico` | policy |
| 7 | masterleases | 0.30 raft | Each 10 s put gets a new etcd lease: 60 distinct leases in 60 puts, because the 15 s TTL is too short for lease reuse. Set `--endpoint-reconciler-type=none` on the single apiserver | 0.30 | nothing repairs the `kubernetes` Endpoints if they change; must go in ClusterConfiguration or kubeadm upgrade wipes it (memory #14092) | `stacks/rbac` | policy |
| 8 | Calico tier creates, all 409 | 0.29 | The calico-kube-controllers health check calls `EnsureInitialized` every 10 s, which creates the tiers default, kube-admin and kube-baseline without checking first (1,030/h, audit). Fix upstream (get before create). `healthChecks: Disabled` would also stop it but breaks the readiness status | 0.29 | low as an upstream fix | upstream projectcalico | **bug** |
| 9 | Kyverno leases | 0.44 | `--leaderElectionRetryPeriod` 9 s -> 30 s. No known flag for `kyverno-health` | 0.24 | slower failover | `stacks/kyverno` | policy |
| 10 | KCM and scheduler leases; 6 CSI sidecar leases | 0.13 + 0.40 | Set `--leader-elect=false` on KCM and scheduler (single control plane, in ClusterConfiguration). Set the CSI sidecars' retry period to 30 s | 0.13 + 0.20 | low | `stacks/rbac`, `stacks/proxmox-csi`, `stacks/nfs-csi` | policy |
| 11 | ESO | 0.20 + 0.03-0.08 events | Every refresh rewrites `status.refreshTime`: 703 refreshes/h against 704 writes/h audited. Move vault-kv from 1h to 6h (-0.08) and vault-database from 15m to 1h (-0.06; db-rotation-watcher already re-syncs on rotation). Set `--store-requeue-interval` from 5m to 1h (-0.03-0.07) | ~0.17-0.21 | slower propagation of secret changes | `stacks/external-secrets`, ExternalSecret defaults | policy |
| 12 | ResourceQuota usage | 0.17-0.25 | Quota admission and the quota controller write on every pod create and delete. Drop `tier-quota` in woodpecker and local-path-storage | ~0.1 while CI runs | CI is no longer capped | Kyverno generate-resourcequota policies | policy |
| 13 | apiserver identity lease | 0.10 | Renewal every 10 s is a compile-time constant. Only `--feature-gates=APIServerIdentity=false` (Beta in 1.35) removes it | 0.10 | medium, the option goes when the gate reaches GA | `stacks/rbac` | policy |
| 14 | android-emulator crashloop; orphan Pending CI PVC; apiserver probe 500s | ~0.08 + 0.067 + 0.02 | Fix the emulator startup, or let the idle sleeper scale it to 0. Have the reaper delete Pending PVCs that have no pod after about 30 min instead of 6 h | ~0.15 | low | `stacks/android-emulator`, `stacks/woodpecker` | **bug** |
| 15 | namespace relabel cascade | ~0.05 steady, 2.2 during today's relabel (31% of window B) | Each namespace label change costs about 31 writes: 5 Kyverno GeneratingPolicies (on namespace UPDATE, synchronize) create about 5.75 UpdateRequests of 4 writes each, and MetalLB 0.16.2 rewrites all 7 ConfigurationStates because it bumps `lastTransitionTime` on every reconcile with no status change. Fix MetalLB upstream; fire the policies only when the tier label changes | burst only | low | upstream metallb, `stacks/kyverno` | **bug** (MetalLB) |

The cuts at low and medium risk add up to roughly 3.5-4 of the 8.6 raft entries/s:

| group | items | saving/s |
|---|---|---|
| leases | 2, 3, 5, 9, 10 | ~1.9 |
| CronJobs | 1 | 0.75-1.1 |
| tiers and masterleases | 7, 8 | 0.6 |
| ESO | 11 | 0.2 |
| bugs | 14 | 0.15 |

That is about 45% of etcd's writes, or about 10 of k8s-master's ~33 disk writes/s.

## Knobs that do not cut at the source

- **kubelet `eventRecordQPS`/`eventBurst`** (now 50/100). Per-node event rates average about 0.1/s, so a cap low enough to matter drops ordinary lifecycle events at random.
- **EventRateLimit admission.** It is just as blunt: it rejects events with 429 and the clients drop them. It also needs an apiserver flag and an admission config on the single control plane.
- **`--event-ttl`** changes storage only. TTL deletions are batched per lease, so 7-9 revokes per 10 min is 0.015/s.

## Is a separate RAM etcd for events still worth it?

My view: no, not once the source cuts above are in.

- Today events are 0.4-1.25 writes/s, 5-15% of the total. A separate events etcd would remove only those writes.
- Most event writes are a side effect of pod churn. Cutting the CronJob and CI churn at the source removes those events too, and with them the pod, IPAM and Job writes. Each churned pod costs 40 writes, of which only about 5-9 are events.
- After the cuts, events would be roughly 0.3-0.5 of about 4.5 writes/s.
- A second etcd adds a static pod, certificates, `--etcd-servers-overrides`, and another item for each kubeadm upgrade to wipe.

## Not etcd, but on the same disk

The kube-apiserver audit log (`/var/log/kubernetes/audit/audit.log`, about 415 MB/day) is written to k8s-master's disk. It is not part of the etcd count.
