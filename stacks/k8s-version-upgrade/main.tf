# k8s-version-upgrade — Automated K8s component (kubeadm/kubelet/kubectl) upgrade
#
# Architecture: detection CronJob → chain of small Jobs, one per phase. Each
# Job's pod runs on a node that is NOT its drain target — eliminates the
# self-preemption bug that killed the agent-based v1 (2026-05-11 incident).
#
# Chain (dynamic length — one worker Job per worker node, enumerated live):
#   preflight  (pinned: first worker)
#   master     (pinned: first worker; drains k8s-master)
#   worker     (pinned: k8s-master + control-plane toleration; drains each worker)
#              ↳ repeats for EVERY worker still off-target (kubectl-derived, so
#                new nodes like node5/node6 are included automatically)
#   postflight (no pinning)
#
# Each phase Job's container runs scripts/upgrade-step.sh which:
#   - dispatches on $PHASE
#   - spawns the next Job via envsubst on job-template.yaml
#   - uses deterministic naming (k8s-upgrade-${phase}-${target_version}[-${node}])
#     so re-running on failure reconciles to a single Job per run.
#
# Reuse points:
#   - claude-agent-service image (kubectl + ssh + jq + curl + envsubst)
#   - Vault secret/k8s-upgrade/* (ssh_key, slack_webhook)
#   - Prometheus + Pushgateway + Upgrade Gates alerts
#   - default/backup-etcd CronJob (snapshot trigger)
#   - infra/scripts/update_k8s.sh (per-node upgrade body)

variable "schedule" {
  type = string
  # Weekly Sunday 21:00 UTC. The chain takes about 2 h (2026-11-02: first drain
  # 23:02, last 00:36), so it usually finishes before the Proxmox host's
  # nightly backup chain (00:00 UTC) and the kured OS-reboot window
  # (02:00-06:00 Europe/London). The time is only a preference since
  # 2026-11-10: every master and worker phase holds kured's node lock
  # (scripts/kured-lock.sh), so the three never overlap even when this runs
  # long; whoever comes second waits. Moved from 23:00 on 2026-11-10: the
  # 11-02 node4/node5 drains ran inside nfs-mirror, host IO "full" PSI hit
  # 17-31%, qemu-server hot-unplug timed out and leaked Proxmox CSI slots
  # (Proxmox bug 8273), costing ~1,234 workload-minutes. Cadence history: weekly Sunday until
  # 2026-05-18 → daily noon → daily 23:00 (2026-06-17) → back to weekly Sunday
  # (2026-06-28). Rationale for weekly: the actionable-vs-held gate now quiets the
  # routine "held" churn (e.g. 1.36), so a daily check/attempt buys little; weekly
  # is enough and patch uptake lags ≤7d (an accepted trade-off). Concurrency
  # bounded by the CronJob's Forbid policy + retry-on-failure Job-name idempotency.
  default = "0 21 * * 0"
}

variable "enabled" {
  type    = bool
  default = true
}

# Weekly upgrade-report CronJob schedule. Monday 06:07 UTC (07:07 London) — the
# morning AFTER the Sunday-night check (~7h later, so nightly-report.py's ~25h
# staleness threshold stays valid AND still flags a missed weekly run), and before
# the 08:00 London alert-digest so the Monday skim shows the weekly upgrade
# outcome + any live blocker. Posts once/week; read-only. (The CronJob keeps the
# historical name k8s-upgrade-nightly-report — not renamed to avoid churn.)
variable "report_schedule" {
  type    = string
  default = "7 6 * * 1"
}

# Mirrors `local.image_tag` in stacks/claude-agent-service/main.tf. The image
# ships kubectl, ssh-client, curl, jq, envsubst: everything the upgrade Jobs
# need. Terraform creates the two CronJobs with this tag; after that the
# claude-agent-service deploy sets each new build's tag on them
# (CI_SETS_IMAGE). The chain Jobs that k8s-version-check spawns take theirs
# from the IMAGE env var, which stays on this tag.
variable "image_tag" {
  type    = string
  default = "latest"
}

# When true, detection runs but does NOT spawn the preflight Job.
variable "detection_dry_run" {
  type    = bool
  default = false
}

