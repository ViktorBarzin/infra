#!/usr/bin/env bash
#
# Universal upgrade-step body. Each Job in the k8s-version-upgrade chain runs
# this once, dispatching on $PHASE. On success it computes the next phase from
# LIVE cluster state and spawns the next Job. The chain is:
#
#   preflight  (run on the first worker)
#     ↓
#   master     (drains k8s-master; run on the first worker = the "runner")
#     ↓
#   worker <W> (drains <W>; run on k8s-master w/ control-plane toleration)   ── repeats
#     ↓         for EVERY worker still off-target, enumerated from kubectl
#   postflight (no node pinning)
#
# The worker list is derived dynamically (worker_nodes / next_pending_worker),
# so newly-added nodes are upgraded with no script change — the old hardcoded
# master→node4→3→2→1 chain silently skipped node5/node6 (added 2026-05-26).
# Self-preemption invariant: a Job never runs on the node it drains — the
# master-drain Job runs on a worker; each worker-drain Job runs on the
# already-upgraded master. SSH targets are node InternalIPs (no DNS dependency).
#
# Opportunistic workers (label node-role.viktorbarzin.me/opportunistic, ADR-0045;
# the first is dell-worker) are left out of EVERY node listing here: the
# readiness and settle gates, the worker sequence, the apt repo rewrite and the
# postflight version check. They are offline for days by design and are
# upgraded by re-running playbooks/physical-node.yml with the new pinned
# version after the chain finishes (docs/runbooks/physical-node.md).
# test_upgrade_step_opportunistic.py fails if a new `get nodes` misses it.
#
# Flatcar workers (stacks/k8s-flatcar-workers, told apart by the osImage their
# kubelet reports) have no apt. The worker phase runs update_k8s_flatcar.sh on
# them instead of update_k8s.sh: it swaps the kubelet's system extension in
# place and reboots the node. The apt-only steps (the containerd skew probe,
# the apt repo rewrite) skip them, and preflight holds while the target's
# extension is not published yet. test_upgrade_step_flatcar.py checks the
# selections.
#
# Required env vars (set on the Job pod by job-template.yaml):
#   PHASE              preflight | master | worker | postflight
#   TARGET_NODE        k8s-master | k8s-nodeN  (empty for preflight/postflight)
#   TARGET_VERSION     X.Y.Z
#   KIND               patch | minor
#   IMAGE              container image to use for next Job in the chain

set -euo pipefail

NS=k8s-upgrade
SSH_KEY=/secrets/k8s-upgrade/ssh_key
SLACK_FILE=/secrets/k8s-upgrade/slack_webhook
PG='http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/k8s-version-upgrade'
PROM='http://prometheus-server.monitoring.svc.cluster.local:80'

