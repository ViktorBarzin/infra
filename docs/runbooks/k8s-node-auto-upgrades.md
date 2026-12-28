# K8s Node Auto-Upgrades

## Overview

OS-level package upgrades on the 6 K8s VMs (master + 5 workers) are driven by `unattended-upgrades` and rebooted by `kured`, with multiple safety gates layered on top to prevent the failure mode that caused the March 2026 26h cluster outage.

## Architecture

```
apt-daily.timer (random within window)
  │ apt-get update
  │
  ▼
apt-daily-upgrade.timer (random within window)
  │ unattended-upgrades runs
  │   - Allowed-Origins: -security, -updates, ESM
  │   - Package-Blacklist: containerd*, runc, calico-*, cni-plugins-*, docker-ce
  │   - apt-mark hold on kubelet, kubeadm, kubectl, containerd*, runc
  │   - Automatic-Reboot=false (kured handles reboots)
  │
  ▼ if kernel/glibc/systemd updated
/var/run/reboot-required appears on the host
  │
  ▼ (sentinel-gate DaemonSet polls every 5min)
kured-sentinel-gate checks:
  ├── 1. Host has /var/run/reboot-required
  ├── 2. ALL nodes Ready (Opportunistic workers excepted)
  ├── 3. ALL calico-node pods Running (except on Opportunistic workers)
  └── 4. NO node Ready-transition in last 24h (soak window; Opportunistic workers excepted)
  │
  ▼ all pass
touch /var/run/gated-reboot-required
  │
  ▼ (kured polls every 1h within 02:00-06:00 London, any day of the week)
kured checks Prometheus before draining:
  │ http://prometheus-server.monitoring.svc.cluster.local:80/api/v1/alerts
  │ ANY firing alert (except ignore-list) blocks the drain
  │ Ignore-list: ^(Watchdog|RebootRequired|KuredNodeWasNotDrained|InfoInhibitor)$
  │
  ▼ no blockers
kured labels the node cloud.viktorbarzin.me/drain=pending, waits 5 min
  │ (drainDelay); the sentinel gate on that node sees the label, cordons
  │ the node and rollout-restarts each one-pod Cloud Deployment there
  │ (scripts/cloud-drain-handoff.sh), so its new pod is Ready elsewhere
  │
  ▼
kured cordons and drains the node (priority-ordered, 310s budget)
kured runs /bin/systemctl reboot
  │
  ▼ node returns
kured uncordons, sets cloud.viktorbarzin.me/drain=done, posts Slack notification (KURED_NOTIFY_URL)
  │
  ▼ 24h cool-down begins (sentinel-gate Check 4)
```

## Components