locals {
  namespace = "k8s-upgrade"
  image     = "ghcr.io/viktorbarzin/claude-agent-service:${var.image_tag}"
  labels = {
    app = "k8s-version-upgrade"
  }
}

# --- Namespace ---

locals {
  # Restart group of this stack's namespace (ADR-0066); its pods' PriorityClass comes from the same entry.
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "k8s_upgrade" {
  metadata {
    name = local.namespace
    labels = merge({
      tier = local.tiers.cluster
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label
    # The chain sets the k8s-upgrade-* annotations while an upgrade runs and
    # postflight removes them (upgrade-step.sh); an apply mid-chain must not
    # strip them (seen in a plan on 2026-12-20, during the v1.35.12 run).
    ignore_changes = [
      metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"],
      metadata[0].annotations["viktorbarzin.me/k8s-upgrade-in-flight"],
      metadata[0].annotations["viktorbarzin.me/k8s-upgrade-target"],
      metadata[0].annotations["viktorbarzin.me/k8s-upgrade-snapshot-path"],
    ]
  }
}

# --- ExternalSecret: SSH key + Slack webhook ---
#
# Operator populates Vault `secret/k8s-upgrade/` with:
#   - ssh_key       (ed25519 PRIVATE key, used to SSH wizard@<node> from Jobs)
#   - ssh_key_pub   (matching public key, deployed to nodes' authorized_keys)
#   - slack_webhook (incoming-webhook URL)
#
# No claude-agent bearer needed — the chain no longer POSTs to that service.
resource "kubernetes_manifest" "external_secret" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "k8s-upgrade-creds"
      namespace = kubernetes_namespace.k8s_upgrade.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "k8s-upgrade-creds"
      }
      data = [
        {
          secretKey = "ssh_key"
          remoteRef = {
            key      = "k8s-upgrade"
            property = "ssh_key"
          }
        },
        {
          secretKey = "slack_webhook"
          remoteRef = {
            key      = "k8s-upgrade"
            property = "slack_webhook"
          }
        },
      ]
    }
  }

  # ESO 2.x took SSA ownership of .spec.refreshInterval (it normalizes the value),
  # which conflicts with terraform's apply of this ExternalSecret. force_conflicts
  # lets terraform reassert its spec — the interval is semantically identical, so
  # this is benign. Surfaced after the ESO 0.12->2.6 migration (2026-06-24); the
  # same pattern affects all migrated ExternalSecrets fleet-wide.
  field_manager {
    force_conflicts = true
  }
}

# --- Unified ServiceAccount + RBAC ---
#
# One SA serves BOTH the detection CronJob and every phase Job:
#   - detection CronJob: needs nodes:get/list + secrets:get + jobs:create
#     (to spawn Job 0 = preflight)
#   - phase Jobs: same + pods/eviction:create + pods:delete + namespaces:patch
#
# Cluster-scoped because the chain spans the whole cluster (drain works on
# any node, and the preflight Job creates a Job in `default` ns from
# `cronjob/backup-etcd`).

resource "kubernetes_service_account" "k8s_upgrade_job" {
  metadata {
    name      = "k8s-upgrade-job"
    namespace = kubernetes_namespace.k8s_upgrade.metadata[0].name
  }
}