# Alert names the halt-on-alert gate must NEVER count — including the pipeline's
# OWN criticals. Each phase's gate aborts on any firing severity=critical alert,
# and preflight's gate runs BEFORE in_flight is refreshed (step 5, ~line 506). If
# it counted K8sUpgradeStalled / EtcdPreUpgradeSnapshotMissing (both driven by THIS
# pipeline's own Pushgateway gauges), a stale/leaked gauge would abort every
# preflight before it could clear anything — the chain could never resume
# (self-perpetuating deadlock, RC3, 2026-07-25). RecentNodeReboot (info, redundant
# with the readiness check) + IngressTTFBCritical are the pre-existing benign
# ignores. Only CRITICAL alerts reach this filter (halt_on_alert_query selects
# severity==critical), so warning-level K8sUpgradeChainJobFailed / K8sUpgradeBlocked
# deliberately do NOT belong here.
#
# BankSyncConsentExpired (added 2026-09-16) is a critical alert about an expired
# GoCardless bank consent in actualbudget. It says nothing about cluster health,
# it clears only when a human re-authorises at the bank, and so it sat firing for
# days while blocking every Kubernetes patch — it gated v1.35.8 from 2026-09-13.
# See halt_on_alert_query() for the standing question about this gate's scope.
# UPGRADE_GATE_ALERTS — the opt-in ALLOWLIST that replaced HALT_IGNORE on
# 2026-09-19 (bead code-rl8j). These are the alertnames that mean "the cluster
# is unfit to be upgraded right now". Everything else, including every other
# severity=critical alert, is informational as far as this chain is concerned.
#
# WHY THE DENYLIST HAD TO GO. severity=critical in this cluster means "wake a
# human", not "the cluster is unfit to upgrade", and the gate read it as the
# second. BankSyncConsentExpired, an expired Amex GoCardless consent in
# actualbudget that only a human at the bank can clear, was the only firing
# critical cluster-wide and held v1.35.8 for 2d20h. A denylist cannot win that
# argument: it grows by one entry per unrelated application alert, forever.
#
# THE TEST APPLIED to all 120 critical rules (114 in stacks/monitoring alert_rules/,
# 6 in loki.tf). An upgrade drains and reboots one node at a time, so it must not
# start when the cluster cannot absorb losing a node, when pods cannot move, when
# the grid or network is already degraded, when the monitoring that would catch a
# bad upgrade is blind, or when we are already inside a platform incident.
# 34 of 120 qualified. The 86 that did not are listed in the commit body and in
# docs/architecture/, so the next reader can see each was a decision.
#
# FAILS CLOSED BY CONSTRUCTION, which matters because a forgotten entry here
# would otherwise let an upgrade run during a real outage: if this variable is
# ever empty or unset, halt_on_alert_query falls back to blocking on EVERY
# firing critical, i.e. the old behaviour.
#
# THE PIPELINE'S OWN ALERTS ARE DELIBERATELY ABSENT, and adding them recreates a
# known deadlock. K8sUpgradeStalled and EtcdPreUpgradeSnapshotMissing are driven
# by THIS pipeline's own Pushgateway gauges, and preflight's gate runs BEFORE
# in_flight is refreshed. A stale or leaked gauge would then abort every preflight
# before it could clear anything, so the chain could never resume. That is RC3 from
# 2026-07-25, and it is why both sat in the old HALT_IGNORE. An allowlist expresses
# that by omission rather than by a second list.
#
# Adding a rule: put the alertname here, not in the monitoring stack. Keeping
# the list in the consumer rather than as a label on 34 rules means one
# reviewable place and no risk of a monitoring edit silently changing upgrade
# behaviour.
UPGRADE_GATE_ALERTS='AuthentikDown|CSIDriverCrashLoop|CalicoNodeNotReady|ContainerdDown|'\
'IngressAllTargetsUnreachable|InternetEgressDown|KernelPanic|KernelSoftLockup|'\
'KubeAPIServerDown|KubeStateMetricsDown|KubeletImagePullErrors|KubeletPLEGUnhealthy|'\
'KubeletRunningContainersDrop|LowUPSBattery|NFSCSIControllerDown|NFSCSINodeDown|'\
'NFSMountFailures|NFSServerUnresponsive|NodeDown|NodeExporterDown|NodeNotReady|'\
'OnBattery|PVFillingUp|EdgeFirewallVMDown|PodUnschedulable|PostgreSQLDown|PowerOutage|'\
'PrometheusRuleEvaluationFailing|BlockVolumeHeadroomLow|NodeBlockVolumesOverCap|'\
'TraefikDown|WANGatewayUnreachable'
KUBECTL=kubectl
JOB_TEMPLATE=/template/job-template.yaml
UPDATE_K8S_SH=/scripts/update_k8s.sh
UPDATE_K8S_FLATCAR_SH=/scripts/update_k8s_flatcar.sh
# The Flatcar sysext bakery's checksums for the kubernetes extension: a version
# Flatcar workers can move to is one listed here.
SYSEXT_SUMS_URL=${SYSEXT_SUMS_URL:-https://extensions.flatcar.org/extensions/kubernetes/SHA256SUMS}

# kured's node lock (scripts/kured-lock.sh, mounted from the scripts
# ConfigMap). Each master and worker phase holds it as "k8s-upgrade-chain"
# from before its drain until it exits after the soak. While it is held kured
# does not reboot a node, and the Proxmox host's nightly backup chain does
# not start (it waits for the lock); while either of them holds it, this
# phase waits. TTL 3 h, so a phase that dies leaves a lock that expires.
KURED_LOCK_LIB=${KURED_LOCK_LIB:-/scripts/kured-lock.sh}
# shellcheck source=../../../scripts/kured-lock.sh
[ -r "$KURED_LOCK_LIB" ] && . "$KURED_LOCK_LIB"
KURED_LOCK_HOLDER=k8s-upgrade-chain

# Cloud's drain handoff (scripts/cloud-drain-handoff.sh, Cloud backlog B10):
# drain_node restarts each one-pod Cloud Deployment off the cordoned node
# before the drain evicts its pod.
CLOUD_HANDOFF_LIB=${CLOUD_HANDOFF_LIB:-/scripts/cloud-drain-handoff.sh}
# shellcheck source=../../../scripts/cloud-drain-handoff.sh
[ -r "$CLOUD_HANDOFF_LIB" ] && . "$CLOUD_HANDOFF_LIB"

# Set to 1 by record_blocked/record_held when the compat-gate refuses the
# target. spawn_next() then declines to advance the chain — but the Job still
# exits 0, because a gate refusal is a DECISION, not a failure (no Failed Job,
# no K8sUpgradeChainJobFailed). Signalling is via the gauges those recorders push.
HALT_CHAIN=0

# SSH targets are node InternalIPs, resolved live from `kubectl get nodes` (see
# ssh_target() below) — the pipeline has NO dependency on node DNS records
# (`k8s-node<N>.viktorbarzin.lan`). This is what lets a freshly-joined node be
# upgraded with zero DNS/Kea provisioning. (Was FQDN-based until 2026-06-17:
# node5/node6 had no .viktorbarzin.lan records, which blocked the 1.34.9 chain.)

# SSH key must be 0400 — refresh from secret mount (defaultMode does this but
# bind-mount semantics can preserve loose perms; chmod is idempotent).
install -m 0400 "$SSH_KEY" /tmp/ssh_key
SSH_KEY=/tmp/ssh_key

SSH_OPTS=(-i "$SSH_KEY"
          -o StrictHostKeyChecking=accept-new
          -o UserKnownHostsFile=/tmp/known_hosts
          -o ConnectTimeout=10)

SLACK_URL="$(cat "$SLACK_FILE")"

slack() {
  local msg="$1"
  curl -sS -X POST -H 'Content-Type: application/json' \
    --data "$(jq -nc --arg t "[k8s-upgrade-${PHASE}${TARGET_NODE:+:$TARGET_NODE}] $msg" \
              '{text: $t}')" \
    "$SLACK_URL" >/dev/null || echo "warn: slack post failed"
}

# Progress and success lines go to the Job's log only (Loki keeps them).
# Slack gets aborts, deferrals, the kill-switch halt, warnings and failures;
# the weekly k8s-upgrade-nightly-report gives the outcome (Viktor, 2026-11-10:
# success and info to logs, failures still post).
log() {
  echo "[k8s-upgrade-${PHASE}${TARGET_NODE:+:$TARGET_NODE}] $1"
}

# Abort with the reason on the Job's stdout as well as in Slack. Until
# 2026-09-16 the alert-gated aborts Slacked and then `exit 1` silently, so a
# refused run's pod log simply STOPPED after the last success line, and
# K8sUpgradeChainJobFailed then read as a crash. The Slack line scrolls away;
# `kubectl logs` / Loki is where anyone debugging starts, so the reason has to
# be there. Slack text is unchanged — callers pass the same string.
abort() {
  echo "ABORT $1" >&2
  slack "ABORT $1"
  release_node_lock
  exit 1
}

# take_node_lock <what> — wait up to 3 h for kured's node lock, abort if it
# never frees. release_node_lock is idempotent and only removes our own lock.
take_node_lock() {
  local out rc=0
  log "Taking kured's node lock for $1"
  out=$(kured_lock_acquire "$KURED_LOCK_HOLDER" 10800 10800) || rc=$?
  [ "$rc" -eq 0 ] || abort "$1 — kured's node lock not free after 3 h: $out"
}
release_node_lock() {
  kured_lock_release "$KURED_LOCK_HOLDER" >/dev/null 2>&1 || true
}

# Kill-switch — checked before every phase. If the ConfigMap
# `k8s-upgrade-killswitch` exists in the `k8s-upgrade` namespace, the chain
# halts immediately (exit 0, not 1 — this is an intentional pause, not a
# failure). Restores via `kubectl -n k8s-upgrade delete cm k8s-upgrade-killswitch`.
# Designed for "stop the storm" scenarios: emergency-press the brake from
# any kubectl session in <5 seconds, no script changes needed.
#
# Create:  kubectl -n k8s-upgrade create configmap k8s-upgrade-killswitch \
#               --from-literal=reason="why you stopped it"
# Inspect: kubectl -n k8s-upgrade get cm k8s-upgrade-killswitch -o yaml
# Resume:  kubectl -n k8s-upgrade delete cm k8s-upgrade-killswitch
if $KUBECTL -n "$NS" get configmap k8s-upgrade-killswitch >/dev/null 2>&1; then
  reason=$($KUBECTL -n "$NS" get configmap k8s-upgrade-killswitch \
    -o jsonpath='{.data.reason}' 2>/dev/null || echo "(no reason set)")
  slack "HALTED by kill-switch (phase=$PHASE target_node=${TARGET_NODE:-none}): $reason"
  echo "HALTED by k8s-upgrade-killswitch ConfigMap. Reason: $reason"
  echo "Resume: kubectl -n $NS delete cm k8s-upgrade-killswitch"
  exit 0
fi

push() {
  printf '# TYPE %s gauge\n%s %s\n' "$1" "$1" "$2" \
    | curl -sS --data-binary @- "$PG" || echo "warn: pushgateway push failed"
}

# push() with labels, so a gauge can carry WHY as well as whether. The
# exposition format this builds by hand has no escaping, so a quote, backslash
# or newline in a label value corrupts the body and Pushgateway rejects the
# whole push — the gauge then silently never lands. sanitize_label() is
# therefore not cosmetic: every value must go through it.
#
# Pushgateway POST semantics matter here too: a POST replaces the whole metric
# FAMILY within the job group, so pushing k8s_upgrade_deferred with a new
# `condition` label drops the previous one rather than leaving two series
# side by side. That is what keeps stale reasons from accumulating — the group
# itself is only DELETEd on the rare leaked-latch reconcile (main.tf), never
# per run, so anything pushed here outlives the pod indefinitely.
push_labeled() {
  local name="$1" labels="$2" value="$3"
  printf '# TYPE %s gauge\n%s{%s} %s\n' "$name" "$name" "$labels" "$value" \
    | curl -sS --data-binary @- "$PG" || echo "warn: pushgateway push failed"
}
sanitize_label() {
  printf '%s' "$1" | tr -cd 'A-Za-z0-9_.,:|/<>=() -' | cut -c1-140 \
    | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# Compat-gate verdict recorders. A gate refusal is a DECISION, not a crash: the
# Job Completes cleanly and the chain simply doesn't advance (spawn_next checks
# HALT_CHAIN). The two outcomes differ only in how they're signalled:
#   - record_blocked: ACTIONABLE — a newer addon version would clear it.
#       k8s_upgrade_blocked=1 -> K8sUpgradeBlocked alert (fires once via
#       alert-on-change). "upgrade when we can, alert when we can't."
#   - record_held:    WAITING-ON-UPSTREAM or PINNED — nothing to do but wait.
#       k8s_upgrade_held=1 -> NO alert; the nightly report's ⏸️ line is the
#       only signal. This is what stops the nightly cry-wolf for unactionable
#       blocks (kyverno/ESO behind upstream, gpu-operator pinned).
# Neither Slacks per-run: the reasons are in the nightly report (it re-runs
# compat-gate), and per-run Slack was itself a nightly-noise source.
record_blocked() {
  push k8s_upgrade_blocked 1
  push k8s_upgrade_held 0
  push k8s_upgrade_deferred 0
  HALT_CHAIN=1
  echo "BLOCKED (action needed) preflight v$TARGET_VERSION:" >&2
  printf '%s\n' "$1" >&2
}
record_held() {
  push k8s_upgrade_held 1
  push k8s_upgrade_blocked 0
  push k8s_upgrade_deferred 0
  HALT_CHAIN=1
  echo "HELD (not yet upgradable — waiting upstream / pinned) preflight v$TARGET_VERSION:" >&2
  printf '%s\n' "$1" >&2
}
# Third verdict, same shape (2026-09-16): the cluster is not quiet enough to
# START an upgrade — a critical alert is firing, a node is unhealthy, or a node
# only just came Ready. Like a gate refusal this is a DECISION, not a crash, and
# all three checks run BEFORE any mutation, so the right outcome is a clean
# Complete plus a re-evaluation on the next detector run (main.tf:565 re-spawns
# a Complete preflight that spawned no master Job, keying on that shape and not
# on why). All three used to `exit 1`, which made a deliberate refusal fire
# K8sUpgradeChainJobFailed with a pod log that stopped mid-stream — v1.35.8 sat
# Failed for 2d20h that way over an expired bank consent.
#
# It gets its OWN gauge rather than reusing k8s_upgrade_held, because the two
# are not the same fact and the report has to say which: a hold means the target
# is not upgradable at all, a deferral means today is not the day. The gauge
# carries the condition and detail as LABELS so the nightly report can name the
# blocking thing — "HELD" that never says why is precisely what cost 2d20h of
# nobody knowing a bank alert was holding Kubernetes back. Like held, it
# deliberately raises NO alert: the weekly report is the signal, and a condition
# worth paging about is already paging on its own account.
record_deferred() {
  local condition="$1" detail="$2"
  push_labeled k8s_upgrade_deferred \
    "condition=\"$(sanitize_label "$condition")\",detail=\"$(sanitize_label "$detail")\"" 1
  push k8s_upgrade_blocked 0
  push k8s_upgrade_held 0
  HALT_CHAIN=1
  echo "DEFERRED ($condition — will re-evaluate next run) preflight v$TARGET_VERSION:" >&2
  printf '%s\n' "$detail" >&2
}

halt_on_alert_query() {
  local gate_regex_src="${1:-}"
  # Optional 2nd arg: the node this phase drained. Its own
  # KubeletRunningContainersDrop is the drain, not a fault, and is dropped.
  # That rule fires on a >50% fall in running containers vs 10 min earlier,
  # held 5 min, so it fires on every node whose drain plus kubelet bump ends
  # within ~10 min of the evictions. On 2026-12-20 it did exactly that on
  # k8s-node2 (drain 21:29, uncordon 21:40:08, abort on the first soak check
  # at 21:40:58); the Job's retry then found the node on v1.35.12 and skipped
  # the soak, and the failed first pod kept JobFailed up for 3 h. A drop on
  # any OTHER node still blocks, and nothing else is filtered.
  local drained_node="${2:-}"
  # ALLOWLIST GATE. Blocks only on alertnames named in UPGRADE_GATE_ALERTS,
  # intersected with severity=critical. See that variable for the reasoning and
  # for the 34-of-120 review behind it.
  #
  # Two layers, both needed. severity=critical alone is far too broad: it means
  # "wake a human", so it counts application criticals a control-plane bump
  # cannot affect and no upgrade can make worse. The allowlist alone would be
  # too broad the other way if a rule's severity were ever downgraded.
  #
  # THIS QUERIES PROMETHEUS DIRECTLY, not Alertmanager (/api/v1/alerts on $PROM),
  # so an Alertmanager SILENCE does not affect whether the chain blocks. That is
  # deliberate and worth knowing: silencing a firing gate alert will NOT let the
  # upgrade proceed. Honouring silences was considered as a cheaper alternative
  # to this allowlist and rejected, because a silence is a notification
  # preference and can be set for reasons that have nothing to do with whether a
  # reboot is safe.
  local gate_regex=""
  [ -n "$gate_regex_src" ] && gate_regex="^($gate_regex_src)\$"

  # `grep` returns 1 when nothing matches → under `set -o pipefail` that
  # bubbles up and aborts the script via the caller's `alerts=$(...)`.
  # Trailing `|| true` on each grep handles the no-matches case.
  local critical_firing
  critical_firing=$(curl -sf "$PROM/api/v1/alerts" \
    | jq -r --arg drained "$drained_node" '.data.alerts[]
              | select(.state == "firing" and .labels.severity == "critical")
              | select(($drained == "")
                       or (.labels.alertname != "KubeletRunningContainersDrop")
                       or (.labels.instance != $drained))
              | .labels.alertname' 2>/dev/null \
    | sort -u || true)

  if [ -n "$gate_regex" ]; then
    # grep -E, NOT grep -vE: only the allowlisted names block.
    echo "$critical_firing" | { grep -E "$gate_regex" || true; }
  else
    echo "$critical_firing"
  fi
}

wait_for_node_ready() {
  local node="$1" want_version="$2" deadline=$(( $(date +%s) + 900 ))  # 15 min
  while [ "$(date +%s)" -lt "$deadline" ]; do
    local status kubelet
    status=$($KUBECTL get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
    kubelet=$($KUBECTL get node "$node" -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2>/dev/null | tr -d v || true)
    if [ "$status" = "True" ] && [ "$kubelet" = "$want_version" ]; then
      return 0
    fi
    sleep 15
  done
  return 1
}

# Pre-drain: find pods on $node whose PDB has zero disruptionsAllowed and
# delete them directly. Drain's eviction API respects PDBs and will loop
# forever on single-replica deployments with `minAvailable: 1` — common
# pattern on this cluster (e.g. Anubis instances default to replicas=1). A
# direct delete bypasses eviction; the parent Deployment recreates the pod
# elsewhere, because drain_node cordons the node before the first call.
# CNPG PDBs are skipped: CNPG switches the primary over by itself once its
# node is unschedulable, and deleting the primary forces a failover instead
# (2026-11-02: the primary was deleted 7 s before node5 was cordoned and every
# Postgres app crash-looped).
predrain_unstick() {
  local node="$1"
  $KUBECTL get pdb -A -o json | jq -r '
    .items[]
    | select(.status.disruptionsAllowed == 0)
    | select((.spec.selector.matchLabels // {}) | has("cnpg.io/cluster") | not)
    | "\(.metadata.namespace) \(.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(","))"
  ' | while read -r ns selector; do
    [ -z "$selector" ] && continue
    $KUBECTL -n "$ns" get pods --field-selector "spec.nodeName=$node,status.phase=Running" \
      -l "$selector" -o name 2>/dev/null \
      | while read -r pod; do
          echo "predrain_unstick: deleting PDB-blocked $ns/$pod (drain would loop on it)"
          $KUBECTL -n "$ns" delete "$pod" --wait=false || true
        done
  done
}

# CNPG and the drain (2026-12-20). CNPG checks for a switchover candidate
# when the primary's node turns unschedulable, and does not retry on a timer.
# If the only replica is still starting at the cordon (it was moved by the
# previous node's drain), it logs "no valid candidates", never looks again,
# and the drain loops on the primary's PDB with no end: node3 sat drained 26
# min, and the four full nodes left ClickHouse (rybbit) Pending, which fired
# ClickHouseDown. Two guards:
#  - cnpg_wait_ready: before the cordon, wait up to 10 min until every CNPG
#    cluster has all its instances ready.
#  - cnpg_switchover_nudge: in the drain watcher, if a primary still sits on
#    the cordoned node while its replicas are all ready and no switchover is
#    running, restart the CNPG operator pod (first after 5 min, then at most
#    every 5 min). Its startup reconcile sees the ready
#    replica and switches over, the same switchover the cordon should have
#    started. That is what unstuck it on 2026-12-20.
cnpg_clusters_json() {
  $KUBECTL get clusters.postgresql.cnpg.io -A -o json 2>/dev/null || echo '{"items":[]}'
}

cnpg_wait_ready() {
  local timeout="${1:-600}" waited=0 notready
  while :; do
    notready=$(cnpg_clusters_json | jq -r '.items[]
      | select((.status.readyInstances // 0) < (.spec.instances // 1))
      | "\(.metadata.namespace)/\(.metadata.name)"')
    [ -z "$notready" ] && return 0
    if [ "$waited" -ge "$timeout" ]; then
      echo "cnpg_wait_ready: still not ready after ${timeout}s: $notready; draining anyway"
      return 0
    fi
    echo "cnpg_wait_ready: waiting for CNPG instances: $notready"
    sleep 15
    waited=$((waited + 15))
  done
}

cnpg_switchover_nudge() {
  local node="$1" stamp="${CNPG_NUDGE_STAMP:-/tmp/cnpg-nudge}" now last stuck
  stuck=$(cnpg_clusters_json | jq -r '.items[]
    | select((.spec.instances // 1) > 1)
    | select((.status.readyInstances // 0) >= (.spec.instances // 1))
    | select(.status.targetPrimary == .status.currentPrimary)
    | "\(.metadata.namespace) \(.status.currentPrimary // "")"' \
    | while read -r ns primary; do
        [ -z "$primary" ] && continue
        [ "$($KUBECTL -n "$ns" get pod "$primary" -o jsonpath='{.spec.nodeName}' 2>/dev/null)" = "$node" ] \
          && echo "$ns/$primary"
      done)
  [ -z "$stuck" ] && return 0
  now=$(date +%s)
  last=$(cat "$stamp" 2>/dev/null || echo 0)
  [ $((now - last)) -lt 300 ] && return 0
  echo "$now" > "$stamp"
  echo "cnpg_switchover_nudge: primary $stuck still on cordoned $node with ready replicas; restarting the CNPG operator"
  $KUBECTL -n cnpg-system delete pod -l app.kubernetes.io/name=cloudnative-pg --wait=false || true
}

# Drain wrapper: hand Cloud's one-pod Deployments off the node, kick
# predrain_unstick before drain, then again every 60s in the background while
# drain runs (in case new pods land mid-drain). Drain exits when the node has
# no non-daemonset workload.
drain_node() {
  local node="$1"
  # A replica still starting at the cordon leaves CNPG with no switchover
  # candidate (see cnpg_wait_ready above).
  if declare -F cnpg_wait_ready >/dev/null; then
    cnpg_wait_ready 600
  fi
  # Cordon first, so pods predrain_unstick deletes, and the new pods of the
  # Cloud handoff, cannot land back here.
  $KUBECTL cordon "$node"
  # Best effort: a Deployment not ready in 4 min keeps its old pod, and the
  # drain evicts it as before.
  if declare -F cloud_drain_handoff >/dev/null; then
    cloud_drain_handoff "$node" 240 || echo "drain_node: Cloud handoff incomplete on $node; draining anyway"
  fi
  predrain_unstick "$node"
  # First nudge no sooner than 5 min after the cordon: CNPG's own switchover
  # normally takes seconds.
  date +%s > "${CNPG_NUDGE_STAMP:-/tmp/cnpg-nudge}"
  ( while kill -0 $$ 2>/dev/null; do
      sleep 60
      predrain_unstick "$node"
      if declare -F cnpg_switchover_nudge >/dev/null; then
        cnpg_switchover_nudge "$node"
      fi
    done ) &
  local watcher=$!
  trap "kill $watcher 2>/dev/null || true; release_node_lock" EXIT
  $KUBECTL drain "$node" --ignore-daemonsets --delete-emptydir-data --force --grace-period=300
  kill $watcher 2>/dev/null || true
  # Leave the node-lock release armed: the phase holds the lock until it exits.
  trap 'release_node_lock' EXIT
}

# ---------------------------------------------------------------------------
# Cluster topology — derived live so new nodes are covered automatically
# ---------------------------------------------------------------------------
# The old chain hardcoded master→node4→3→2→1 and silently skipped node5/node6
# (added 2026-05-26). Everything below enumerates nodes from `kubectl get nodes`
# instead, and SSHes by InternalIP (no .viktorbarzin.lan DNS record needed), so
# a freshly-joined worker is upgraded with ZERO pipeline changes.
#
# Self-preemption invariant preserved: a phase Job never runs on the node it
# drains. The master-drain Job runs on a worker (the "runner"); every
# worker-drain Job runs on the (already-upgraded) master.
worker_nodes() { $KUBECTL get nodes -l '!node-role.kubernetes.io/control-plane,!node-role.viktorbarzin.me/opportunistic' \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort; }
all_nodes() { { echo k8s-master; worker_nodes; } | sed '/^$/d'; }
# Flatcar workers: matched by the osImage the kubelet reports, so there is no
# label to forget.
is_flatcar() { $KUBECTL get node "$1" -o jsonpath='{.status.nodeInfo.osImage}' | grep -q '^Flatcar'; }
flatcar_nodes() { $KUBECTL get nodes -l '!node-role.viktorbarzin.me/opportunistic' \
  -o json | jq -r '.items[] | select(.status.nodeInfo.osImage | startswith("Flatcar")) | .metadata.name' | sort; }
# Nodes that take Kubernetes and containerd from apt.
apt_nodes() { all_nodes | while read -r n; do is_flatcar "$n" || echo "$n"; done; }
apt_worker_nodes() { apt_nodes | grep -vx k8s-master || true; }
# The per-node upgrade body for $1.
node_update_script() { if is_flatcar "$1"; then echo "$UPDATE_K8S_FLATCAR_SH"; else echo "$UPDATE_K8S_SH"; fi; }
flatcar_sysext_published() {
  curl -fsSL "$SYSEXT_SUMS_URL" | awk -v f="kubernetes-v$1-x86-64.raw" '$2 == f {found=1} END {exit !found}'
}
# Waits up to 10 min for $1 to report a boot ID other than $2.
wait_for_new_boot() {
  local node="$1" old="$2" deadline=$(( $(date +%s) + 600 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    [ "$($KUBECTL get node "$node" -o jsonpath='{.status.nodeInfo.bootID}' 2>/dev/null || true)" != "$old" ] && return 0
    sleep 10
  done
  return 1
}
# SSH target = the node's IPv4 InternalIP (avoids any DNS dependency).
# Since the dual-stack rollout (docs/plans/2026-11-02-cluster-dual-stack.md)
# every node carries TWO InternalIPs, v4 and v6. The old jsonpath returned
# both, space-joined, so ssh got "wizard@10.0.20.100 2001:..." and died with
# "hostname contains invalid characters": the 1.35.12 preflight failed that way
# (K8sUpgradeChainJobFailed, 2026-12-13). Pick the IPv4 one explicitly, and fail
# loudly rather than hand ssh a bare "wizard@".
ssh_target() {
  local ip
  ip=$($KUBECTL get node "$1" -o json | jq -r \
    '[.status.addresses[] | select(.type=="InternalIP") | .address | select(test("^[0-9]+(\\.[0-9]+){3}$"))][0] // empty')
  if [ -z "$ip" ]; then echo "ssh_target: no IPv4 InternalIP for node $1" >&2; return 1; fi
  echo "wizard@$ip"
}
# First worker not yet on $TARGET_VERSION, excluding $1 (the node the current
# phase is upgrading — still pending when this runs). Empty → all workers done.
next_pending_worker() {
  local n v exclude="${1:-}"
  while read -r n; do
    [ -z "$n" ] && continue
    [ "$n" = "$exclude" ] && continue
    v=$($KUBECTL get node "$n" -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2>/dev/null | tr -d v)
    [ "$v" != "$TARGET_VERSION" ] && { echo "$n"; return 0; }
  done < <(worker_nodes)
  # No worker left off-target. Explicit success — the loop's final `read` exits
  # 1 at EOF, and `next_w="$(next_pending_worker …)"` under `set -e` would abort
  # the chain BEFORE the postflight branch (cluster upgraded but no cleanup /
  # in_flight reset / success). Verified blocker — keep this return 0.
  return 0
}

# ---------------------------------------------------------------------------
# Chain definition — what comes after the current phase (dynamic)
# ---------------------------------------------------------------------------

NEXT_PHASE=""
NEXT_TARGET_NODE=""
NEXT_RUN_ON=""

case "$PHASE" in
  preflight)
    # master upgrade drains the control-plane node → its Job runs on a worker.
    NEXT_PHASE=master
    NEXT_RUN_ON="$(worker_nodes | head -1)" ;;
  master | worker)
    # Next worker still off-target (excluding the one this phase handled). Its
    # Job runs on the already-upgraded master (k8s-master, control-plane
    # toleration). Dynamic → every worker incl. node5/6 + any future node.
    next_w="$(next_pending_worker "${TARGET_NODE:-}")"
    if [ -n "$next_w" ]; then
      NEXT_PHASE=worker; NEXT_TARGET_NODE="$next_w"; NEXT_RUN_ON=k8s-master
    else
      NEXT_PHASE=postflight; NEXT_RUN_ON=""   # all workers on target
    fi ;;
  postflight)
    NEXT_PHASE="" ;;                          # end of chain
  *)
    echo "ERROR: unknown phase: $PHASE" >&2
    exit 2 ;;
esac

spawn_next() {
  if [ "${HALT_CHAIN:-0}" = "1" ]; then
    echo "Chain halted by preflight (gate blocked/held, or cluster not quiet) — not spawning next phase."
    return 0
  fi
  [ -z "$NEXT_PHASE" ] && { echo "End of chain."; return 0; }

  local job_name="k8s-upgrade-${NEXT_PHASE}-${TARGET_VERSION//./-}"
  [ -n "${NEXT_TARGET_NODE:-}" ] && job_name="${job_name}-${NEXT_TARGET_NODE}"

  # Retry-on-failure idempotency: skip an existing next-Job ONLY if it is
  # Active or Complete. A *Failed* Job (a phase that aborted on a transient
  # gate) is deleted and re-created — otherwise its deterministic name plus
  # ttlSecondsAfterFinished (7d) would block the whole chain from re-running
  # that phase until the dead Job aged out. (Stuck-pipeline fix 2026-06-17:
  # a transient critical alert wedged the 1.34.9 preflight for 5 days.)
  if $KUBECTL -n "$NS" get job "$job_name" >/dev/null 2>&1; then
    local job_failed
    job_failed=$($KUBECTL -n "$NS" get job "$job_name" \
      -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' 2>/dev/null || true)
    if [ "$job_failed" = "True" ]; then
      echo "Next Job $job_name exists but FAILED — deleting and re-spawning."
      $KUBECTL -n "$NS" delete job "$job_name" --wait=true >/dev/null 2>&1 || true
    else
      echo "Next Job $job_name already exists (active/complete); idempotent skip."
      return 0
    fi
  fi

  local scheduling_block=""
  case "${NEXT_RUN_ON:-}" in
    k8s-master)
      scheduling_block=$'      nodeSelector:\n        kubernetes.io/hostname: k8s-master\n      tolerations:\n        - key: node-role.kubernetes.io/control-plane\n          operator: Exists\n          effect: NoSchedule' ;;
    "")
      scheduling_block="" ;;
    # A specific worker (the master phase runs on 'worker_nodes | head -1' = node1).
    # node1's nvidia.com/gpu taint is NoSchedule since 2026-07-19 (code-j3tx), so the
    # job needs the GPU toleration to land there; harmless no-op on non-GPU workers.
    *)
      scheduling_block=$'      nodeSelector:\n        kubernetes.io/hostname: '"$NEXT_RUN_ON"$'\n      tolerations:\n        - key: nvidia.com/gpu\n          operator: Exists\n          effect: NoSchedule' ;;
  esac

  export JOB_NAME="$job_name"
  export PHASE_NEXT="$NEXT_PHASE"
  export TARGET_NODE_NEXT="${NEXT_TARGET_NODE:-}"
  export TARGET_VERSION_LABEL="${TARGET_VERSION//./-}"
  export SCHEDULING_BLOCK="$scheduling_block"
  # TARGET_VERSION, KIND, IMAGE inherited from current env

  echo "Spawning next Job: $job_name (phase=$NEXT_PHASE target=${NEXT_TARGET_NODE:-} run_on=${NEXT_RUN_ON:-anywhere})"
  # python3 expandvars replaces $VAR / ${VAR} from env, same semantics as
  # envsubst but available in the claude-agent-service image (which lacks
  # gettext-base). Multi-line $SCHEDULING_BLOCK is preserved correctly.
  python3 -c 'import os,sys;sys.stdout.write(os.path.expandvars(sys.stdin.read()))' \
    <"$JOB_TEMPLATE" | $KUBECTL apply -f -
}

# ---------------------------------------------------------------------------
# Phase bodies
# ---------------------------------------------------------------------------

phase_preflight() {
  log "Starting preflight (target v$TARGET_VERSION, kind=$KIND)"

  # 0. Auto-upgrade compat gate (compat-gate.py): refuse the upgrade if a critical
  #    addon, an in-use deprecated API, or a node's containerd is too old for the
  #    target. Runs FIRST — before any mutation (etcd snapshot, drains) — so a
  #    refusal is cheap. The gate CLASSIFIES the refusal (exit code):
  #      0 safe      -> proceed
  #      2 actionable -> record_blocked (a newer addon version would clear it)
  #      4 held       -> record_held (waiting on upstream / a pinned addon)
  #      3/other err  -> fail-safe: treat as actionable block
  #    blocked/held push the gauge DEFINITIVELY (one value per run — no pre-reset
  #    flap that would re-notify the alert nightly) and set HALT_CHAIN so the Job
  #    Completes cleanly without advancing the chain. This is what makes
  #    unattended minor upgrades safe AND quiet: proceed when supported, alert
  #    only when there's something to do, hold silently when there isn't.
  local gate_out gate_rc=0
  gate_out=$(python3 /scripts/compat-gate.py "$TARGET_VERSION" < /scripts/addon-compat.json 2>&1) || gate_rc=$?
  case "$gate_rc" in
    0)
      push k8s_upgrade_blocked 0
      push k8s_upgrade_held 0
      # Clear any deferral from a previous run BEFORE the quiet checks below get
      # a chance to set it again — the gauge never expires on its own.
      push k8s_upgrade_deferred 0
      echo "compat-gate passed for v$TARGET_VERSION"
      ;;
    4)
      record_held "$gate_out"
      return 0
      ;;
    2)
      record_blocked "$gate_out"
      return 0
      ;;
    *)
      record_blocked "gate ERROR (rc=$gate_rc) — failing safe as an actionable block:"$'\n'"$gate_out"
      return 0
      ;;
  esac

  # 0b. Flatcar workers move to the target through the Flatcar sysext bakery's
  #     kubernetes extension. The bakery builds each release within about a
  #     day, and has skipped some (1.35.7 never appeared). Hold until the
  #     target is published, so the chain never upgrades the control plane and
  #     then stops at a Flatcar worker.
  local flatcar
  flatcar=$(flatcar_nodes | tr '\n' ' ')
  if [ -n "${flatcar// /}" ] && ! flatcar_sysext_published "$TARGET_VERSION"; then
    record_held "kubernetes-v$TARGET_VERSION-x86-64.raw is not in $SYSEXT_SUMS_URL yet; Flatcar workers waiting for it: $flatcar"
    return 0
  fi

  # 1. All nodes Ready + no pressure (Opportunistic workers excepted)
  local bad_nodes
  bad_nodes=$($KUBECTL get nodes -l '!node-role.viktorbarzin.me/opportunistic' -o json | jq -r '
    .items[]
    | select(
        (.status.conditions[] | select(.type=="Ready").status) != "True"
        or (.status.conditions[] | select(.type=="MemoryPressure").status) == "True"
        or (.status.conditions[] | select(.type=="DiskPressure").status) == "True")
    | .metadata.name')
  if [ -n "$bad_nodes" ]; then
    slack "DEFERRED preflight — nodes unhealthy: $bad_nodes"
    record_deferred nodes_unhealthy \
      "not Ready / under memory or disk pressure: $(echo "$bad_nodes" | tr '\n' ' ')"
    return 0
  fi

  # 2. Halt-on-alert. RecentNodeReboot is fully redundant with check 3
  # (inline quiet-baseline) below — both surface "a node rebooted recently".
  # Including it here meant the chain refused to start for 1h after EVERY
  # kured reboot of any node (kured fires whenever /var/run/reboot-required
  # is set, often daily). Now skipped — check 3 is the single source of truth
  # for "is the cluster quiet enough to upgrade".
  local alerts
  alerts=$(halt_on_alert_query "$UPGRADE_GATE_ALERTS")
  if [ -n "$alerts" ]; then
    slack "DEFERRED preflight — firing critical alerts:\n$alerts"
    record_deferred firing_critical_alerts "$(echo "$alerts" | tr '\n' ' ')"
    return 0
  fi

  # 3. Quiet-baseline check — fail if any node had a Ready transition in the
  # last 10 min. Tightened from 3600s → 600s on 2026-05-21 after diagnosing
  # that the previous 1h window meant the chain couldn't run after any
  # reboot for an hour. 10min is sufficient for kubelet/control-plane to
  # stabilise; the kured-sentinel-gate DaemonSet enforces the broader
  # 24h-between-cluster-reboots invariant.
  local recent=0 recent_node="" now_ep ts_ep
  now_ep=$(date -u +%s)
  # Two fields per line ("<node> <ready-transition-ts>") so the deferral reason
  # can name the node that moved, not just that one did.
  while IFS=' ' read -r node ts; do
    [ -z "$ts" ] && continue
    # Portable ISO8601(UTC) -> epoch. GNU `date -d` parses ISO8601 directly;
    # busybox `date` (the ghcr claude-agent-service base) does NOT and needs an
    # explicit -D format. Before 2026-06-17 the bare `date -d "$ts"` silently
    # failed on busybox, making this whole settle-window check a no-op. On
    # parse failure, warn + skip the node (never silently treat it as quiet).
    ts_ep=$(date -u -d "$ts" +%s 2>/dev/null || true)
    if [ -z "$ts_ep" ]; then ts_ep=$(date -u -D '%Y-%m-%dT%H:%M:%SZ' -d "$ts" +%s 2>/dev/null || true); fi
    if [ -z "$ts_ep" ]; then echo "WARN quiet-baseline: cannot parse Ready ts '$ts' (date impl?); skipping"; continue; fi
    if [ "$(( now_ep - ts_ep ))" -lt 600 ]; then recent=1; recent_node="$node"; break; fi
  done < <($KUBECTL get nodes -l '!node-role.viktorbarzin.me/opportunistic' -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .status.conditions[?(@.type=="Ready")]}{.lastTransitionTime}{"\n"}{end}{end}')
  if [ "$recent" -eq 1 ]; then
    slack "DEFERRED preflight — $recent_node transitioned Ready <10min ago (settle window)"
    record_deferred settle_window "$recent_node went Ready less than 600s ago"
    return 0
  fi

  # 4. kubeadm upgrade plan matches target. `plan` runs the same CoreDNS
  # preflight as `apply`; once master's kubeadm is on the new version it errors
  # on a Keel-drifted CoreDNS (start version unsupported) and, under pipefail,
  # aborts this whole check. Ignore the two CoreDNS checks here too so plan
  # still emits its "kubeadm upgrade apply vX.Y.Z" line. (See update_k8s.sh.)
  #
  # SKIP this gate when k8s-master is ALREADY on TARGET_VERSION — a partial-chain
  # resume (master + earlier workers done, later workers still pending). `kubeadm
  # upgrade plan` run on an at-target master prints NO "kubeadm upgrade apply
  # vX.Y.Z" line, so the parse below yields an EMPTY plan_target and the `!=`
  # check aborts every run — even though the chain just needs to finish the
  # remaining workers (phase_master self-skips an at-target master the same way,
  # below). Confirmed root cause of the 1.34.9 preflight aborts (2026-06-18):
  # master was already on 1.34.9 while node2-6 lagged on 1.34.8, so every nightly
  # preflight died here with an empty `plan target  ≠ requested 1.34.9`.
  local master_kubelet_v
  master_kubelet_v=$($KUBECTL get node k8s-master -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2>/dev/null | tr -d v)
  if [ "$master_kubelet_v" = "$TARGET_VERSION" ]; then
    log "preflight — k8s-master already on v$TARGET_VERSION; skipping kubeadm-plan-target gate (workers still pending)"
  else
    # Pass the EXPLICIT target version. Without it, `kubeadm upgrade plan` (run by
    # the OLD kubeadm still on master) auto-proposes only the current minor's
    # latest patch — fine for a patch upgrade, but for a MINOR upgrade it never
    # proposes the next minor, so plan_target came back as 1.34.x (or empty,
    # "falling back to stable-1.34") and this gate ABORTED every 1.35 attempt
    # (blocked last night's 1.34.9->1.35.6 run even though the compat gate passed,
    # 2026-06-24). `kubeadm upgrade plan v1.35.6` correctly emits the
    # "kubeadm upgrade apply v1.35.6" line (verified on master). Works for patches too.
    local plan_target
    plan_target=$(ssh "${SSH_OPTS[@]}" "$(ssh_target k8s-master)" "sudo kubeadm upgrade plan v$TARGET_VERSION --ignore-preflight-errors=CoreDNSMigration,CoreDNSUnsupportedPlugins" \
      | grep -oE 'kubeadm upgrade apply v[0-9]+\.[0-9]+\.[0-9]+' \
      | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -1 | tr -d v)
    if [ "$plan_target" != "$TARGET_VERSION" ]; then
      slack "ABORT preflight — kubeadm plan target $plan_target ≠ requested $TARGET_VERSION"
      exit 1
    fi
  fi

  # 4b. apiserver-OIDC drift check (backstop for the rbac stack's kubeadm-config
  # reconciliation). A `kubeadm upgrade` REGENERATES the apiserver manifest from
  # kubeadm-config; if kubeadm-config still carries the legacy single-issuer
  # --oidc-* args instead of --authentication-config, the regenerated apiserver
  # loses structured multi-issuer auth → kubectl + dashboard SSO break AFTER the
  # upgrade. This is RECOVERABLE (the apiserver does NOT crash — verified by an
  # isolated repro 2026-06-24; the chain's post-master restore.sh re-adds the flag,
  # and the rbac stack reconciles kubeadm-config so it won't recur) — so this is an
  # ALERT, not a block. (NB the 2026-06-24 stall was NOT this — it was etcd IO
  # starvation; see docs/post-mortems/2026-06-24-kubeadm-oidc-drift-apiserver-upgrade-stall.md.)
  # Skip on an at-target master (resume — no apiserver regen).
  if [ "$master_kubelet_v" != "$TARGET_VERSION" ]; then
    local apiserver_diff
    apiserver_diff=$(ssh "${SSH_OPTS[@]}" "$(ssh_target k8s-master)" "sudo kubeadm upgrade diff v$TARGET_VERSION 2>/dev/null" || true)
    if echo "$apiserver_diff" | grep -qE '^-[[:space:]].*--authentication-config'; then
      slack "WARN preflight — kubeadm upgrade will DROP --authentication-config (kubeadm-config OIDC drift). SSO breaks post-upgrade until restore.sh re-adds it; re-apply the rbac stack to reconcile kubeadm-config. Proceeding (recoverable, not a crash)."
    fi
  fi

  # 4c. Reclaim kubeadm scratch on master. `kubeadm upgrade apply` dumps a full
  # ~400MB etcd DB backup into /etc/kubernetes/tmp/kubeadm-backup-etcd-<ts>/ before
  # every etcd upgrade and NEVER cleans it up — 145 dirs / 28GB had accumulated by
  # 2026-06-24, pushing master root fs to 73% (image-GC churn + extra write IO on
  # the shared HDD where etcd lives — a contributor to the etcd IO starvation that
  # stalled that run, see post-mortem). Real etcd backups go to NFS, so these are
  # throwaway. Prune ones >3 days old (keeps a short rollback window). Best-effort;
  # never aborts the chain.
  if [ "$master_kubelet_v" != "$TARGET_VERSION" ]; then
    ssh "${SSH_OPTS[@]}" "$(ssh_target k8s-master)" \
      "sudo find /etc/kubernetes/tmp -maxdepth 1 -type d \( -name 'kubeadm-backup-*' -o -name 'kubeadm-upgraded-manifests*' \) -mtime +3 -exec rm -rf {} + 2>/dev/null; echo -n 'master root after prune: '; df -h / | awk 'NR==2{print \$5\" used, \"\$4\" free\"}'" \
      || echo "kubeadm-scratch prune skipped (ssh/df failed) — non-fatal"
  fi

  # 5. Push in-flight + started_timestamp metrics + ns annotations
  $KUBECTL annotate ns "$NS" \
    "viktorbarzin.me/k8s-upgrade-in-flight=$(date -u +%FT%TZ)" \
    "viktorbarzin.me/k8s-upgrade-target=$TARGET_VERSION" \
    --overwrite
  push k8s_upgrade_in_flight 1
  push k8s_upgrade_started_timestamp "$(date +%s)"
  push k8s_upgrade_snapshot_taken 0

  # 6. Trigger backup-etcd Job, wait, verify size
  local snap_job="pre-upgrade-etcd-${TARGET_VERSION//./-}-$(date +%s)"
  $KUBECTL -n default create job --from=cronjob/backup-etcd "$snap_job"
  if ! $KUBECTL -n default wait --for=condition=complete --timeout=600s "job/$snap_job"; then
    $KUBECTL -n default describe "job/$snap_job" | tail -30
    slack "ABORT preflight — etcd snapshot Job did not complete in 10 min"
    exit 1
  fi
  local snap_log size snap_file
  snap_log=$($KUBECTL -n default logs "job/$snap_job" -c backup-manage --tail=20 || \
             $KUBECTL -n default logs "job/$snap_job" --tail=20)
  size=$(echo "$snap_log" | grep -E '^Backup done:' | grep -oE '\([0-9]+ bytes\)' | grep -oE '[0-9]+' || true)
  snap_file=$(echo "$snap_log" | grep -E '^Backup done:' | awk '{print $3}' || true)
  if [ -z "$size" ] || [ "$size" -lt 1024 ]; then
    slack "ABORT preflight — etcd snapshot empty (size='${size:-unknown}')"
    exit 1
  fi
  $KUBECTL annotate ns "$NS" \
    "viktorbarzin.me/k8s-upgrade-snapshot-path=nfs://192.168.1.127:/srv/nfs/etcd-backup/$snap_file" \
    --overwrite
  push k8s_upgrade_snapshot_taken 1

  # 7. Containerd skew fix on master (if master < workers)
  local master_ctr worker_max=0.0.0
  master_ctr=$(ssh "${SSH_OPTS[@]}" "$(ssh_target k8s-master)" "containerd --version | awk '{print \$3}' | tr -d v")
  local n
  while read -r n; do
    [ -z "$n" ] && continue
    local v
    v=$(ssh "${SSH_OPTS[@]}" "$(ssh_target "$n")" "containerd --version | awk '{print \$3}' | tr -d v")
    [ "$(printf '%s\n%s' "$v" "$worker_max" | sort -V | tail -1)" = "$v" ] && worker_max="$v"
  # Not Flatcar workers: their containerd comes with the OS release, and
  # apt has no containerd.io build matching it.
  done < <(apt_worker_nodes)
  if [ "$(printf '%s\n%s' "$master_ctr" "$worker_max" | sort -V | head -1)" = "$master_ctr" ] \
     && [ "$master_ctr" != "$worker_max" ]; then
    log "Master containerd $master_ctr < workers $worker_max — bumping"
    ssh "${SSH_OPTS[@]}" "$(ssh_target k8s-master)" \
      "sudo apt-mark unhold containerd.io && sudo apt-get install -y containerd.io='$worker_max-1' \
       && sudo apt-mark hold containerd.io && sudo systemctl restart containerd"
    wait_for_node_ready k8s-master "$($KUBECTL get node k8s-master -o jsonpath='{.status.nodeInfo.kubeletVersion}' | tr -d v)" \
      || { slack "ABORT — k8s-master not Ready after containerd bump"; exit 1; }
    log "Master containerd: $master_ctr → $worker_max. Master Ready."
  fi

  # 8. Apt repo URL rewrite (minor only)
  if [ "$KIND" = "minor" ]; then
    local target_minor="${TARGET_VERSION%.*}"
    while read -r n; do
      [ -z "$n" ] && continue
      ssh "${SSH_OPTS[@]}" "$(ssh_target "$n")" \
        "echo 'deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v$target_minor/deb/ /' | sudo tee /etc/apt/sources.list.d/kubernetes.list \
         && curl -fsSL 'https://pkgs.k8s.io/core:/stable:/v$target_minor/deb/Release.key' \
              | sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg --batch --yes \
         && sudo apt-get update"
    done < <(apt_nodes)
    log "Apt repo rewritten to v$target_minor/deb on the apt nodes"
  fi

  log "Preflight clean. Snapshot at nfs://...$snap_file ($size bytes). Dispatching master Job."
}

phase_master() {
  # Idempotency: skip the whole phase if k8s-master is already on target.
  # The chain can re-run after a partial failure (e.g. workers got cut
  # short); without this short-circuit we re-drain and re-kubeadm an
  # already-upgraded master for no reason. Added 2026-05-23.
  local current_v
  current_v=$($KUBECTL get node k8s-master -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2>/dev/null | tr -d v)
  if [ "$current_v" = "$TARGET_VERSION" ]; then
    log "k8s-master already on v$TARGET_VERSION (kubelet=$current_v) — skipping master phase"
    return 0
  fi

  log "Draining k8s-master"

  # Re-check halt-on-alert before drain. Always ignore RecentNodeReboot —
  # the chain itself causes node reboots, so this alert firing is expected
  # mid-chain (e.g. master was already upgraded+rebooted before this phase).
  local alerts
  alerts=$(halt_on_alert_query "$UPGRADE_GATE_ALERTS")
  [ -n "$alerts" ] && abort "master — alerts firing pre-drain: $alerts"

  # Quiesce noisy operators that crashloop when apiserver briefly disappears
  # during the static-pod manifest swaps. The crashloop generates a disk-I/O
  # storm (~500 MB/s observed from tigera-operator alone) that slows the
  # apiserver↔kubelet status sync past kubeadm's hardcoded 5-min watch on
  # `kubernetes.io/config.hash`, causing kubeadm to roll back the upgrade.
  #
  # The data plane (calico-node DaemonSet, calico-typha, calico-kube-controllers)
  # keeps running unchanged — only the OPERATOR (a config reconciler) goes away
  # briefly. Restored at the end of the phase below.
  #
  # Long-term fix: HA control plane (3 masters) so apiserver never goes down
  # — see docs/plans/2026-05-21-ha-control-plane-{design,plan}.md (beads code-n0ow).
  take_node_lock k8s-master
  drain_node k8s-master

  # Quiesce tigera-operator ONLY for the kubeadm window. Drain happens FIRST (it
  # doesn't blip the apiserver — only the static-pod swaps in `kubeadm upgrade
  # apply` do), then quiesce right before that. The EXIT trap GUARANTEES the
  # operator is restored even if any step below aborts: on 2026-06-17 the master
  # run aborted on a post-upgrade gate AFTER quiescing, the idempotent retry then
  # skipped the (now already-on-target) master phase, and the operator sat at 0
  # for ~1.5h. The trap is set AFTER drain_node so drain_node's own EXIT trap
  # (background predrain-watcher cleanup) can't clobber it.
  echo "Quiescing tigera-operator for the kubeadm window (it crashes on apiserver outage)"
  $KUBECTL -n tigera-operator scale deploy tigera-operator --replicas=0 2>&1 || true
  trap '$KUBECTL -n tigera-operator scale deploy tigera-operator --replicas=1 >/dev/null 2>&1 || true; release_node_lock' EXIT

  log "Running update_k8s.sh on k8s-master (--role master --release $TARGET_VERSION)"
  ssh "${SSH_OPTS[@]}" "$(ssh_target k8s-master)" 'bash -s' \
    < "$UPDATE_K8S_SH" -- --role master --release "$TARGET_VERSION"

  $KUBECTL uncordon k8s-master

  wait_for_node_ready k8s-master "$TARGET_VERSION" \
    || { slack "ABORT — k8s-master not Ready or wrong version after upgrade"; exit 1; }

  local not_ready
  # `grep -v Running` returns 1 when all pods are Running (happy path);
  # under `set -o pipefail` that aborts the script. Wrap in `|| true`.
  not_ready=$($KUBECTL -n kube-system get pods -l 'tier=control-plane' --no-headers 2>/dev/null \
    | { grep -v Running || true; } | wc -l)
  if [ "$not_ready" -gt 0 ]; then
    slack "ABORT — $not_ready control-plane pods not Running after master upgrade"
    exit 1
  fi

  alerts=$(halt_on_alert_query "$UPGRADE_GATE_ALERTS" k8s-master)
  [ -n "$alerts" ] && abort "master — alerts firing post-upgrade: $alerts"

  # Re-apply apiserver OIDC. `kubeadm upgrade apply` regenerates the apiserver
  # static-pod manifest and DROPS --authentication-config, silently breaking SSO
  # (kubectl/kubelogin + the dashboard) until re-applied — historically a manual
  # `tg apply` of the rbac stack after every control-plane bump. Automate it here
  # while tigera-operator is STILL quiesced, so the flag-add apiserver restart
  # cannot crashloop the operator. Single source of truth: the rbac stack
  # publishes the exact script its own null_resource runs to a kube-system
  # ConfigMap; it is idempotent and health-gates /livez with auto-rollback, and a
  # failure here is NON-FATAL (the version upgrade already succeeded — only SSO
  # would lag until the next rbac apply).
  local oidc_restore
  oidc_restore=$($KUBECTL -n kube-system get configmap apiserver-oidc-restore \
    -o jsonpath='{.data.restore\.sh}' 2>/dev/null || true)
  if [ -n "$oidc_restore" ]; then
    log "Re-applying apiserver OIDC after master upgrade"
    printf '%s' "$oidc_restore" | ssh "${SSH_OPTS[@]}" "$(ssh_target k8s-master)" 'bash -s' \
      || slack "WARN: apiserver OIDC re-apply exited non-zero — verify SSO"
    if ssh "${SSH_OPTS[@]}" "$(ssh_target k8s-master)" \
         'sudo grep -q -- "--authentication-config=" /etc/kubernetes/manifests/kube-apiserver.yaml'; then
      log "apiserver OIDC restored (--authentication-config present)"
    else
      slack "WARN: --authentication-config absent after re-apply — SSO down; run the rbac apiserver_oidc_config apply"
    fi
  else
    slack "WARN: apiserver-oidc-restore ConfigMap missing — skipping OIDC re-apply (apply the rbac stack)"
  fi

  # Restore tigera-operator (happy path) + clear the safety-net EXIT trap.
  echo "Restoring tigera-operator"
  $KUBECTL -n tigera-operator scale deploy tigera-operator --replicas=1 2>&1 || true
  trap - EXIT

  log "Master on v$TARGET_VERSION, control-plane Running. Dispatching worker chain."
}

phase_worker() {
  [ -z "$TARGET_NODE" ] && { echo "ERROR: worker phase requires TARGET_NODE"; exit 2; }

  # Idempotency: skip if target node is already on target version. Same
  # rationale as phase_master — chains re-running after partial completion
  # shouldn't re-drain an already-upgraded worker. Added 2026-05-23.
  local current_v
  current_v=$($KUBECTL get node "$TARGET_NODE" -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2>/dev/null | tr -d v)
  if [ "$current_v" = "$TARGET_VERSION" ]; then
    log "$TARGET_NODE already on v$TARGET_VERSION (kubelet=$current_v) — skipping worker phase"
    return 0
  fi

  log "Draining $TARGET_NODE"

  # Halt-on-alert wait (up to 30 min). Ignore RecentNodeReboot — the chain
  # just rebooted a node, that's the cause and is expected.
  local attempt alerts
  for attempt in $(seq 1 30); do
    alerts=$(halt_on_alert_query "$UPGRADE_GATE_ALERTS")
    [ -z "$alerts" ] && break
    echo "Waiting for alerts to clear (attempt $attempt/30): $alerts"
    sleep 60
  done
  [ -n "$alerts" ] && abort "$TARGET_NODE — alerts firing after 30min: $alerts"

  take_node_lock "$TARGET_NODE"
  drain_node "$TARGET_NODE"

  local script boot_id
  script=$(node_update_script "$TARGET_NODE")
  boot_id=$($KUBECTL get node "$TARGET_NODE" -o jsonpath='{.status.nodeInfo.bootID}')
  # Literal lines: Loki searches match on this text.
  if [ "$script" = "$UPDATE_K8S_FLATCAR_SH" ]; then
    log "Running update_k8s_flatcar.sh on $TARGET_NODE (--role worker --release $TARGET_VERSION)"
  else
    log "Running update_k8s.sh on $TARGET_NODE (--role worker --release $TARGET_VERSION)"
  fi
  ssh "${SSH_OPTS[@]}" "$(ssh_target "$TARGET_NODE")" 'bash -s' \
    < "$script" -- --role worker --release "$TARGET_VERSION"

  # A Flatcar worker reboots into the new kubelet 5 s after the script
  # returns; uncordon only once the new boot is up, so nothing lands on it
  # just before it goes down.
  if [ "$script" = "$UPDATE_K8S_FLATCAR_SH" ]; then
    wait_for_new_boot "$TARGET_NODE" "$boot_id" \
      || { slack "ABORT — $TARGET_NODE did not reboot after the sysext swap"; exit 1; }
  fi

  $KUBECTL uncordon "$TARGET_NODE"

  wait_for_node_ready "$TARGET_NODE" "$TARGET_VERSION" \
    || { slack "ABORT — $TARGET_NODE not Ready or wrong version"; exit 1; }

  # Daemonsets back on the node
  local missing=0
  for ds in calico-node kube-proxy; do
    local count
    count=$($KUBECTL get pods -A -o wide --field-selector "spec.nodeName=$TARGET_NODE,status.phase=Running" --no-headers \
      | awk -v d="$ds" '$2 ~ d {n++} END{print n+0}')
    [ "$count" -lt 1 ] && missing=$((missing+1))
  done
  [ "$missing" -gt 0 ] && { slack "WARN $TARGET_NODE — $missing daemonset(s) missing"; }

  # 10-min soak with halt-on-alert (RecentNodeReboot ignored — we know we restarted it)
  echo "Soaking $TARGET_NODE for 10 min..."
  for i in $(seq 1 10); do
    alerts=$(halt_on_alert_query "$UPGRADE_GATE_ALERTS" "$TARGET_NODE")
    [ -n "$alerts" ] && abort "$TARGET_NODE mid-soak — alerts: $alerts"
    sleep 60
  done

  log "$TARGET_NODE on v$TARGET_VERSION. Soaked clean (10 min)."
}

phase_postflight() {
  log "Running postflight"

  # Belt-and-suspenders: ensure tigera-operator is back to 1 at chain end. The
  # master phase's EXIT trap already restores it, but a master phase that was
  # skipped-on-retry (master already on target) never quiesces OR restores, so
  # if an earlier aborted attempt left it down this is the final guarantee.
  $KUBECTL -n tigera-operator scale deploy tigera-operator --replicas=1 >/dev/null 2>&1 || true

  # All nodes at target. Opportunistic workers are left out: the physical-node
  # playbook moves them to the new version after this chain.
  local versions wrong
  versions=$($KUBECTL get nodes -l '!node-role.viktorbarzin.me/opportunistic' -o jsonpath='{range .items[*]}{.metadata.name}:{.status.nodeInfo.kubeletVersion}{"\n"}{end}')
  # `grep -v` returns 1 when all nodes are on target (the happy path —
  # exactly when postflight SHOULD succeed); under `set -o pipefail` that
  # would abort the script right at the moment of victory.
  wrong=$(echo "$versions" | { grep -v ":v${TARGET_VERSION}\$" || true; } | wc -l)
  if [ "$wrong" -ne 0 ]; then
    slack "ABORT postflight — $wrong node(s) off target:\n$versions"
    exit 1
  fi

  # No alerts firing. Ignore RecentNodeReboot — by definition we just
  # rebooted every node; this alert clears naturally in <1h.
  local alerts
  alerts=$(halt_on_alert_query "$UPGRADE_GATE_ALERTS")
  [ -n "$alerts" ] && { echo "WARN postflight — alerts still firing: $alerts" >&2
    slack "Postflight WARN — alerts still firing (cluster on target, please check):\n$alerts"; }

  # Pod-ready ratio
  local ratio
  ratio=$(curl -sf "$PROM/api/v1/query" \
            --data-urlencode 'query=sum(kube_pod_status_ready{condition="true"}) / sum(kube_pod_status_phase{phase="Running"})' \
          | jq -r '.data.result[0].value[1] // "0"')

  # ---------------------------------------------------------------------------
  # Deeper smoke tests — catch a cluster that's "all pods Running" but actually
  # broken after the upgrade (dead apiserver health endpoints, broken
  # CoreDNS/in-cluster DNS, or a control-plane component that's only superficially
  # up). Uses ONLY the chain's existing permissions: read-only kubectl raw API
  # reads + this pod's own resolver. No new pods/exec/images/RBAC. We do NOT
  # rollback — kubeadm can't downgrade — we halt loudly for a human.
  local smoke_failed=0

  # CoreDNS follows kubeadm (Viktor, 2026-10-19): after every Kubernetes
  # upgrade it moves to the version this release's kubeadm ships. kubeadm's
  # own addon phase stays skipped in update_k8s.sh because it would replace
  # the technitium-owned Corefile, so coredns-sync.py sets only the image, and
  # only forward (a newer live CoreDNS is left alone). It checks DNS against
  # every CoreDNS pod before and after, and rolls back a failed rollout. A
  # rolled-back sync leaves the cluster on the old, working CoreDNS, so that
  # warns and continues; the DNS smoke test below runs either way. After the
  # image it re-applies the required anti-affinity the same way.
  local cd_images cd_out cd_rc=0 cd_result
  cd_images=$(ssh "${SSH_OPTS[@]}" "$(ssh_target k8s-master)" \
    "kubeadm config images list --kubernetes-version v$TARGET_VERSION" 2>/dev/null || true)
  if [ -z "$cd_images" ]; then
    slack "WARN postflight: could not read kubeadm's image list on k8s-master; CoreDNS left as is"
  else
    cd_out=$(printf '%s\n' "$cd_images" | python3 /scripts/coredns-sync.py --images-list - 2>&1) || cd_rc=$?
    echo "$cd_out"
    cd_result=$(printf '%s\n' "$cd_out" | tail -1)
    case "$cd_result" in
      result=upgraded*)                     log "CoreDNS moved to kubeadm's version for v$TARGET_VERSION ($cd_result)" ;;
      result=unchanged*)                    echo "CoreDNS already on kubeadm's version for v$TARGET_VERSION" ;;
      result=newer*|result=unknown*)        log "CoreDNS left as is for v$TARGET_VERSION: $cd_result" ;;
      result=rolled-back*|result=dns-broken-before*)
                                            slack "WARN postflight: CoreDNS sync not applied: $cd_result" ;;
      *) smoke_failed=1
         slack "postflight FAIL: CoreDNS sync: ${cd_result:-no result} (rc=$cd_rc)" ;;
    esac
    # Then the anti-affinity that keeps the 3 replicas on 3 nodes, from the
    # rule the technitium stack publishes in kube-system/coredns-affinity.
    case "$cd_result" in
      *" affinity=applied")                 log "CoreDNS anti-affinity re-applied: one pod per node again" ;;
      *" affinity=in-sync"|*" affinity=skipped") ;;
      *" affinity=rollback-failed")         smoke_failed=1
                                            slack "postflight FAIL: CoreDNS anti-affinity: $cd_result" ;;
      *" affinity="*)                       slack "WARN postflight: CoreDNS anti-affinity not re-applied: $cd_result" ;;
    esac
  fi

  # 1. apiserver health endpoints. `kubectl get --raw` exits non-zero on a
  #    non-200, which under `set -e` would abort — capture rc explicitly.
  local readyz_out readyz_rc=0 livez_out livez_rc=0
  readyz_out=$($KUBECTL get --raw='/readyz' 2>&1) || readyz_rc=$?
  if [ "$readyz_rc" -ne 0 ] || [ "$readyz_out" != "ok" ]; then
    smoke_failed=1
    slack "postflight smoke FAIL — apiserver /readyz not ok (rc=$readyz_rc, body='${readyz_out:0:200}')"
  fi
  livez_out=$($KUBECTL get --raw='/livez' 2>&1) || livez_rc=$?
  if [ "$livez_rc" -ne 0 ] || [ "$livez_out" != "ok" ]; then
    smoke_failed=1
    slack "postflight smoke FAIL — apiserver /livez not ok (rc=$livez_rc, body='${livez_out:0:200}')"
  fi

  # 2. In-cluster DNS resolution from THIS pod's resolver. If CoreDNS / kube-dns
  #    is broken after the upgrade, resolving the apiserver's cluster service
  #    name fails here even though pods may still look Running.
  local dns_rc=0
  python3 -c 'import socket; socket.gethostbyname("kubernetes.default.svc.cluster.local")' >/dev/null 2>&1 || dns_rc=$?
  if [ "$dns_rc" -ne 0 ]; then
    smoke_failed=1
    slack "postflight smoke FAIL — in-cluster DNS broken (could not resolve kubernetes.default.svc.cluster.local; CoreDNS down?)"
  fi

  # 3. Core kube-system pods Running: control-plane statics (apiserver,
  #    controller-manager, scheduler, etcd) AND CoreDNS. `grep -v Running`
  #    returns 1 when everything is Running (the happy path) → wrap in `|| true`
  #    so pipefail doesn't abort us at the moment of success.
  local comp not_running
  for comp in kube-apiserver kube-controller-manager kube-scheduler etcd coredns; do
    not_running=$($KUBECTL -n kube-system get pods --no-headers 2>/dev/null \
      | { grep -E "(^|[[:space:]])${comp}-" || true; } \
      | { grep -v Running || true; } | wc -l)
    if [ "$not_running" -gt 0 ]; then
      smoke_failed=1
      slack "postflight smoke FAIL — $not_running kube-system '$comp' pod(s) not Running after upgrade"
    fi
  done

  if [ "$smoke_failed" -ne 0 ]; then
    slack "postflight smoke tests FAILED — upgrade left the cluster unhealthy, halting for a human (no rollback; kubeadm can't downgrade)"
    exit 1
  fi
  echo "postflight smoke tests passed (apiserver health + DNS + core kube-system pods)"

  # Clear annotations + gauges
  $KUBECTL annotate ns "$NS" \
    'viktorbarzin.me/k8s-upgrade-in-flight-' \
    'viktorbarzin.me/k8s-upgrade-target-' \
    'viktorbarzin.me/k8s-upgrade-snapshot-path-' || true
  push k8s_upgrade_in_flight 0
  push k8s_upgrade_snapshot_taken 0
  push k8s_upgrade_started_timestamp 0
  push k8s_upgrade_blocked 0
  push k8s_upgrade_held 0
  push k8s_upgrade_deferred 0

  log ":white_check_mark: K8s upgrade complete: cluster on v$TARGET_VERSION (pod-ready ratio $ratio)"
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------

case "$PHASE" in
  preflight)  phase_preflight ;;
  master)     phase_master ;;
  worker)     phase_worker ;;
  postflight) phase_postflight ;;
  *) echo "ERROR: unknown PHASE: $PHASE" >&2; exit 2 ;;
esac

spawn_next