### unattended-upgrades (in-guest)
- **Config**: `/etc/apt/apt.conf.d/52unattended-upgrades-k8s` + `/etc/apt/apt.conf.d/20auto-upgrades`
- **Source of truth**: `infra/playbooks/k8s-node-tuning.yml`, play "Kubernetes node security patching" (tags `patching`, `cloudinit`), with the two files in `infra/playbooks/files/k8s-node/`. It installs the package, writes both files, holds `kubelet`, `kubeadm`, `kubectl` and `containerd.io`, and enables the apt timers. `infra/modules/create-template-vm/cloud_init.yaml` writes the same files at a new node's first boot.
- **needrestart**: on k8s-node4 and k8s-node5 (the only nodes with `needrestart` installed) the same play writes `/etc/needrestart/conf.d/50-k8s-node-runtime.conf`, which sets `override_rc` to 0 for `containerd.service` and `kubelet.service`. Without it, needrestart's post-dpkg hook restarts containerd after every package, and unattended-upgrades installs one package per dpkg run. On 2026-10-18 node5's 143-package catch-up restarted containerd about 63 times in 35 minutes, which took the node NotReady and left new pods `Unknown` (infra#128). With the drop-in they are listed as deferred, and kured's gated reboot picks up the new libraries.
- **k8s-node1's release mismatch**: node1's `/etc/os-release` says noble on purpose (GPU driver tag, see `docs/known-issues.md`), while apt is configured for resolute. unattended-upgrades takes `${distro_codename}` from that file, so the shared origins matched nothing there and node1 installed no updates from the 2026-05-17 dist-upgrade until 2026-10-19 (211 pending, 152 security). Where `lsb_release -cs` and apt's suite disagree, the play writes `/etc/apt/apt.conf.d/53unattended-upgrades-apt-suite` with apt's suite and holds `base-files`, whose upgrade would restore the os-release symlink and take the GPU offline. On every other node the file is absent and `base-files` upgrades normally.
- **GRUB target**: the same play sets debconf `grub-pc/install_devices` to the `/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsiN` path of the disk holding `/`. master and node1-3 had recorded raw names (`/dev/sda`, `/dev/sdb`), which move because Proxmox CSI attaches every PVC as another SCSI disk. On 2026-10-19 node1's root was `/dev/sdn` and `/dev/sdb` was a 2G PVC; the grub-pc upgrade tried to install boot code there, grub-install's safety check refused, and grub-pc was left half-configured until `dpkg --configure -a` ran against the corrected target. After any grub change on node1, check that `GRUB_DEFAULT` still names an entry in `/boot/grub/grub.cfg` (it pins the 6.8.0-117 kernel).
- **Drift**: the hourly `k8s-node-drift-check` runs that playbook in `--check` mode, so a node that loses the package or its config shows up as drift in Slack #alerts. Since 2026-10-18; before that nothing declared it, and k8s-node5 went without patches from 2026-07-28 to 2026-10-18.
- **cloud-init runs once**: the same play writes `/etc/cloud/cloud-init.disabled` on any node that has cloud-init installed, so a bootstrap never re-runs on a live node. See "Restore / re-apply" below for why.

### kured (Helm release)
- **Stack**: `infra/stacks/kured/main.tf`
- **Helm chart**: `kured-6.1.0` (image `ghcr.io/kubereboot/kured:1.23.0`)
- **Window**: 02:00-06:00 Europe/London, every day of the week (was Mon-Fri until 2026-05-16), period=1h, concurrency=1
- **Sentinel**: `/sentinel/gated-reboot-required` (created by sentinel-gate DaemonSet)
- **Slack hook**: Vault `secret/kured` → `slack_kured_webhook`, synced by the `kured-notify` ExternalSecret into the `kured-notify` Secret and passed to kured as the `KURED_NOTIFY_URL` env var (chart `extraEnvVars`). Since 2026-10-19; before that it was `configuration.notifyUrl`, which the chart renders into the DaemonSet args as `--notify-url`, visible to anyone who can read DaemonSets

### kured-sentinel-gate (DaemonSet)
- **Source**: `kubernetes_daemon_set_v1.kured_sentinel_gate` in `infra/stacks/kured/main.tf` (lines ~120-260)
- **Image**: `bitnami/kubectl:latest`
- **Loop period**: every 300s
- **Gate logic**: 4 checks — see Architecture diagram
- **Cloud drain handoff** (Cloud backlog B10): with the gate open, the loop
  waits up to 300 s for kured's `cloud.viktorbarzin.me/drain=pending` label
  on its own node (`kubectl wait`, one process, instead of `sleep 300`).
  On the label it cordons the node, sources
  `/scripts/cloud-drain-handoff.sh` (ConfigMap
  `kured-sentinel-gate-scripts`, from `infra/scripts/cloud-drain-handoff.sh`)
  and rollout-restarts every Deployment in namespace `cloud` or `p-*` that
  has one replica, the RollingUpdate strategy, a pod on the node, one pod
  available and no rollout under way. It waits up to 240 s for them, then
  sets the label to `handed-off`. A `kubectl wait` failure other than its
  timeout is logged and the rest of the 300 s is slept out. kured's
  `drainDelay` of 5 min holds the drain until then. A Deployment not ready in
  time keeps its old pod, and the drain evicts it as before. The 2-pod
  console has a PodDisruptionBudget instead; the Recreate reconciler is left
  to the drain. The gate's ClusterRole has nodes get, watch and patch and
  Deployments get, list, watch and patch for this. ValidatingAdmissionPolicy
  `kured-sentinel-gate-scope` (`infra/stacks/kured/gate_admission.tf`)
  narrows them: Deployments only in `cloud` or a managed `p-*` namespace and
  only a rollout restart (nothing but the `restartedAt` template annotation
  changes); only the gate pod's own Node (its token's
  `authentication.kubernetes.io/node-name`), and only `spec.unschedulable`
  and the drain label (`pending`, `handed-off`, `done`). Test:
  `bash tests/kured-gate-admission.test.sh` (kind).
  The upgrade chain's `drain_node` (`stacks/k8s-version-upgrade`) runs the
  same script after its cordon. Tests: `bash scripts/cloud-drain-handoff.test.sh`,
  `pytest stacks/k8s-version-upgrade/scripts/test_upgrade_step_drain.py`.