resource "kubernetes_cluster_role" "k8s_upgrade_job" {
  metadata {
    name = "k8s-upgrade-job"
  }
  # Read nodes (version comparison + readiness check)
  rule {
    api_groups = [""]
    resources  = ["nodes"]
    verbs      = ["get", "list", "patch", "update"]
  }
  # Drain — evict pods
  rule {
    api_groups = [""]
    resources  = ["pods/eviction"]
    verbs      = ["create"]
  }
  # Drain fallback — direct delete (predrain_unstick bypasses PDBs)
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list", "delete"]
  }
  # Read the etcd-snapshot Job's pod logs — preflight verifies the snapshot
  # size by parsing the backup Job's log (`kubectl logs job/...`). `pods/log`
  # is a SEPARATE subresource not covered by the `pods` rule above. Missing
  # this grant aborts preflight step 6 with a Forbidden on pods/log in the
  # `default` ns (2026-06-17 — surfaced after a stale out-of-band grant was
  # reconciled away by `terragrunt apply`).
  rule {
    api_groups = [""]
    resources  = ["pods/log"]
    verbs      = ["get"]
  }
  # Read CNPG Clusters: drain_node waits for every instance to be ready before
  # the cordon and checks whether a primary is stuck on the cordoned node
  # (cnpg_wait_ready / cnpg_switchover_nudge in upgrade-step.sh, 2026-12-20).
  # The nudge restarts the CNPG operator pod through the `pods` delete above.
  rule {
    api_groups = ["postgresql.cnpg.io"]
    resources  = ["clusters"]
    verbs      = ["get", "list"]
  }
  # Read PDBs to find drain-blocking pods
  rule {
    api_groups = ["policy"]
    resources  = ["poddisruptionbudgets"]
    verbs      = ["get", "list"]
  }
  # Read DaemonSets/StatefulSets/ReplicaSets/Deployments so `kubectl drain
  # --ignore-daemonsets` can classify each pod's owner. Without daemonsets
  # GET permission, drain bails with "cannot delete daemonsets ... is
  # forbidden" for every daemonset-managed pod on the node. (2026-05-20)
  #
  # `patch` on deployments added 2026-05-23: phase_master scales tigera-operator
  # to 0 before drain (operator crashloops during apiserver static-pod swaps,
  # generates I/O storm that breaks kubeadm's 5-min watch) and back to 1
  # after master is upgraded. Until HA control plane lands (beads code-n0ow),
  # this is how we keep autonomous upgrades unblocked.
  #
  # `watch` added 2026-10-19 for `kubectl rollout status deploy/coredns` in
  # postflight (coredns-sync.py), which also uses the patch rule below for
  # `kubectl set image` and `kubectl rollout undo`.
  rule {
    api_groups = ["apps"]
    resources  = ["daemonsets", "statefulsets", "replicasets", "deployments"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["apps"]
    resources  = ["deployments", "deployments/scale"]
    verbs      = ["patch", "update"]
  }
  # kured's node lock (scripts/kured-lock.sh, 2026-11-10): each master and
  # worker phase holds the weave.works/kured-node-lock annotation on the kured
  # DaemonSet from before its drain until after its soak, so kured cannot
  # reboot a node and the host's nightly-chain cannot start its backups while
  # the chain has a node out.
  rule {
    api_groups     = ["apps"]
    resources      = ["daemonsets"]
    resource_names = ["kured"]
    verbs          = ["patch"]
  }
  # Chain dispatch — create the next Job; reconcile via apply on retry.
  # In `default` ns to also create the etcd-snapshot Job from cronjob/backup-etcd.
  rule {
    api_groups = ["batch"]
    resources  = ["jobs"]
    verbs      = ["create", "get", "list", "delete", "patch", "watch"]
  }
  # Pull CronJob spec for `kubectl create job --from=cronjob/backup-etcd`
  rule {
    api_groups = ["batch"]
    resources  = ["cronjobs"]
    verbs      = ["get", "list"]
  }
  # Annotate the k8s-upgrade namespace (in-flight marker + snapshot path)
  rule {
    api_groups     = [""]
    resources      = ["namespaces"]
    resource_names = [local.namespace]
    verbs          = ["get", "patch", "update"]
  }
  # Read the apiserver-OIDC restore script (published by the rbac stack to
  # kube-system) so phase_master can re-apply --authentication-config after a
  # kubeadm control-plane upgrade drops it. Name-scoped get only.
  # `coredns-affinity` (2026-12-26): the CoreDNS anti-affinity rule the
  # technitium stack publishes to kube-system; postflight's coredns-sync.py
  # re-applies it.
  rule {
    api_groups     = [""]
    resources      = ["configmaps"]
    resource_names = ["apiserver-oidc-restore", "coredns-affinity"]
    verbs          = ["get"]
  }
}

resource "kubernetes_cluster_role_binding" "k8s_upgrade_job" {
  metadata {
    name = "k8s-upgrade-job"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.k8s_upgrade_job.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.k8s_upgrade_job.metadata[0].name
    namespace = kubernetes_namespace.k8s_upgrade.metadata[0].name
  }
}

