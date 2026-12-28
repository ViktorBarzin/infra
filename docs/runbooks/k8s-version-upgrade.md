# K8s Version Upgrade Pipeline

## Overview

Kubernetes component versions (`kubeadm`/`kubelet`/`kubectl`) on the 7 K8s
nodes (k8s-master + k8s-node1..6) are upgraded automatically by a weekly
detection CronJob that seeds a chain of small phase Jobs. Each Job is **pinned to a node that is NOT its
drain target** — so no pod in the chain can preempt itself.

The chain (weekly Sunday 21:00 UTC; moved from 23:00 on 2026-11-10 so it usually finishes before the host's nightly backup chain at 00:00 UTC):

```
detection CronJob → preflight Job → master Job → one worker Job per worker (enumerated live) → postflight Job
```

This is **independent** of the OS-side `unattended-upgrades + kured`
pipeline (see `k8s-node-auto-upgrades.md`). They do not share rollouts.
Schedules can overlap (kured runs daily 02:00-06:00 London; detection
here runs weekly Sunday 21:00 UTC) — when a kured reboot lands within 24h of the
Sunday detection, the `RecentNodeReboot` alert in the Upgrade Gates
group blocks the version-upgrade preflight, so the chain self-defers
to the next Sunday rather than rolling on top of a half-fresh node.

**Shared node lock (2026-11-10).** Every master and worker phase holds
kured's own node lock, the `weave.works/kured-node-lock` annotation on the
`kured/kured` DaemonSet, as `k8s-upgrade-chain` (TTL 3 h), from before its
drain until the phase exits after the soak (`take_node_lock` /
`release_node_lock` in `upgrade-step.sh`, helper `scripts/kured-lock.sh`).
kured skips its reboot while anyone else holds it, and the Proxmox host's
nightly backup chain waits for it before starting the dumps. A phase that
finds the lock held waits up to 3 h, then aborts. To see the holder:
`kubectl get ds -n kured kured -o jsonpath='{.metadata.annotations.weave\.works/kured-node-lock}'`.

## Architecture

```
k8s-version-check CronJob   (weekly Sunday 21:00 UTC, k8s-upgrade ns, SA: k8s-upgrade-job)
  │ kubectl get nodes  → running version
  │ ssh master 'apt-cache madison kubeadm'  → latest patch (within current minor)
  │ HEAD pkgs.k8s.io/.../v<NEXT_MINOR>/deb/Release  → next minor available?
  │ push k8s_upgrade_available{kind,running,target} → Pushgateway
  │
  ▼ if a target is detected
envsubst on /template/job-template.yaml  | kubectl apply -f -
  │ creates k8s-upgrade-preflight-<target_version>
  ▼

Job 0 — preflight       (pinned: k8s-node1, +nvidia.com/gpu:NoSchedule toleration)
  ├── compat-gate: addon/API/containerd support for target (else BLOCK-actionable+alert / HOLD-quiet)
  ├── All nodes Ready + no Mem/Disk pressure (Opportunistic workers excepted)
  ├── halt-on-alert (kured-style ignore-list)
  ├── 24h-quiet baseline (no Ready transitions <24h ago)
  ├── kubeadm upgrade plan matches target (skipped when master already at target — partial-resume)
  ├── apiserver-OIDC drift check: kubeadm upgrade diff drops --authentication-config? → Slack WARN (recoverable; not a block)
  ├── reclaim kubeadm scratch: prune /etc/kubernetes/tmp/kubeadm-backup-* >3d on master (kubeadm leaks ~400MB etcd-db backups)
  ├── Push k8s_upgrade_in_flight=1, k8s_upgrade_started_timestamp=$(date +%s)
  ├── Trigger backup-etcd Job, wait, verify snapshot byte count
  ├── SSH master: containerd skew fix (if master < workers)
  ├── SSH all 6 nodes: apt repo URL rewrite (only kind=minor)
  └── spawn_next → k8s-upgrade-master-<target_version>
  ▼

Job 1 — master upgrade  (pinned: k8s-node1)
  ├── halt-on-alert recheck (no firing alerts)
  ├── wait for CNPG instances ready, cordon, then drain k8s-master (predrain_unstick deletes PDB-blocked pods; CNPG pods left to switchover, operator restarted if a primary is stuck 5 min)
  ├── ssh wizard@k8s-master 'bash -s' < /scripts/update_k8s.sh -- --role master --release X.Y.Z
  ├── kubectl uncordon k8s-master; wait Ready + version match
  ├── verify control-plane pods Running
  ├── halt-on-alert recheck (allows RecentNodeReboot)
  └── spawn_next → k8s-upgrade-worker-<v>-k8s-node4
  ▼

Job 2 — worker k8s-node4 (pinned: k8s-node1)
Job 3 — worker k8s-node3 (pinned: k8s-node1)
Job 4 — worker k8s-node2 (pinned: k8s-node1)
  (identical pattern: halt-on-alert wait 30m → drain → ssh script → uncordon → 10-min soak → spawn_next)
  (the soak ignores KubeletRunningContainersDrop for the node it just drained, nothing else; docs/architecture/automated-upgrades.md)
  ▼

Job 5 — worker k8s-node1 (pinned: k8s-master + control-plane toleration)
  └── spawn_next → k8s-upgrade-postflight-<target_version>
  ▼

Job 6 — postflight       (no pinning)
  ├── Verify all 5 nodes at target version
  ├── Verify no firing Upgrade Gates alerts
  ├── Compute pod-ready ratio (should be ≥ 0.9)
  ├── CoreDNS to kubeadm's image for the target (coredns-sync.py, forward only),
  │   then its required anti-affinity back from kube-system/coredns-affinity
  ├── Clear k8s-upgrade-* annotations on namespace
  ├── Push k8s_upgrade_in_flight=0, k8s_upgrade_snapshot_taken=0, k8s_upgrade_started_timestamp=0
  └── Log: ✅ K8s upgrade complete (the Monday report shows it in Slack)
```

**What reaches Slack** (since 2026-11-10, Viktor: success and info to logs,
failures still post): only ABORT, DEFERRED, the kill-switch HALTED line, WARN
and postflight FAIL lines. Progress and success lines ("Draining k8s-node2",
"Running update_k8s.sh on ...", "Soaked clean (10 min)", "upgrade complete")
go to the Job's log with the same `[k8s-upgrade-<phase>:<node>]` prefix; read
them in Loki with `{namespace="k8s-upgrade"} |= "[k8s-upgrade-"`.
`scripts/test_upgrade_step_slack.py` keeps it that way.

**Pin choices summarised** (dynamic since 2026-06-17 — no hardcoded node list):
- The **master-drain Job** runs on the first worker (the "runner"); since it
  drains the control-plane node, it must not run there.
- **Every worker-drain Job** runs on **k8s-master** (already upgraded by then),
  with a `node-role.kubernetes.io/control-plane:NoSchedule` toleration — so a
  Job never runs on the node it drains (self-preemption invariant).
- The worker set + order come from `kubectl get nodes` at runtime
  (`worker_nodes` / `next_pending_worker` in `scripts/upgrade-step.sh`), so
  **adding a node needs no change** — the chain upgrades every worker still
  off-target, then runs postflight. SSH uses node IPv4 InternalIPs (no DNS needed; the v6 one is skipped).
- **Opportunistic workers are not in the chain** (label
  `node-role.viktorbarzin.me/opportunistic`, ADR-0045; the first is
  `dell-worker`). Every node listing in `upgrade-step.sh` and the detection
  CronJob's oldest-kubelet probe leave them out: the readiness, pressure and
  settle gates, the worker sequence, the containerd skew probe, the apt repo
  rewrite and the postflight version check. They are offline for days by
  design. After the chain finishes, upgrade each one by re-running
  `playbooks/physical-node.yml` with the new pinned version
  (`docs/runbooks/physical-node.md`). Until then it runs an older kubelet,
  which Kubernetes allows up to three minor versions behind the API server;
  `K8sVersionSkew` and the healthcheck's node check leave it out too.
  `test_upgrade_step_opportunistic.py` fails if a new `get nodes` misses the
  exclusion.
- **Flatcar workers are upgraded in place** (`stacks/k8s-flatcar-workers`).
  They have no apt: the worker phase runs `scripts/update_k8s_flatcar.sh` on a
  node whose kubelet reports a Flatcar `osImage`. It swaps the kubelet's
  system extension, runs the new `kubeadm upgrade node` and reboots the node;
  the phase uncordons it once the new boot is Ready. The apt-only steps (the
  containerd skew probe, the minor-upgrade apt repo rewrite) skip Flatcar
  workers, and preflight holds while the target's extension is missing from
  the Flatcar sysext bakery's `SHA256SUMS` (`docs/runbooks/flatcar-workers.md`,
  "Upgrade Kubernetes"). `test_upgrade_step_flatcar.py` checks the selections.