### Upgrade Gates Prometheus alerts
- **Source**: `infra/stacks/monitoring/modules/monitoring/alert_rules/upgrade-gates.yaml` (group `Upgrade Gates`)
- **10 alerts**: KubeAPIServerDown, KubeStateMetricsDown, PrometheusRuleEvaluationFailing, PVCStuckPending, RecentNodeReboot, MysqlStandaloneDown, ClusterPodReadyRatioDropped, NodeMemoryPressure, NodeDiskPressure, KubeQuotaAlmostFull
- **Effect**: kured `--prometheus-url` polls Prometheus before each drain — any non-ignored firing alert halts the rollout
- **k8s-master reboots**: the control plane is a single VM, so its own reboot takes the apiserver down for 3-5 min. `KubeAPIServerDown` holds off while k8s-master is cordoned and the cordon is under 30 min old (`max_over_time(...[10m])` bridges kube-state-metrics going stale during the outage). A master that does not come back still fires about 12 min after the cordon series goes stale, and a cordon older than 30 min no longer holds it.

## Common Operations

### Verify the system is healthy
```bash
# kured pods + sentinel-gate Running on all 5 nodes
kubectl -n kured get pods

# kured can reach Prometheus
kubectl -n kured exec ds/kured -- /usr/bin/kured --help | grep prometheus

# Upgrade Gates rules loaded + state
kubectl -n monitoring exec deploy/prometheus-server -c prometheus-server -- \
  wget -q -O- 'http://localhost:9090/api/v1/rules' | \
  jq -r '.data.groups[] | select(.name == "Upgrade Gates") | .rules[] | "  \(.name): \(.state)"'

# Per-node unattended-upgrades status
for n in k8s-master k8s-node1 k8s-node2 k8s-node3 k8s-node4 k8s-node5; do
  echo "=== $n ==="
  ssh $n "systemctl is-active unattended-upgrades; apt list --upgradable 2>/dev/null | wc -l"
done
```

### Who holds kured's node lock

kured's lock is the `weave.works/kured-node-lock` annotation on the
`kured/kured` DaemonSet. Since 2026-11-10 three writers share it, so a
reboot, an upgrade drain and the night's backups never overlap; since
2026-12-15 the nightly drift-detection run is a fourth, because a kured drain
that evicts the Woodpecker agent kills the run and nothing is reported:

| holder (`nodeID`) | who | TTL |
|---|---|---|
| `k8s-node<N>` / `k8s-master` | kured, from drain until the node is back | none |
| `k8s-upgrade-chain` | each k8s-version-upgrade master/worker phase | 3 h |
| `pve-nightly-chain` | the Proxmox host's nightly backup chain, 00:00 UTC | 8 h |
| `drift-detection` | `.woodpecker/drift-detection.yml`, 04:00 UTC; waits up to 1 h, then plans without it | 3 h |

kured waits for the next period while someone else holds it. The others
write with `scripts/kured-lock.sh`, which uses a resourceVersion check so two
writers cannot both win, and only ever removes its own lock.

```bash
kubectl get ds -n kured kured -o jsonpath='{.metadata.annotations.weave\.works/kured-node-lock}'; echo
```