# Namespaced: read the credentials Secret in k8s-upgrade (SSH key + Slack URL)
# + read the kill-switch ConfigMap (one-touch emergency-stop for the chain).
resource "kubernetes_role" "k8s_upgrade_job_ns" {
  metadata {
    name      = "k8s-upgrade-job-ns"
    namespace = kubernetes_namespace.k8s_upgrade.metadata[0].name
  }
  rule {
    api_groups     = [""]
    resources      = ["secrets"]
    resource_names = ["k8s-upgrade-creds"]
    verbs          = ["get"]
  }
  # Kill-switch ConfigMap. Existence halts the chain (any phase) — see the
  # "Kill-switch" block at the top of scripts/upgrade-step.sh.
  rule {
    api_groups     = [""]
    resources      = ["configmaps"]
    resource_names = ["k8s-upgrade-killswitch"]
    verbs          = ["get", "list", "watch"]
  }
}

resource "kubernetes_role_binding" "k8s_upgrade_job_ns" {
  metadata {
    name      = "k8s-upgrade-job-ns"
    namespace = kubernetes_namespace.k8s_upgrade.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.k8s_upgrade_job_ns.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.k8s_upgrade_job.metadata[0].name
    namespace = kubernetes_namespace.k8s_upgrade.metadata[0].name
  }
}

# --- ConfigMaps: scripts + Job template ---

resource "kubernetes_config_map" "k8s_upgrade_scripts" {
  metadata {
    name      = "k8s-upgrade-scripts"
    namespace = kubernetes_namespace.k8s_upgrade.metadata[0].name
    labels    = local.labels
  }
  data = {
    "upgrade-step.sh"        = file("${path.module}/scripts/upgrade-step.sh")
    "kured-lock.sh"          = file("${path.module}/../../scripts/kured-lock.sh")
    "cloud-drain-handoff.sh" = file("${path.module}/../../scripts/cloud-drain-handoff.sh")
    "update_k8s.sh"          = file("${path.module}/../../scripts/update_k8s.sh")
    "update_k8s_flatcar.sh"  = file("${path.module}/../../scripts/update_k8s_flatcar.sh")
    "compat-gate.py"         = file("${path.module}/scripts/compat-gate.py")
    "coredns-sync.py"        = file("${path.module}/scripts/coredns-sync.py")
    "addon-compat.json"      = file("${path.module}/scripts/addon-compat.json")
    "nightly-report.py"      = file("${path.module}/scripts/nightly-report.py")
  }
}

resource "kubernetes_config_map" "k8s_upgrade_job_template" {
  metadata {
    name      = "k8s-upgrade-job-template"
    namespace = kubernetes_namespace.k8s_upgrade.metadata[0].name
    labels    = local.labels
  }
  data = {
    "job-template.yaml" = file("${path.module}/job-template.yaml")
  }
}

# --- Detection CronJob ---
#
# Probes for available patch/minor targets weekly. When one is found, renders
# Job 0 (preflight) from the same job-template the chain uses. The CronJob no
# longer POSTs to claude-agent-service; the whole pipeline now runs inside the
# cluster via Job-chaining.