### Auto-upgrade compat gate

The chain now attempts **patch AND minor** upgrades autonomously — but before any
mutation, `phase_preflight` runs `compat-gate.py` **FIRST** and **REFUSES (blocks)
the upgrade** if any of these hold for the detected target:

- a **critical addon's running version doesn't support the target k8s minor**
  (running version > the addon's highest-supported minor in the compat matrix),
- an **in-use deprecated API is removed at/before the target** — measured live
  from `apiserver_requested_deprecated_apis` (something is still calling a
  group/version that the target k8s drops), or
- a **node's containerd is below the target's floor** (the minimum containerd the
  target k8s requires).

The addon check is **scoped to minor jumps**: a target **at or below the running
k8s minor** (a patch) crosses into no new minor, so the running cluster is itself
proof the installed addons work there — `compat-gate.py` skips the addon ceilings
when `target_minor <= running_minor`. (Without this a conservative ceiling such as
ESO 0.12 → 1.31 would false-block a 1.34.x **patch** on a cluster already running
1.34 — fixed 2026-06-20.) The deprecated-API and containerd checks are naturally
inert for a patch (no API removal or containerd floor occurs inside a minor).

This is the **"auto-upgrade when we can, halt + alert when we can't"** contract.

**The gate classifies each refusal** (2026-06-28) so it only cries wolf when
there's something to do — `compat-gate.py` exit code + a `[TAG]` on every reason:

- **`[ACTIONABLE]`** (exit 2) — a newer version of the lagging addon **exists in
  the compat matrix** and upgrading it would clear the block (or an in-use
  deprecated API must be migrated / a node's containerd bumped).
- **`[WAITING]`** (exit 4 = held) — **no released addon version supports the
  target yet** (e.g. kyverno/ESO behind a brand-new k8s minor). Only an upstream
  release can clear it.
- **`[PINNED]`** (exit 4 = held) — a supporting version exists but the addon is
  **deliberately pinned** in the matrix (`"pinned": true`). No addon is pinned
  today; gpu-operator was until 2026-10-10, when chart v26.7.1 (supports up to
  k8s 1.37) landed against node1's 24.04 / 6.8.0-117 setup.
- **Held wins on a mix**: if any blocker is waiting/pinned the whole target is
  held — acting on the actionable ones wouldn't unblock it yet.

**On any refusal** the preflight pushes the verdict gauge (`k8s_upgrade_blocked=1`
for actionable, `k8s_upgrade_held=1` for held), sets `HALT_CHAIN` so the chain
doesn't advance, and **exits 0 — the Job Completes cleanly** (a refusal is a
decision, not a failure: no Failed Job, no `K8sUpgradeChainJobFailed`). It's
before any mutation, so no rollback. Reasons (grouped by class) appear in the
**morning weekly report**, not a per-run Slack.

- **Actionable** → `K8sUpgradeBlocked` fires (once, via alert-on-change). Clear
  it by doing the named upgrade/migration; the next weekly run proceeds.
- **Held** → **deliberately NO alert** — only the weekly report's `⏸️ HELD`
  line, because it can't be actioned now (a nightly alert would cry wolf). It
  clears itself once upstream ships support (refresh `addon-compat.json`) or the
  pin is lifted (delete `pinned`+`pin_reason`). The detector re-evaluates every
  night, silently re-spawning the refused-but-Complete preflight (so a cleared
  block is picked up next run, not after the 7d Job TTL).

The **compat matrix** lives in
`stacks/k8s-version-upgrade/scripts/addon-compat.json` — a map of `addon → highest
supported k8s minor`, populated from each addon's own compatibility docs. **Keep
it current**; the gate reads it on every run. Gate logic:
`stacks/k8s-version-upgrade/scripts/compat-gate.py`.

> **Both** detector probes against `pkgs.k8s.io` follow the 302 redirect via `-L`:
> the next-minor *availability* probe (`HEAD .../v<NEXT_MINOR>/deb/Release`) **and**
> the next-minor *patch* probe (`GET .../v<NEXT_MINOR>/deb/Packages`, which resolves
> the exact `X.Y.Z`). The Packages probe lacked `-L` until 2026-06-20 — `pkgs.k8s.io`
> 302-redirects every request, so without it curl returned an empty body,
> `NEXT_MINOR_PATCH` came back empty, and the detector silently fell through to
> "No upgrade needed". That is why the **2026-06-19 nightly run no-op'd** instead of
> resolving the 1.35 target. With both probes on `-L`, **minor versions are detected**
> and gated behind the compat check above before the chain acts on them.

## Components

### Shared resources (one-time, Terraform-managed)

| Resource | Purpose |
|---|---|
| **ConfigMap `k8s-upgrade-scripts`** | Mounts `/scripts/upgrade-step.sh` (universal phase body, dispatches on `$PHASE`) and `/scripts/update_k8s.sh` (per-node kubeadm/kubelet/kubectl upgrade body — same script the old manual loop used) in every Job pod. |
| **ConfigMap `k8s-upgrade-job-template`** | Mounts `/template/job-template.yaml` — universal Job manifest with envsubst placeholders. Rendered by upgrade-step.sh and the detection CronJob via `envsubst | kubectl apply`. |
| **ServiceAccount `k8s-upgrade-job`** | Used by both the detection CronJob and every chain Job. ClusterRole binding grants: nodes get/list/patch, pods/eviction create, pods delete, batch/jobs CRUD, PDB list (for predrain_unstick), CNPG clusters get/list (cnpg_wait_ready, cnpg_switchover_nudge), CronJob get (snapshot trigger), namespaces patch on `k8s-upgrade` only. Namespace-scoped Role binding grants secrets:get on `k8s-upgrade-creds`. |
| **ExternalSecret `k8s-upgrade-creds`** | Syncs `secret/k8s-upgrade/{ssh_key, slack_webhook}` from Vault. Mounted into every Job at `/secrets/k8s-upgrade`. |
| **CronJob `k8s-version-check`** | weekly Sunday 21:00 UTC. Probes apt + pkgs.k8s.io for target. If found, renders Job 0 from `job-template.yaml` and applies it. |

### Pushgateway metrics

Pushed by upgrade-step.sh during phase execution; observed by the
`Upgrade Gates` alert group in `stacks/monitoring/.../alert_rules/upgrade-gates.yaml`:

| Metric | Pushed by | Cleared by |
|---|---|---|
| `k8s_upgrade_in_flight` (1/0) | preflight Job (set to 1) | postflight Job (set to 0); **detection-CronJob reconcile** DELETEs the whole group when the latch is set with no active chain Job for >12h (leaked-latch self-heal, 2026-07-25) |
| `k8s_upgrade_started_timestamp` (epoch s) | preflight Job | postflight Job (set to 0); reconcile (group DELETE) |
| `k8s_upgrade_snapshot_taken` (1/0) | preflight Job (set to 1 after Job=`pre-upgrade-etcd-*` completes with `Backup done:` log of ≥1 KiB) | postflight Job (0) |
| `k8s_upgrade_blocked` (1/0) | preflight Job — set 1 on an **actionable** compat refusal (→ `K8sUpgradeBlocked`) | preflight (definitive each run; 0 when safe) / postflight (0) |
| `k8s_upgrade_held` (1/0) | preflight Job — set 1 on a **held** (waiting-upstream/pinned) refusal; **no alert** | preflight (definitive each run; 0 when safe) / postflight (0) |
| `k8s_upgrade_deferred{condition,detail}` (1/0) | preflight Job — set 1 when the target IS upgradable but the cluster is not quiet right now; **no alert** | preflight (definitive each run) / cleared to 0 by `record_blocked`, `record_held`, the compat-gate pass path and postflight |
| `k8s_upgrade_available{kind,running,target}` | detection CronJob | next detection run (overwrite) |
| `k8s_version_check_last_run_timestamp` | detection CronJob | (cumulative) |

### Upgrade Gates alerts (`Upgrade Gates` group in alert_rules/upgrade-gates.yaml)

- **`K8sVersionSkew`** — `count(count by (kubelet_version)(kube_node_info)) > 1 unless on() (<chain job>.active > 0)` for 15m (warning). Catches a half-done rollout **at rest** (master ahead of workers after an interrupted chain — the resting state a leaked-latch incident leaves). **REBUILT 2026-07-25**: the old expr keyed on `kubernetes_build_info{job=~"kubernetes-nodes|kubernetes-apiservers"}`, which is **not scraped anywhere**, so this alert could never fire and the half-done state had no working detector (RC5). Rebuilt on `kube_node_info.kubelet_version`. The `unless … active>0` guard suppresses it only during a genuinely-running phase (keyed on active>0, not mere series existence — lingering terminal Jobs do not mask a real skew); it fails open and is Pushgateway-independent.
- **`EtcdPreUpgradeSnapshotMissing`** — `k8s_upgrade_in_flight==1 && k8s_upgrade_snapshot_taken==0` for 10m. Catches preflight Stage 2 failing silently. (Deliberately **not** given the live-Job guard: its snapshot runs while the master Job is Active, so a guard would only mask a real failure — the reconcile below clears any leaked latch for it instead.)
- **`K8sUpgradeStalled`** — `k8s_upgrade_in_flight==1 && time()-k8s_upgrade_started_timestamp > 14400 && sum(<chain job>.active) > 0` for 5m. Catches a chain Job **genuinely running** >4h. **HARDENED 2026-07-25**: the old latch-only expr (`> 5400`, no live-Job check) fired **forever** whenever any interruption between preflight and postflight leaked `in_flight=1` (killswitch, `set -e` abort, hung drain, SIGKILL on a node reboot, spawn_next failure, or a manual off-schedule partial run) — a false critical that **also blocked kured** (RC1/RC2/RC4). The live-Job guard now requires a chain Job to actually be running; a leaked latch is cleared by the reconcile within 12h. Threshold 90m→4h so a slow-but-healthy full run doesn't false-page.
**Deferred is a third verdict, and it is deliberately not `held` (2026-09-16).**
A **hold** means the target is not upgradable at all (an addon has no release
supporting it). A **deferral** means it is upgradable but today is not the day:
a firing critical alert, a node not Ready, or a node that went Ready under 10
minutes ago. All three of those preflight refusals now Complete cleanly via
`HALT_CHAIN` rather than `exit 1`, so none of them reports as
`K8sUpgradeChainJobFailed` any more. Before this, the halt-on-alert refusal
exited non-zero and its reason went only to Slack, so a deliberate refusal
looked exactly like a crash: `k8s-upgrade-preflight-1-35-8` sat Failed with
`BackoffLimitExceeded` for 2 days 20 hours over one `BankSyncConsentExpired`,
and the Job's entire log was `compat-gate passed for v1.35.8` twice.

**The four MID-CHAIN alert aborts still `exit 1`, on purpose.** Preflight runs
before any mutation, so refusing there is a decision; mid-chain the cluster is
half-upgraded and a Failed Job is the honest report. The harness asserts that
asymmetry structurally (exactly four `abort` sites, all three `record_deferred`
sites inside `phase_preflight`), so an edit that blurs it fails a test.

- **`K8sUpgradeChainJobFailed`** — `kube_job_status_failed{namespace="k8s-upgrade",job_name=~"k8s-upgrade-(preflight|master|worker|postflight)-.*",reason=~"BackoffLimitExceeded|DeadlineExceeded"} > 0` for 15m (warning). Catches a phase Job that **terminally failed before `k8s_upgrade_in_flight` was set** — the preflight gates exit pre-metric, so the two `in_flight`-based alerts above are blind to a failed preflight (this is what hid the 5-day 1.34.9 wedge on 2026-06-12). Reason-scoped to terminal job conditions so a retry-success doesn't false-positive (a bare failed-pod-count would otherwise also block kured for the Job's 7d TTL). The old `unless on() (k8s_upgrade_blocked == 1)` clause was **dropped 2026-06-28**: compat-gate refusals now Complete cleanly (exit 0) instead of Failing, so a terminally-Failed chain Job again means a genuine wedge with nothing to exclude.
- **`K8sUpgradeBlocked`** — `k8s_upgrade_blocked == 1` (warning). An **ACTIONABLE** compat-gate refusal — a newer version of the lagging addon exists and upgrading it would clear the block (or an in-use deprecated API must be migrated / a node's containerd bumped). Reasons (grouped by class) are in the **morning weekly report**; clear it by doing the named upgrade/migration, after which the next weekly run proceeds (see "Auto-upgrade compat gate"). No upgrade was attempted, so this is not a half-done-rollout alert. **There is deliberately NO companion alert for the held verdict** (`k8s_upgrade_held=1` — waiting-on-upstream / pinned): nothing can be actioned now, so it is surfaced only by the weekly report's `⏸️ HELD` line.

**Leaked-latch self-heal (2026-07-25).** `k8s_upgrade_in_flight` is set in the preflight pod and cleared only in the postflight pod, N Job-hops away, on a never-expiring Pushgateway gauge — so ANY interruption between them (killswitch, `set -e` abort, hung drain, SIGKILL on a node reboot/eviction, spawn_next failure, or a manual off-schedule partial run) froze the latch at 1 and fired `K8sUpgradeStalled` forever, which also blocked kured (recurring root cause across ≥3 incidents). Two-layer fix:
1. **Alert accuracy** — `K8sUpgradeStalled` now ANDs a live-Job guard (`sum(<chain job>.active) > 0`) so a bare stale latch cannot fire it, and `K8sVersionSkew` is the Pushgateway-independent at-rest backstop (see above).
2. **Ground-truth reconcile** — the detection CronJob (`main.tf`), at the start of every run, reads live chain Jobs via `kubectl` + the latch from Pushgateway; if **no chain Job is Active AND `in_flight==1` AND started >12h ago**, it DELETEs the `k8s-version-upgrade` Pushgateway group (also clearing the orphan `target_minor`), removes the stale `viktorbarzin.me/k8s-upgrade-*` ns annotations, and deletes terminal chain Jobs (so the "chain advanced" skip can't strand a fresh spawn). Because it uses `kubectl` (not a metric) for Job presence, it survives SIGKILL/eviction that a shell `trap` cannot. The 12h + no-active-Job guard means a live or mid-chain run is never touched.
3. **Deadlock break** — the pipeline's own criticals (`K8sUpgradeStalled`, `EtcdPreUpgradeSnapshotMissing`) are deliberately absent from the halt-on-alert allowlist (`$UPGRADE_GATE_ALERTS` in `upgrade-step.sh`, which replaced `$HALT_IGNORE` on 2026-09-19), so a still-firing self-emitted critical can't abort the very preflight that would clear it (RC3). Under the allowlist this is expressed by omission rather than by a second list.

This makes the manual Pushgateway reset (below) rarely necessary.
- The first four alerts ALSO block kured (same `--prometheus-url` halt-on-alert mechanism) so the OS-reboot pipeline can't run on top of a half-done version upgrade.

### Weekly upgrade report (Slack)

CronJob `k8s-upgrade-nightly-report` (k8s-upgrade ns, `var.report_schedule`,
default `7 6 * * 1` = Monday 06:07 UTC — after the Sunday-night chain, before the
08:00 London alert-digest; historical CronJob name kept) posts ONE Slack summary
each Monday of the past week's run:
running version, detector freshness, detected target + kind, the outcome
(⚪ no upgrade needed / 🔴 blocked-actionable + reasons / ⏸️ held = waiting-upstream/pinned /
🟢 upgraded / 🟡 in progress / ⚠️ detector stale), and recent chain jobs. Read-only — it reads
the Pushgateway gauges + live nodes/jobs and re-runs `compat-gate.py` for fresh
blocker reasons; reuses the chain's SA + `slack_webhook` + scripts ConfigMap.
Logic + unit tests: `scripts/nightly-report.py`, `scripts/test_nightly_report.py`.
This is the day-to-day visibility layer (it does NOT replace the alerts above —
those fire on problems; this reports the outcome every week). Manual run:
`kubectl -n k8s-upgrade create job --from=cronjob/k8s-upgrade-nightly-report nightly-report-test`
(name it WITHOUT a `k8s-upgrade-{phase}-` prefix so a failure can't trip
`K8sUpgradeChainJobFailed`).

### CoreDNS: the chain sets the image, kubeadm's addon phase stays off

CoreDNS runs a custom split-horizon Corefile (owned by the technitium stack),
so kubeadm's CoreDNS addon phase must not run. The master `kubeadm upgrade
apply` therefore runs with
`--ignore-preflight-errors=CoreDNSMigration,CoreDNSUnsupportedPlugins
--skip-phases=addon/coredns` (in `scripts/update_k8s.sh`), and kubeadm upgrades
the control plane without touching CoreDNS. Without the `--skip-phases`,
forcing past the preflight makes kubeadm overwrite the Corefile with its
default and downgrade the image (verified via `kubeadm upgrade apply
--dry-run`, 2026-06-17).

The CoreDNS version follows the Kubernetes version (Viktor, 2026-10-19).
Postflight runs `scripts/coredns-sync.py`, which:

1. reads the CoreDNS image this release's kubeadm ships
   (`kubeadm config images list --kubernetes-version v<target>` over SSH on
   k8s-master);
2. compares tags with the live `kube-system/coredns` Deployment, and moves
   forward only: an older live tag is upgraded, an equal or newer one is left
   alone, an unparsable one is reported and left alone;
3. before changing anything, sends a DNS query for
   `kubernetes.default.svc.cluster.local` to every Ready CoreDNS pod IP
   directly (so nodelocal-dns caching cannot hide a broken pod), and skips the
   change if that already fails;
4. runs `kubectl set image deploy/coredns coredns=<kubeadm image>`, waits for
   `rollout status` (5 min) and repeats the DNS check;
5. on a failed rollout or check, runs `kubectl rollout undo` and checks again;
6. when the image step ended in `upgraded`, `unchanged`, `newer` or `unknown`,
   reads the anti-affinity rule the technitium stack publishes in the
   `kube-system/coredns-affinity` ConfigMap (one CoreDNS pod per node,
   `docs/architecture/dns.md`). If the live pod template differs, it checks DNS,
   sets the whole `spec.template.spec.affinity` with one JSON patch, and then
   runs the same rollout wait, DNS check and rollback as steps 4 and 5. The
   chain's ClusterRole may `get` that one ConfigMap.

The last line it prints is
`result=<r> live=<image> kubeadm=<image> affinity=<a>`, and postflight logs it,
and posts the WARN rows to Slack:

| result | meaning | postflight |
|---|---|---|
| `upgraded` | moved to kubeadm's image, DNS answers from every pod | log only |
| `unchanged` | already on kubeadm's image | log only |
| `newer` / `unknown` | live tag is ahead of kubeadm's, or not `X.Y.Z` | log only, left as is |
| `rolled-back` / `dns-broken-before` | change not applied, CoreDNS on its previous image | Slack WARN, chain continues |
| `rollback-failed` or no result | DNS may be broken | postflight fails (smoke test) |

| affinity | meaning | postflight |
|---|---|---|
| `applied` | rule re-applied, 3 pods on 3 nodes, DNS answers from every pod | log only |
| `in-sync` / `skipped` | already matched, or the image step failed (already reported above) | nothing |
| `no-source` / `rolled-back` / `dns-broken-before` | rule not applied; the technitium stack's next apply repairs it | Slack WARN, chain continues |
| `rollback-failed` | DNS may be broken | postflight fails (smoke test) |

Status on 2026-10-19: live CoreDNS is v1.13.2 (Keel moved it there on
2026-06-26), and kubeadm v1.35.9 ships v1.13.1, so the sync reports `newer`
and leaves it. CoreDNS moves again with the first Kubernetes release whose
kubeadm ships a version above v1.13.2.

Tests: `python3 -m pytest stacks/k8s-version-upgrade/scripts/test_coredns_sync.py`.
To see what the sync would do now, from a workstation with SSH to the master:

```sh
ssh wizard@10.0.20.100 'kubeadm config images list --kubernetes-version v1.35.9' \
  | python3 stacks/k8s-version-upgrade/scripts/coredns-sync.py --images-list - --dry-run
```

The DNS check needs pod-network access, so from a workstation the dry run is
only meaningful when the decision is `unchanged`, `newer` or `unknown`.

### Vault secrets

- `secret/k8s-upgrade/ssh_key` — ed25519 PRIVATE key, used by Jobs to SSH `wizard@<node>`
- `secret/k8s-upgrade/ssh_key_pub` — matching PUBLIC key, deployed to nodes' `~/.ssh/authorized_keys`
- `secret/k8s-upgrade/slack_webhook` — Slack incoming-webhook URL

Exposed in K8s via ExternalSecret `k8s-upgrade-creds` in the `k8s-upgrade` namespace. The previous `api_bearer_token` entry is GONE — the chain does not POST to `claude-agent-service`.

## Common Operations

### apiserver OIDC + kubeadm upgrades (kubeadm-config reconciliation since 2026-06-24)

`kubeadm upgrade apply` **regenerates `/etc/kubernetes/manifests/kube-apiserver.yaml`
from kubeadm-config**. apiserver auth uses a structured multi-issuer
`--authentication-config` (kubectl + dashboard SSO), but kubeadm-config used to
still carry the legacy single-issuer `--oidc-*` extraArgs — so every upgrade
reverted the flag, **silently breaking SSO after the upgrade** (the apiserver does
NOT crash on this — verified by isolated repro; it's recoverable via the restore
script below). NB: the **1.34→1.35 stall on 2026-06-24 was a *separate* issue —
etcd IO starvation**, not this drift; post-mortem:
`docs/post-mortems/2026-06-24-kubeadm-oidc-drift-apiserver-upgrade-stall.md`.

**Primary fix (2026-06-24):** `stacks/rbac/modules/rbac/apiserver-oidc.tf` now
**reconciles kubeadm-config** (`kubeadm init phase upload-config kubeadm`, rewriting
`apiServer.extraArgs`: drop `--oidc-*`, add `--authentication-config`) as part of
its remote script. So kubeadm regenerates a **correct** manifest and the apiserver
upgrades with a pure image bump — `kubeadm upgrade diff <target>` shows only the
image change. Zero live impact (the CM is read only during an upgrade).

**Backstops:**
- **Preflight check 4b** runs `kubeadm upgrade diff` and **alerts** (Slack WARN, does
  NOT block — the drift only breaks SSO, which is recoverable) if
  `--authentication-config` would still be dropped.
- The `rbac` stack still publishes its restore script to the
  `kube-system/apiserver-oidc-restore` ConfigMap, and `phase_master` re-runs it on
  master right after `kubeadm upgrade apply` (idempotent, `/livez`-gated with
  auto-rollback, non-fatal) — now redundant belt-and-suspenders that *also*
  re-reconciles kubeadm-config. Self-skips when master is already at target.

**Manual fallback** — only for an out-of-band/manual `kubeadm` upgrade, or if the
chain logged `WARN: --authentication-config absent after re-apply`:

```bash
cd stacks/rbac
TF_VAR_ssh_private_key="$(cat ~/.ssh/id_ed25519)" \
  VAULT_ADDR=https://vault.viktorbarzin.me ../../scripts/tg apply \
  --non-interactive -target=module.rbac.null_resource.apiserver_oidc_config \
  -replace=module.rbac.null_resource.apiserver_oidc_config
```

(`-replace` is **required** — the `null_resource` trigger is a content hash that
doesn't change, so a plain `-target` apply is a no-op. `ssh_private_key` must be a
key authorized for `wizard@<master>`.) The provisioner re-writes
`/etc/kubernetes/pki/auth-config.yaml` (both `kubernetes` + `k8s-dashboard`
issuers), re-adds the flag, and health-gates `/livez` with auto-rollback. Verify:
`curl -sk https://localhost:6443/livez` on the master = `ok`, and the apiserver
manifest contains `--authentication-config`. See
`docs/plans/2026-06-04-k8s-dashboard-sso-design.md`.

### Verify the pipeline is healthy
```bash
# CronJob present + not suspended
kubectl -n k8s-upgrade get cronjob k8s-version-check

# Latest detection run output
kubectl -n k8s-upgrade get jobs -l app=k8s-version-upgrade
kubectl -n k8s-upgrade logs -l app=k8s-version-upgrade --tail=200

# Chain Jobs from the last run (retained 7 days via ttlSecondsAfterFinished)
kubectl -n k8s-upgrade get jobs -l app=k8s-upgrade-chain

# Pushgateway — running detection metric
kubectl -n monitoring exec deploy/prometheus-server -c prometheus-server -- \
  wget -q -O- 'http://prometheus-prometheus-pushgateway.monitoring:9091/metrics' | \
  grep -E '^(k8s_upgrade_(available|in_flight|started_timestamp|snapshot_taken)|k8s_version_check_last_run_timestamp)'

# Upgrade Gates rules loaded
kubectl -n monitoring exec deploy/prometheus-server -c prometheus-server -- \
  wget -q -O- 'http://localhost:9090/api/v1/rules' | \
  jq -r '.data.groups[] | select(.name == "Upgrade Gates") | .rules[] | "  \(.name): \(.state)"'
```

### Manually trigger detection (no upgrade)
Use `detection_dry_run=true` to short-circuit before spawning Job 0:

```bash
# Toggle var in TF, apply, and trigger
# (in stacks/k8s-version-upgrade/main.tf)
#   variable "detection_dry_run" { default = true }
# scripts/tg apply
kubectl -n k8s-upgrade create job --from=cronjob/k8s-version-check version-check-test
kubectl -n k8s-upgrade logs -l job-name=version-check-test -f
# When done, flip back to false.
```

### Manually trigger the chain (skip detection)
Useful for testing or to force a specific target. Render Job 0 directly:

```bash
TARGET=1.34.7
KIND=patch
IMAGE=$(kubectl -n k8s-upgrade get cronjob k8s-version-check \
  -o jsonpath='{.spec.jobTemplate.spec.template.spec.containers[0].image}')

cat <<EOF | envsubst | kubectl apply -f -
$(kubectl -n k8s-upgrade get cm k8s-upgrade-job-template -o jsonpath='{.data.job-template\.yaml}')
EOF
# Note: export JOB_NAME, PHASE_NEXT, etc. first — see the CronJob's command for
# the full env block. Easier: just trigger detection with the right inputs.
```

### Kill a stuck Job (chain halted mid-flight)
A phase Job that dies without spawning its successor halts the chain. Two alerts
surface it: `K8sUpgradeStalled` (a chain Job genuinely running with `in_flight=1`
for >4h — hardened 2026-07-25 with a live-Job guard so a leaked latch no longer
false-fires, and auto-cleared by the detection reconcile within 12h) and
`K8sUpgradeChainJobFailed` (any phase that terminally failed,
after 15 min — including a **preflight** that aborted before `in_flight` was set,
which `K8sUpgradeStalled` cannot see).

**Preflight failures now self-heal** (since 2026-06-17): the detection CronJob and
`spawn_next` delete + re-spawn a terminally-Failed Job instead of skipping it on
name-existence (retry-on-failure), so a transient preflight gate — e.g. a spurious
critical alert like the ttyd web-terminal probe that wedged 1.34.9 for 5 days —
clears on the next weekly cycle. A mid-chain phase that keeps failing still needs
manual recovery: fix the root cause, then:

```bash
# 1. Identify the failed Job
kubectl -n k8s-upgrade get jobs -l app=k8s-upgrade-chain
kubectl -n k8s-upgrade describe job/<failed-job-name> | tail -50
kubectl -n k8s-upgrade logs job/<failed-job-name>

# 2. Diagnose. Common causes:
#    - drain stuck on PDB-violating pod (predrain_unstick should handle this;
#      but a brand-new PDB pattern could escape it — manually delete the pod)
#    - drain looping on pg-cluster-v18-primary's PDB: CNPG operator logged
#      "no valid candidates" at the cordon and never retried. The watcher's
#      cnpg_switchover_nudge restarts the operator after 5 min; by hand:
#      kubectl -n cnpg-system delete pod -l app.kubernetes.io/name=cloudnative-pg
#    - SSH from Job pod failing (node restarted? known_hosts mismatch?)
#    - kubeadm upgrade failed on a node (check journalctl + apt history on that node)

# 3. Fix the root cause first.

# 4. Delete the failed Job + re-spawn it. Naming is deterministic so
#    `kubectl apply` of the same name reconciles to a single Job.
kubectl -n k8s-upgrade delete job/<failed-job-name>

# 5. Manually render + apply the same Job. Pull the template + spec from the
#    next-Job-creation block in upgrade-step.sh — easiest is to copy from a
#    sibling Job's YAML:
kubectl -n k8s-upgrade get job/<sibling-job-name> -o yaml \
  | yq 'del(.metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp, .metadata.managedFields, .status)' \
  | yq '.metadata.name = "<failed-job-name>"' \
  | yq '.spec.template.spec.containers[0].env[] | select(.name=="PHASE") .value = "<right-phase>"' \
  | kubectl apply -f -

# The chain will continue from there. The next-Job-creation step in upgrade-step.sh
# is idempotent (deterministic name) so re-running won't duplicate downstream.
```

### Skip a phase (advanced; use sparingly)
If you've already done the work for a phase manually and want the chain to
jump past it, manually create the NEXT phase's Job with the deterministic
name. The previous phase's spawn-next will see the Job already exists and
short-circuit. Example: master already on target; jump straight to worker:

```bash
TARGET=1.34.7
TGT_LBL=${TARGET//./-}
# (compose Job from upgrade-step.sh spawn_next code, name=k8s-upgrade-worker-$TGT_LBL-k8s-node4, run on k8s-node1)
```

### Halt the pipeline in an emergency

```bash
# Option 1: suspend the detection CronJob (won't stop an in-flight chain)
kubectl -n k8s-upgrade patch cronjob k8s-version-check \
  -p '{"spec":{"suspend":true}}' --type=merge
# Re-enable: -p '{"spec":{"suspend":false}}'

# Option 2: delete all in-flight chain Jobs
kubectl -n k8s-upgrade delete jobs -l app=k8s-upgrade-chain
# This leaves the in-flight annotation + Pushgateway gauge intact —
# K8sUpgradeStalled will fire to surface the halt.

# Option 3: force a blocker alert (same regex kured uses)
# — see k8s-node-auto-upgrades.md "Force halt by adding a custom blocker alert"
```

### Clear orphaned in-flight state
After deciding NOT to retry a halted chain:

```bash
kubectl annotate ns k8s-upgrade \
  viktorbarzin.me/k8s-upgrade-in-flight- \
  viktorbarzin.me/k8s-upgrade-target- \
  viktorbarzin.me/k8s-upgrade-snapshot-path-

# Reset Pushgateway gauges so K8sUpgradeStalled / EtcdPreUpgradeSnapshotMissing clear:
kubectl -n monitoring port-forward svc/prometheus-prometheus-pushgateway 9091:9091 &
printf '# TYPE k8s_upgrade_in_flight gauge\nk8s_upgrade_in_flight 0\n# TYPE k8s_upgrade_snapshot_taken gauge\nk8s_upgrade_snapshot_taken 0\n# TYPE k8s_upgrade_started_timestamp gauge\nk8s_upgrade_started_timestamp 0\n' \
  | curl --data-binary @- http://localhost:9091/metrics/job/k8s-version-upgrade
kill %1
```

### Rollback paths
`kubeadm` does **not** support in-place downgrade. If a run fails:

#### Master broke during/after kubeadm upgrade
1. Identify the etcd snapshot: `kubectl get ns k8s-upgrade -o jsonpath='{.metadata.annotations.viktorbarzin\.me/k8s-upgrade-snapshot-path}'`. It is an `etcd-snapshot-<ts>.db.gz.age`: gzip, then age encryption (an age-only `.db.age` on 2026-12-26).
2. Restore etcd per `infra/docs/runbooks/restore-etcd.md`, which starts with the decrypt and decompress.
3. Manually downgrade master `kubeadm`/`kubelet`/`kubectl` to the pre-upgrade version. Find versions in `/var/log/apt/history.log` on the node:
   ```bash
   ssh wizard@k8s-master 'sudo cat /var/log/apt/history.log | tail -40'
   # Pre-upgrade versions are in the most recent "Commandline: apt-get install"
   sudo apt-mark unhold kubeadm kubelet kubectl
   sudo apt-get install --allow-downgrades -y \
     kubeadm=<OLD>-1.1 kubelet=<OLD>-1.1 kubectl=<OLD>-1.1
   sudo apt-mark hold kubeadm kubelet kubectl
   sudo systemctl daemon-reload && sudo systemctl restart kubelet
   ```

#### Worker broke
1. `kubectl drain <node> --ignore-daemonsets --delete-emptydir-data --force --grace-period=300`
2. Downgrade apt packages on that node only (see above)
3. `kubectl uncordon <node>`
4. The cluster continues running on the master + remaining workers throughout

### One-shot SSH key rotation
1. Generate new keypair: `ssh-keygen -t ed25519 -f /tmp/k8s-upgrade -N ""`
2. Update Vault:
   ```bash
   vault kv patch secret/k8s-upgrade \
     ssh_key=@/tmp/k8s-upgrade \
     ssh_key_pub=@/tmp/k8s-upgrade.pub
   ```
3. Push the new pubkey to every node:
   ```bash
   for n in k8s-master k8s-node1 k8s-node2 k8s-node3 k8s-node4; do
     ssh wizard@$n 'sed -i "/k8s-upgrade-key$/d" ~/.ssh/authorized_keys'
     ssh wizard@$n 'echo "$(cat /tmp/k8s-upgrade.pub) k8s-upgrade-key" >> ~/.ssh/authorized_keys'
   done
   ```
4. ESO refreshes within 15 min — or force: `kubectl -n k8s-upgrade annotate externalsecret k8s-upgrade-creds force-sync=$(date +%s) --overwrite`

## Past Incidents

### 2026-06-18 — Preflight gate-4 wedged a partial (master-ahead) chain
- A prior 1.34.9 run upgraded k8s-master + k8s-node1, then stopped; node2-6 stayed on 1.34.8.
- Every nightly preflight then aborted at the **kubeadm-plan-target gate**: `kubeadm upgrade plan` runs on k8s-master, already on 1.34.9, so it emitted no `kubeadm upgrade apply vX.Y.Z` line → empty `plan_target` → `'' != '1.34.9'` → `exit 1`. Deterministic, not transient (gates 1-3 all green; no critical alert was firing). The failed preflight self-cleaned each night (2026-06-17 retry-on-failure) but re-failed identically.
- The two `in_flight`-based alerts stayed blind (preflight aborts pre-metric); `K8sUpgradeChainJobFailed` (warning) surfaced it.
- **Collateral**: the earlier master bump had also dropped apiserver `--authentication-config` (SSO broke); restored separately via the `rbac` stack's `apiserver_oidc_config`.
- **Mitigation**: `phase_preflight` now **skips the kubeadm-plan-target gate when k8s-master is already on TARGET_VERSION** (mirrors the at-target self-skip already in `phase_master`/`phase_worker`). Remaining workers are validated by their own phases; the detector's apt-cache probe already confirmed the target is installable.

### 2026-05-11 — Self-preemption (agent → Job-chain rewrite)
- The v1 agent ran inside the `claude-agent-service` Deployment (replicas=1, no nodeSelector) and was scheduled to k8s-node4.
- During Stage 6 (first worker drain) the agent ran `kubectl drain k8s-node4` — evicting itself.
- The bash process died after the drain but before the SSH-pipe to install kubeadm on node4.
- Node4 was left cordoned; cluster stuck at master v1.34.7, workers v1.34.2 until manual recovery.
- **Mitigation**: rewrote the pipeline as a chain of Jobs, each `nodeSelector`-pinned to a non-target node. New `predrain_unstick` step deletes PDB-blocked single-replica pods (Anubis pattern) before drain so they don't loop forever. Added `K8sUpgradeStalled` alert (in-flight + started_timestamp > 90 min).

## File Pointers

| What | Where |
|------|-------|
| Stack (CronJob + ConfigMaps + SA/RBAC + ExternalSecret) | `infra/stacks/k8s-version-upgrade/main.tf` |
| Universal phase body | `infra/stacks/k8s-version-upgrade/scripts/upgrade-step.sh` |
| Compat gate (addon/API/containerd block logic) | `infra/stacks/k8s-version-upgrade/scripts/compat-gate.py` |
| Compat matrix (addon → highest supported k8s minor) | `infra/stacks/k8s-version-upgrade/scripts/addon-compat.json` |
| Job template | `infra/stacks/k8s-version-upgrade/job-template.yaml` |
| Per-node upgrade script | `infra/scripts/update_k8s.sh` |
| Upgrade Gates alerts | `infra/stacks/monitoring/modules/monitoring/alert_rules/upgrade-gates.yaml` (group "Upgrade Gates") |
| Vault secrets | `secret/k8s-upgrade/{ssh_key, ssh_key_pub, slack_webhook}` |
| Architecture doc | `infra/docs/architecture/automated-upgrades.md` (K8s Version Upgrades section) |
| Related (OS reboots) | `infra/docs/runbooks/k8s-node-auto-upgrades.md` |
| Deprecated agent prompt (reference, removed 2026-10-04) | `git show fd0f4a03:.claude/agents/k8s-version-upgrade.deprecated.md` (in `infra`) |