A stale lock from a dead writer expires on its own after its TTL. To clear
one sooner, first check the holder is not running (`systemctl status
nightly-chain` on the host, `kubectl get jobs -n k8s-upgrade`, the
drift-detection pipeline in Woodpecker repo 1), then run
`kured-lock release <holder>` on the host. The annotation is runtime state
that kured itself writes, not configuration, so this is not Terraform drift.

### Halt rollout in an emergency
```bash
# Option 1: scale kured to 0 (most decisive)
kubectl -n kured scale ds kured --replicas=0
# When ready: kubectl -n kured scale ds kured --replicas=5

# Option 2: silence the gate via Alertmanager (allows kured to retry once silence expires)
# Use Alertmanager UI at https://prometheus.viktorbarzin.me/alertmanager/
```

### Force halt by adding a custom blocker alert
- Add a PrometheusRule expression that's always-1 (e.g. `vector(1)`) to the `Upgrade Gates` group temporarily.
- Apply, wait for sync (~120s), kured will block on the next poll.
- Remove when ready.

### Pause apt upgrades on a single node
```bash
ssh <node> sudo systemctl disable --now apt-daily-upgrade.timer
# Re-enable when ready (or re-run the playbook, below):
ssh <node> sudo systemctl enable --now apt-daily-upgrade.timer
```
The hourly drift check reports the paused node until the timer is back on, which is the reminder to undo it.

### Restore / re-apply unattended-upgrades config to existing nodes
The config is declared in `playbooks/k8s-node-tuning.yml`. From the infra repo root, claim presence for the node, then:

```bash
ansible-playbook -i playbooks/inventory.ini playbooks/k8s-node-tuning.yml --tags patching,cloudinit --check --diff   # first
ansible-playbook -i playbooks/inventory.ini playbooks/k8s-node-tuning.yml --tags patching,cloudinit [--limit <node-ip>]
# verify on the node
ssh wizard@<node-ip> 'systemctl is-enabled apt-daily-upgrade.timer; apt-mark showhold; sudo unattended-upgrade --dry-run 2>&1 | tail -3'
```

Why cloud-init is disabled after the first boot: k8s-node4 and k8s-node5 were bootstrapped on 2026-05-26 from hand-made Proxmox snippets whose runcmd uninstalled unattended-upgrades, reset `/etc/containerd/config.toml` and restarted containerd. cloud-init re-runs the runcmd whenever Proxmox issues a new instance-id, which it did on node5 on 2026-07-18 and 2026-07-28, and that undid a hand fix from June. node4's snippet is now managed by `playbooks/pve-host.yml` (tag `snippets`, files in `playbooks/files/pve/snippets/`) and keeps only the identity settings, and node5 is a Flatcar worker since 2026-12-28; the originals are kept next to them on the host as timestamped backups. With cloud-init disabled, a disk grown in Proxmox is not auto-extended at boot: run `sudo growpart /dev/sda 1 && sudo resize2fs /dev/sda1` on the node.

### Roll back a bad apt upgrade
1. Identify the package(s) that broke things from `/var/log/apt/history.log` on the affected node.
2. Hold them: `sudo apt-mark hold <pkg>`.
3. Downgrade: `sudo apt-get install -y --allow-downgrades <pkg>=<previous-version>` (find versions via `apt-cache madison <pkg>`).
4. If the package needs a reboot, hand it to kured with `sudo touch /var/run/reboot-required` on the node; see "Rebooting a node by hand" below.
5. Add the package to the `Unattended-Upgrade::Package-Blacklist` in `cloud_init.yaml` AND drop the holds via the SSH push above so future apt runs skip it.

### Rebooting a node by hand

Never `systemctl reboot` a node directly. A reboot without a drain kills
every pod on it at once and they wait out the 1800 s NotReady toleration
before moving: the 2026-10-19 k8s-node5 reboot put 115 workload episodes at
zero ready, and with the 2026-10-24 node1 rehearsal and the 2026-10-18
containerd restarts it cost about 1,018 workload-minutes, against 24 to 45
workloads for a kured reboot.

- **Not urgent:** `sudo touch /var/run/reboot-required` on the node. The
  sentinel gate and kured take it from there in the 02:00-06:00 London window,
  with the alert gate and the 24 h soak.