resource "kubernetes_cron_job_v1" "k8s_version_check" {
  metadata {
    name      = "k8s-version-check"
    namespace = kubernetes_namespace.k8s_upgrade.metadata[0].name
    labels    = local.labels
  }
  spec {
    schedule                      = var.schedule
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    starting_deadline_seconds     = 600
    suspend                       = !var.enabled
    job_template {
      metadata {
        labels = local.labels
      }
      spec {
        backoff_limit              = 0
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = local.labels
          }
          spec {
            priority_class_name  = local.rg.class
            service_account_name = kubernetes_service_account.k8s_upgrade_job.metadata[0].name
            restart_policy       = "Never"
            image_pull_secrets {
              name = "registry-credentials"
            }
            volume {
              name = "creds"
              secret {
                secret_name = "k8s-upgrade-creds"
                # 0444 — non-root container needs read; SSH key gets re-installed
                # with mode 0400 in the inline command before any ssh call.
                default_mode = "0444"
              }
            }
            volume {
              name = "template"
              config_map {
                name = kubernetes_config_map.k8s_upgrade_job_template.metadata[0].name
              }
            }
            container {
              name  = "version-check"
              image = local.image
              command = ["/bin/bash", "-c", <<-EOT
                set -euo pipefail
                echo "==> k8s-version-check ($(date -u +%FT%TZ))"

                SLACK=$(cat /secrets/k8s-upgrade/slack_webhook)
                install -m 0400 /secrets/k8s-upgrade/ssh_key /tmp/ssh_key
                SSH="ssh -i /tmp/ssh_key -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/tmp/known_hosts -o ConnectTimeout=10"

                slack() {
                  curl -sS -X POST -H 'Content-Type: application/json' \
                    --data "$(jq -nc --arg t "[k8s-version-check] $1" '{text: $t}')" \
                    "$SLACK" || true
                }

                # Kill-switch — see scripts/upgrade-step.sh for full docs.
                # ConfigMap existence halts the chain (any phase).
                if /usr/local/bin/kubectl -n k8s-upgrade get configmap k8s-upgrade-killswitch >/dev/null 2>&1; then
                  reason=$(/usr/local/bin/kubectl -n k8s-upgrade get configmap k8s-upgrade-killswitch \
                    -o jsonpath='{.data.reason}' 2>/dev/null || echo "(no reason set)")
                  slack "version-check HALTED by kill-switch: $reason"
                  echo "HALTED. Resume: kubectl -n k8s-upgrade delete cm k8s-upgrade-killswitch"
                  exit 0
                fi

                # --- Reconcile a leaked in_flight latch (RC1, 2026-07-25) ------------
                # in_flight is set in the preflight pod and cleared ONLY in the postflight
                # pod, N Jobs away, on a never-expiring Pushgateway gauge. ANY interruption
                # between the two (killswitch, set -e abort, hung drain, SIGKILL on a node
                # reboot/eviction, spawn_next failure, or a manual off-schedule partial run)
                # freezes in_flight=1 forever -> a false K8sUpgradeStalled that also blocks
                # kured. kubectl (not the metric) is the ground truth for Job presence, so
                # this reconcile survives every leak path INCLUDING SIGKILL, which a shell
                # EXIT trap cannot. Guard: clear only when NO chain Job is Active AND the
                # latch is set AND its start is >12h stale -> a live or mid-chain run
                # (fresh start, or a phase Job Active) is NEVER touched. DELETE of the whole
                # job=k8s-version-upgrade group also drops the orphan target_minor; blocked/
                # held get re-pushed by the next preflight. Deleting terminal chain Jobs
                # stops the "chain advanced" skip below from stranding a fresh spawn (the
                # memory-10190 manual-resume wedge). Runs BEFORE version detection so a
                # leaked latch is cleared even when the cluster is already up to date.
                PGMETRICS='http://prometheus-prometheus-pushgateway.monitoring:9091/metrics'
                PGUP='http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/k8s-version-upgrade'
                ACTIVE_CHAIN=$(/usr/local/bin/kubectl -n k8s-upgrade get jobs -l app=k8s-upgrade-chain \
                  -o jsonpath='{range .items[*]}{.status.active}{"\n"}{end}' 2>/dev/null \
                  | grep -E '^[1-9]' | head -1 || true)
                PGDATA=$(curl -sf "$PGMETRICS" 2>/dev/null || true)
                INFLIGHT=$(echo "$PGDATA" | awk '/^k8s_upgrade_in_flight\{/ {printf "%d\n", ($2+0)}' | head -1)
                STARTED=$(echo "$PGDATA" | awk '/^k8s_upgrade_started_timestamp\{/ {printf "%d\n", ($2+0)}' | head -1)
                NOW=$(date +%s)
                if [ -z "$ACTIVE_CHAIN" ] && [ "$INFLIGHT" = "1" ] && [ -n "$STARTED" ] && [ "$STARTED" != "0" ] && [ "$(( NOW - STARTED ))" -gt 43200 ]; then
                  AGE_H=$(( (NOW - STARTED) / 3600 ))
                  slack "reconcile: leaked in_flight latch (no active chain Job, started $${AGE_H}h ago) — clearing stale gauge + annotations + terminal Jobs"
                  echo "reconcile: clearing leaked in_flight latch (stale $${AGE_H}h, no active chain Job)"
                  curl -sf -X DELETE "$PGUP" >/dev/null 2>&1 || echo "warn: pushgateway group delete failed"
                  /usr/local/bin/kubectl annotate ns k8s-upgrade \
                    'viktorbarzin.me/k8s-upgrade-in-flight-' \
                    'viktorbarzin.me/k8s-upgrade-target-' \
                    'viktorbarzin.me/k8s-upgrade-snapshot-path-' >/dev/null 2>&1 || true
                  /usr/local/bin/kubectl -n k8s-upgrade delete job -l app=k8s-upgrade-chain >/dev/null 2>&1 || true
                fi
                # --- end reconcile ---------------------------------------------------

                # 1. Detect running version — use the OLDEST kubelet across
                # all nodes so partial chains (e.g. master upgraded but
                # workers still pending) don't trick the chain into
                # thinking the upgrade is complete. Was `.items[0]` (master
                # only) which made the chain skip when workers were behind.
                # Fixed 2026-05-23 after node4-only chain failure.
                # Opportunistic workers (ADR-0045) are left out: they lag by
                # design until playbooks/physical-node.yml upgrades them.
                RUNNING=$(/usr/local/bin/kubectl get nodes -l '!node-role.viktorbarzin.me/opportunistic' \
                  -o jsonpath='{range .items[*]}{.status.nodeInfo.kubeletVersion}{"\n"}{end}' \
                  | tr -d v | sort -V | head -1)
                RUNNING_MINOR=$(echo "$RUNNING" | awk -F. '{print $1"."$2}')
                echo "Running version (oldest kubelet): v$RUNNING (minor $RUNNING_MINOR)"

                # 2. Latest patch within current minor (refresh master's apt cache)
                LATEST_PATCH=$($SSH wizard@k8s-master.viktorbarzin.lan \
                  "sudo apt-get update -qq -o Dir::Etc::sourcelist='sources.list.d/kubernetes.list' -o Dir::Etc::sourceparts='-' -o APT::Get::List-Cleanup='0' >/dev/null 2>&1 ; \
                   apt-cache madison kubeadm 2>/dev/null \
                    | awk '{print \$3}' \
                    | sed 's/-.*//' \
                    | grep '^$RUNNING_MINOR\\.' \
                    | sort -V | tail -1" || echo "")
                echo "Latest patch: v$LATEST_PATCH"

                # 3. Next-minor probe
                NEXT_MINOR_NUM=$(( $(echo "$RUNNING_MINOR" | cut -d. -f2) + 1 ))
                NEXT_MINOR="1.$NEXT_MINOR_NUM"
                NEXT_MINOR_AVAILABLE="no"
                if curl -sILo /dev/null -w '%%{http_code}' \
                    "https://pkgs.k8s.io/core:/stable:/v$NEXT_MINOR/deb/Release" \
                    | grep -q '^200$'; then
                  NEXT_MINOR_AVAILABLE="yes"
                fi
                echo "Next minor v$NEXT_MINOR available: $NEXT_MINOR_AVAILABLE"

                # 4. Choose target
                TARGET=""
                KIND=""
                if [ -n "$LATEST_PATCH" ] && [ "$LATEST_PATCH" != "$RUNNING" ]; then
                  TARGET="$LATEST_PATCH"
                  KIND="patch"
                elif [ "$NEXT_MINOR_AVAILABLE" = "yes" ]; then
                  NEXT_MINOR_PATCH=$($SSH wizard@k8s-master.viktorbarzin.lan \
                    "curl -sfL 'https://pkgs.k8s.io/core:/stable:/v$NEXT_MINOR/deb/Packages' \
                      | grep -oE 'Version: [0-9.-]+' \
                      | awk '{print \$2}' | sed 's/-.*//' \
                      | sort -V | tail -1" || echo "")
                  if [ -n "$NEXT_MINOR_PATCH" ]; then
                    TARGET="$NEXT_MINOR_PATCH"
                    KIND="minor"
                  fi
                fi

                # 5. Pushgateway discovery metric
                PG='http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/k8s-version-check'
                {
                  echo "# TYPE k8s_upgrade_available gauge"
                  if [ -n "$TARGET" ]; then
                    echo "k8s_upgrade_available{kind=\"$KIND\",running=\"$RUNNING\",target=\"$TARGET\"} 1"
                  else
                    echo "k8s_upgrade_available{kind=\"none\",running=\"$RUNNING\",target=\"$RUNNING\"} 0"
                  fi
                  echo "# TYPE k8s_version_check_last_run_timestamp gauge"
                  echo "k8s_version_check_last_run_timestamp $(date +%s)"
                } | curl -sS --data-binary @- "$PG" || echo "warn: pushgateway push failed"

                # 6. Decide whether to spawn Job 0
                if [ -z "$TARGET" ]; then
                  echo "No upgrade needed"
                  exit 0
                fi

                echo "K8s upgrade available: v$RUNNING -> v$TARGET ($KIND)"

                if [ "$DRY_RUN" = "true" ]; then
                  slack "DRY_RUN — target v$TARGET detected, not spawning preflight Job"
                  exit 0
                fi

                # 7. Spawn Job 0 (preflight) via envsubst on the job-template
                #    Idempotency: deterministic name reconciles via `apply`.
                JOB_NAME="k8s-upgrade-preflight-$${TARGET//./-}"
                MASTER_JOB="k8s-upgrade-master-$${TARGET//./-}"
                ANNOUNCE=yes   # Slack the spawn? Suppressed for silent per-run re-evaluations of a standing gate refusal.

                # Idempotency + per-run re-evaluation:
                #   - FAILED preflight (transient gate abort, e.g. a spurious
                #     critical alert / unhealthy node) -> delete + re-spawn, announced.
                #   - COMPLETE preflight but NO master Job spawned -> the compat
                #     gate REFUSED the target (blocked/held now Complete cleanly
                #     rather than Failing). Re-spawn SILENTLY so the gate re-checks
                #     each scheduled run (the refusal may have cleared: addon
                #     upgraded / matrix updated / upstream shipped) WITHOUT per-run Slack noise for a
                #     standing refusal — the morning report (+ K8sUpgradeBlocked for
                #     actionable) is the signal.
                #   - Otherwise (Active, or Complete with the chain advanced) -> skip.
                # The old "Failed-only re-spawn" left a refused-but-Complete preflight
                # skipped until its 7d TTL — too slow now that refusals Complete
                # instead of Failing (2026-06-28). Deterministic names; `apply`
                # reconciles. (Stuck-pipeline history: a transient critical alert
                # wedged 1.34.9 for 5 days, 2026-06-17 — hence Failed always re-spawns.)
                if /usr/local/bin/kubectl -n k8s-upgrade get job "$JOB_NAME" >/dev/null 2>&1; then
                  JOB_FAILED=$(/usr/local/bin/kubectl -n k8s-upgrade get job "$JOB_NAME" \
                    -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' 2>/dev/null || true)
                  JOB_COMPLETE=$(/usr/local/bin/kubectl -n k8s-upgrade get job "$JOB_NAME" \
                    -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}' 2>/dev/null || true)
                  if [ "$JOB_FAILED" = "True" ]; then
                    slack "Preflight Job $JOB_NAME exists but FAILED — deleting and re-spawning"
                    /usr/local/bin/kubectl -n k8s-upgrade delete job "$JOB_NAME" --wait=true >/dev/null 2>&1 || true
                  elif [ "$JOB_COMPLETE" = "True" ] && ! /usr/local/bin/kubectl -n k8s-upgrade get job "$MASTER_JOB" >/dev/null 2>&1; then
                    echo "Preflight $JOB_NAME Complete + no master Job (gate refused) — silent per-run re-evaluate"
                    /usr/local/bin/kubectl -n k8s-upgrade delete job "$JOB_NAME" --wait=true >/dev/null 2>&1 || true
                    ANNOUNCE=no
                  else
                    echo "Preflight Job $JOB_NAME already exists (active / chain advanced) — skipping"
                    exit 0
                  fi
                fi

                # Preflight pins to node1 (the "first worker"). Since node1's
                # nvidia.com/gpu taint was flipped PreferNoSchedule->NoSchedule on
                # 2026-07-19 (code-j3tx reboot-self-heal), the Job also needs the GPU
                # toleration or it hangs Pending forever (PodStuckPending, healthcheck
                # 2026-07-21). Harmless no-op should node1 ever lose the taint.
                export JOB_NAME PHASE_NEXT=preflight TARGET_NODE_NEXT="" \
                       TARGET_VERSION="$TARGET" TARGET_VERSION_LABEL="$${TARGET//./-}" \
                       KIND="$KIND" IMAGE="$${IMAGE}" \
                       SCHEDULING_BLOCK=$'      nodeSelector:\n        kubernetes.io/hostname: k8s-node1\n      tolerations:\n        - key: nvidia.com/gpu\n          operator: Exists\n          effect: NoSchedule'

                python3 -c 'import os,sys;sys.stdout.write(os.path.expandvars(sys.stdin.read()))' \
                  < /template/job-template.yaml \
                  | /usr/local/bin/kubectl apply -f -

                if [ "$ANNOUNCE" = "yes" ]; then
                  slack "Spawned $JOB_NAME (target=v$TARGET kind=$KIND)"
                fi
              EOT
              ]
              env {
                name  = "DRY_RUN"
                value = tostring(var.detection_dry_run)
              }
              env {
                name  = "IMAGE"
                value = local.image
              }
              env {
                name  = "HOME"
                value = "/tmp"
              }
              volume_mount {
                name       = "creds"
                mount_path = "/secrets/k8s-upgrade"
                read_only  = true
              }
              volume_mount {
                name       = "template"
                mount_path = "/template"
                read_only  = true
              }
              resources {
                requests = {
                  cpu    = "50m"
                  memory = "128Mi"
                }
                limits = {
                  memory = "256Mi"
                }
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].job_template[0].spec[0].template[0].spec[0].dns_config,         # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
      spec[0].job_template[0].spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: claude-agent-service/.woodpecker/deploy.yml
    ]
  }
}

# --- Nightly upgrade report ---
#
# Each morning, after the 23:00 chain has finished, posts ONE concise Slack
# report of last night's upgrade outcome (no-op / blocked+reasons / upgraded /
# in-progress) so the autonomous upgrader's weekly result — and any live
# blocker — is visible at a glance. Read-only: reads the chain's Pushgateway
# gauges + live nodes/jobs and re-runs compat-gate.py for fresh blocker reasons.
# Reuses the same SA, creds secret (slack_webhook), and scripts ConfigMap as the
# chain. Logic + unit tests: scripts/nightly-report.py, scripts/test_nightly_report.py.
resource "kubernetes_cron_job_v1" "k8s_upgrade_nightly_report" {
  metadata {
    name      = "k8s-upgrade-nightly-report"
    namespace = kubernetes_namespace.k8s_upgrade.metadata[0].name
    labels    = local.labels
  }
  spec {
    schedule                      = var.report_schedule
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    starting_deadline_seconds     = 600
    suspend                       = !var.enabled
    job_template {
      metadata {
        labels = local.labels
      }
      spec {
        backoff_limit              = 1
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = local.labels
          }
          spec {
            priority_class_name  = local.rg.class
            service_account_name = kubernetes_service_account.k8s_upgrade_job.metadata[0].name
            restart_policy       = "Never"
            image_pull_secrets {
              name = "registry-credentials"
            }
            volume {
              name = "creds"
              secret {
                secret_name  = "k8s-upgrade-creds"
                default_mode = "0444"
              }
            }
            volume {
              name = "scripts"
              config_map {
                name         = kubernetes_config_map.k8s_upgrade_scripts.metadata[0].name
                default_mode = "0755"
              }
            }
            container {
              name    = "report"
              image   = local.image
              command = ["python3", "/scripts/nightly-report.py"]
              env {
                name  = "HOME"
                value = "/tmp"
              }
              volume_mount {
                name       = "creds"
                mount_path = "/secrets/k8s-upgrade"
                read_only  = true
              }
              volume_mount {
                name       = "scripts"
                mount_path = "/scripts"
                read_only  = true
              }
              resources {
                requests = {
                  cpu    = "50m"
                  memory = "128Mi"
                }
                limits = {
                  memory = "256Mi"
                }
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].job_template[0].spec[0].template[0].spec[0].dns_config,         # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
      spec[0].job_template[0].spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: claude-agent-service/.woodpecker/deploy.yml
    ]
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# CI retrigger v3 2026-05-16T14:06:39Z

# CI retrigger v4 2026-05-16T14:13:59Z

# CI retrigger v5 2026-05-16T23:10:38Z

# CI retrigger v6 2026-05-16T23:18:58Z

# CI retrigger 2026-06-17 — apply D1 retry-on-failure. The two-commit landing
# of fb638cd8 left the changed-stack detection diffing against HEAD~1 (commit 2,
# monitoring-only), so this stack's changes (commit 1) were never applied; a
# fresh single commit guarantees the diff includes stacks/k8s-version-upgrade.