- **Now:** claim presence, then `kubectl cordon <node>`, hand Cloud's
  one-pod Deployments off it (`. scripts/cloud-drain-handoff.sh &&
  cloud_drain_handoff <node>`, from the infra checkout), then `kubectl drain
  <node> --ignore-daemonsets --delete-emptydir-data --grace-period=300`,
  reboot, wait for Ready, `kubectl uncordon <node>`. Do not reboot a second
  node within 24 h.

### kured halted — investigate which alert is blocking
```bash
# Show kured logs — it logs "blocking alerts" when halting
kubectl -n kured logs ds/kured --tail=100 | grep -i alert

# List currently firing alerts (any of these blocks kured):
kubectl -n monitoring exec deploy/prometheus-server -c prometheus-server -- \
  wget -q -O- 'http://localhost:9090/api/v1/alerts' | \
  jq -r '.data.alerts[] | select(.state == "firing") | "  \(.labels.alertname) (\(.labels.severity // "info"))"' | sort -u
```

The alert is either:
- One of the 10 `Upgrade Gates` (genuine cluster-health issue — fix it),
- A pre-existing alert (any of the ~211 in the library — investigate),
- Or `RecentNodeReboot` — expected for 24h after each node reboot. This is the soak window.

### Verify the 24h soak is enforcing
```bash
# Sentinel-gate logs Check 4 outcome
kubectl -n kured logs ds/kured-sentinel-gate --tail=20 | grep -E "soak|cool-down|24"

# kured won't drain another node until the most recent Ready-transition is >24h ago.
# If you need to override (e.g. emergency security patch), shorten the cool-down by
# editing infra/stacks/kured/main.tf (sentinel script: 86400 → smaller) and applying.
```

## Known limitation: a node reboot leaves pods Pending

Measured 2026-10-19 on a manual reboot of k8s-node5 (cordon, then `systemctl reboot`, no drain). Graceful node shutdown terminates every pod, their controllers create replacements, and the other nodes lacked the memory to take them: about 50 pods sat Pending from about 05:41 until node5 returned Ready at 06:09 UTC (shutdown about 7 minutes inside `InhibitDelayMaxSec=480`; containerd's first three starts each ran past systemd's 90 s default and were killed, and the fourth finished in 51 s, so the playbook now sets `TimeoutStartSec=600` in `/etc/systemd/system/containerd.service.d/10-start-timeout.conf` on every node). calico-node then needed until 06:09 to reach the API server, which was slow because the restart burst pushed etcd fsync p99 to about 2.5 s on the shared HDD. A kured reboot drains first and hits the same memory limit, so expect the reboot window to take the node's workloads offline until it returns.

## Past Incidents

- **2026-03-16 SEV-1**: Kured + Containerd Cascade Outage (26h). See `docs/post-mortems/2026-03-16-kured-containerd-cascade-outage.html`. Root cause: unattended-upgrades pushed a kernel update → kured rebooted nodes → containerd's overlayfs snapshotter corrupted → image pulls failed → calico broke → cascading outage. Remediations now baked into this system: 24h soak, Prometheus halt-on-alert, Package-Blacklist for runtime components, sentinel-gate health checks.

## File Pointers

| What | Where |
|------|-------|
| kured Helm + sentinel-gate | `infra/stacks/kured/main.tf` |
| Upgrade Gates alerts | `infra/stacks/monitoring/modules/monitoring/alert_rules/upgrade-gates.yaml` (group "Upgrade Gates") |
| Cloud-init for new nodes | `infra/modules/create-template-vm/cloud_init.yaml` |
| unattended-upgrades config on running nodes | `infra/playbooks/k8s-node-tuning.yml` (tags `patching`, `cloudinit`) |
| node4 Proxmox snippet | `infra/playbooks/pve-host.yml` (tag `snippets`) |
| Slack webhook | Vault `secret/kured` → `slack_kured_webhook` (ExternalSecret `kured/kured-notify`) |
| Post-mortem | `infra/docs/post-mortems/2026-03-16-kured-containerd-cascade-outage.html` |
| Architecture doc | `infra/docs/architecture/automated-upgrades.md` (OS section) |
