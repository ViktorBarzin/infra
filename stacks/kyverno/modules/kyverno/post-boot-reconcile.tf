# =============================================================================
# Post-boot dependency-init reconcile — restart pods that MISSED Kyverno injection
# =============================================================================
# SECOND CHECK, added 2026-10-02: pods with NO priority class in a covered
# namespace. `inject-priority-class-from-restart-group` has the same CREATE-only +
# failurePolicy=Ignore shape, so any Kyverno restart leaves pods preemptible
# (loki-0 was preempted in a kured reboot; vault-1 ran without tier-0-core;
# wt-tracker was created the second a Kyverno pod was shutting down). Same
# gates as below, a shared per-run cap, and a loop guard: the ConfigMap
# post-boot-reconcile-state remembers owners recycled in the last 24h, and a
# pod that is still missing its class after a recycle is logged STUCK and
# counted in post_boot_reconcile_priority_stuck instead of being evicted again.
# Only a pod created after its owner's recycle counts (since 2026-12-30): a
# sibling the per-run cap left untouched is older than the recycle and stays a
# candidate. Keyed on the owner alone, the guard pinned 7 such siblings
# (node-exporter, kured, cloudflared, lean-proxy) after that day's cold-start
# test.
# Viktor chose this reconciler over making the webhook mandatory
# (failurePolicy=Fail would block ALL pod creation whenever Kyverno is down).
#
# INJECTION PROBE, added 2026-12-26: a ready admission-controller Deployment
# does not prove the webhook mutates. On the R730 restart night (2026-12-26)
# the job deleted ~50 pods between 01:00 and 02:00 UTC while readyReplicas
# was >= 1, every replacement came back without a class again, and the loop
# guard then pinned all those owners for 24h: 22 pods, among them traefik's
# auth-proxy, technitium-secondary and every kured/tetragon/alloy/node-exporter
# DaemonSet pod recreated at the 07:44 boot, ran at priority 0 all day
# (PodWithoutPriorityClass). Before evicting anything the job now creates a
# pod with dryRun=All in PROBE_NAMESPACE (covered, so Kyverno must give it a
# class; the webhooks are sideEffects NoneOnDryRun, so they run on a dry run)
# and acts only when the answer carries a priorityClassName. Nothing is
# persisted by a dry run. RBAC for it is a Role in that one namespace.
# =============================================================================
# See memory #10050. The ClusterPolicy `inject-dependency-init-containers`
# (dependency-init-containers.tf) injects a busybox `wait-for-<host>`
# initContainer for every entry in a pod's `dependency.kyverno.io/wait-for`
# annotation, so the pod blocks until its DB/redis/etc. is reachable.
#
# That policy is CREATE-only (operations = ["CREATE"]) with failurePolicy=Ignore.
# So a pod created during a COLD BOOT — while the Kyverno admission webhook is
# still down — is admitted WITHOUT the initContainer and starts before its
# dependencies exist, then wedges (CrashLoop / stuck app) and never self-heals.
#
# WHEN IT RUNS (2026-12-28; a CronJob every 20 min before, and Viktor asked for
# jobs that run only when something relevant changed): a pod misses a mutation
# only while Kyverno is down, so Kyverno's return is the event. The one-replica
# Deployment below runs `reconcile.py watch`: it watches the admission-controller
# pods and the nodes, and when one becomes Ready (a Kyverno container restart,
# a new Kyverno pod, a node boot), and once at its own start, it waits until
# Kyverno injects, then recycles the pods that missed a mutation, a pass every
# GRACE + 30 s while any remain (at most MAX_PASSES). Between triggers it only
# holds two watches open; it lists both every 5 min, as an informer does, so
# an edge a broken watch missed still triggers. Their controller recreates
# the recycled pods; this time the (now-up) webhook injects the initContainer
# and they wait for their deps correctly. Script and tests:
# files/post-boot-reconcile/.
#
# SAFETY (this controller EVICTS pods cluster-wide):
#   1. GATE   — never act unless the Kyverno admission controller has >=1 ready
#               replica (else we'd loop-recreate un-injected pods). Any failure
#               to determine readiness is treated as "not ready" -> skip.
#   2. FLAG   — a pod is a candidate only if it DECLARES the annotation AND has NO
#               initContainer whose name starts with "wait-for-" (missed injection).
#   3. FILTER — skip unless owned (ownerReferences; never evict bare pods), not
#               already terminating, older than GRACE_SECONDS, phase Running/Pending.
#   4. SCOPE  — skip namespaces Kyverno itself excludes from admission
#               (SKIP_NAMESPACES; kube-system/kube-public/kube-node-lease/kyverno):
#               pods there can NEVER be injected, so evicting them loops forever.
#   5. CAP    — evict at most MAX_RESTARTS_PER_RUN per run; log + leave the rest.
#   6. DRY_RUN — log the eviction it WOULD do without evicting.
#   7. PDB    — the recycle is an Eviction (pods/eviction), not a DELETE, since
#               2026-12-30, so PodDisruptionBudgets hold. A 429 leaves the pod
#               for the episode's next pass, unrecorded in the loop guard. A pod
#               whose PDB never allows a disruption (a CNPG primary) is left
#               classless and PodWithoutPriorityClass reports it. Before, one
#               pass on the 2026-12-30 cold-start test deleted all three
#               Technitium pods (PDB technitium-dns, minAvailable 2): DNS was
#               down 04:10-04:13 UTC and ha-sofia cached the NXDOMAIN for half
#               an hour (HomeAssistantCriticalSensorsUnavailable).
#   8. OWNER  — one pod per owner (its controller ownerRef: ReplicaSet,
#               StatefulSet, DaemonSet, CNPG Cluster) per pass, shared by both
#               checks, so a pod missing both mutations is evicted once. An
#               owner is DEFERred while another of its pods is terminating or
#               not Ready, unless that pod itself misses a mutation (all
#               replicas wedged without wait-for must still recycle). An owner
#               whose eviction got a 429 is done for the pass. This covers what
#               a PDB does not: services without one, and DaemonSets. Pacing: one
#               pod per owner per GRACE + 30 s pass, at most MAX_PASSES (8), so
#               a 6-node DaemonSet takes 6 passes (~33 min) and an owner with
#               more than 8 such pods finishes on the next episode.
#
# ROLLOUT: reconcile_dry_run defaulted to TRUE while the job was observed, and
# is now FALSE — armed, 2026-09-03, bead code-avx0. Both preconditions were met
# before arming:
#   * `system:serviceaccount:kyverno:post-boot-reconcile` is in the K8sMassDelete
#     exclusion regex (stacks/monitoring/modules/monitoring/loki.tf), so a
#     >5-delete cold-boot recovery run does not trip that critical alert.
#   * arming is a no-op in steady state. Over 30 days the pushed metrics report
#     max(post_boot_reconcile_missed_found) = 0 and
#     max(post_boot_reconcile_restarted) = 0, so the job has never found a
#     candidate to delete. min(post_boot_reconcile_kyverno_ready) = 0 over the
#     same window, meaning the readiness gate DID see Kyverno down and skipped
#     rather than acting, and min(post_boot_reconcile_success) = 1, so every run
#     completed. The metrics are the check to repeat here: `homelab logs query`
#     truncates at --limit long before it covers 30 days.
#
# Structure mirrors stacks/nvidia/modules/nvidia/gpu_memory_budget.tf. Pure-stdlib
# Python on stock python:3.12-alpine (no pip/apk at runtime). The in-cluster
# apiserver is reached via the mounted SA token + CA bundle; this pod runs in the
# `kyverno` namespace where cluster DNS works, so the default target is
# https://kubernetes.default.svc.
#
# NOTE (verified live 2026-07-19): the Pushgateway Service is
# `prometheus-prometheus-pushgateway.monitoring` (ClusterIP). The name
# `prometheus-pushgateway.monitoring.svc.cluster.local` is NXDOMAIN — do not use it.
# =============================================================================

variable "reconcile_grace_seconds" {
  type        = number
  default     = 300
  description = "A pod missing a mutation is only eligible for eviction once it is older than this (now - creationTimestamp), so a just-created pod mid-startup is left alone."
}

variable "reconcile_max_restarts_per_run" {
  type        = number
  default     = 15
  description = "Max pods evicted per pass, both checks together; the rest are logged and left for the next pass. NOTE: K8sMassDelete fires at >5 pod deletes/60s by one user; the SA is in its exclusion regex in stacks/monitoring/.../loki.tf so a legit cold-boot recovery run does not trip it."
}

variable "reconcile_dry_run" {
  type        = bool
  default     = false
  description = "Armed 2026-09-03 (bead code-avx0): the job evicts pods that missed a Kyverno mutation so their controller recreates them with the initContainer and priority class injected. Set true to return it to observe-only, where it logs the eviction it WOULD do and evicts nothing."
}

variable "reconcile_skip_namespaces" {
  type        = string
  default     = "kube-system,kube-public,kube-node-lease,kyverno"
  description = "Comma-separated namespaces the dependency-init check never evicts in. Defaults to exactly the namespaces Kyverno excludes from admission (resourceFilters + webhook namespaceSelector); pods there can never be injected, so evicting them would loop forever."
}

resource "kubernetes_service_account" "post_boot_reconcile" {
  metadata {
    name      = "post-boot-reconcile"
    namespace = kubernetes_namespace.kyverno.metadata[0].name
  }
}

resource "kubernetes_cluster_role" "post_boot_reconcile" {
  metadata { name = "post-boot-reconcile" }
  # Readiness gate — GET the Kyverno admission-controller Deployment.
  rule {
    api_groups = ["apps"]
    resources  = ["deployments"]
    verbs      = ["get"]
  }
  # List candidates cluster-wide + evict the wedged ones (the recycle). The
  # script only ever evicts an owned, aged, Running/Pending pod that missed a
  # Kyverno mutation (wait-for initContainer or priority class), and only
  # while Kyverno is injecting. Eviction instead of delete since 2026-12-30,
  # so PodDisruptionBudgets hold: a plain delete took all three Technitium
  # pods down at once on that morning's cold-start test.
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["list", "watch"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods/eviction"]
    verbs      = ["create"]
  }
  # Triggers: a node that becomes Ready (a boot).
  rule {
    api_groups = [""]
    resources  = ["nodes"]
    verbs      = ["list", "watch"]
  }
  # The priority-class check (added 2026-10-02) lists namespaces to know which
  # pods SHOULD have been injected.
  rule {
    api_groups = [""]
    resources  = ["namespaces"]
    verbs      = ["list"]
  }
  # Guard: never recycle a pod into a namespace with a quota but no LimitRange.
  rule {
    api_groups = [""]
    resources  = ["resourcequotas", "limitranges"]
    verbs      = ["list"]
  }
}

# Loop guard for the priority-class check: owners already recycled in the last
# 24h, so a pod Kyverno keeps failing to inject is reported, not evicted every
# pass. Namespaced and limited to configmaps in kyverno.
resource "kubernetes_role" "post_boot_reconcile_state" {
  metadata {
    name      = "post-boot-reconcile-state"
    namespace = kubernetes_namespace.kyverno.metadata[0].name
  }
  rule {
    api_groups     = [""]
    resources      = ["configmaps"]
    resource_names = ["post-boot-reconcile-state"]
    verbs          = ["get", "update"]
  }
  rule {
    api_groups = [""]
    resources  = ["configmaps"]
    verbs      = ["create"]
  }
}

# Injection probe (2026-12-26): the job dry-run-creates one pod in this covered
# namespace to check that Kyverno is mutating before it recycles anything. The
# script only ever sends dryRun=All, and the grant is limited to this namespace.
variable "reconcile_probe_namespace" {
  type        = string
  default     = "monitoring"
  description = "Namespace with a LimitRange that inject-priority-class-from-restart-group covers, where the injection probe dry-run-creates a pod."
}

resource "kubernetes_role" "post_boot_reconcile_probe" {
  metadata {
    name      = "post-boot-reconcile-probe"
    namespace = var.reconcile_probe_namespace
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["create"]
  }
}

resource "kubernetes_role_binding" "post_boot_reconcile_probe" {
  metadata {
    name      = "post-boot-reconcile-probe"
    namespace = var.reconcile_probe_namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.post_boot_reconcile_probe.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.post_boot_reconcile.metadata[0].name
    namespace = kubernetes_namespace.kyverno.metadata[0].name
  }
}

resource "kubernetes_role_binding" "post_boot_reconcile_state" {
  metadata {
    name      = "post-boot-reconcile-state"
    namespace = kubernetes_namespace.kyverno.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.post_boot_reconcile_state.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.post_boot_reconcile.metadata[0].name
    namespace = kubernetes_namespace.kyverno.metadata[0].name
  }
}

resource "kubernetes_cluster_role_binding" "post_boot_reconcile" {
  metadata { name = "post-boot-reconcile" }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.post_boot_reconcile.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.post_boot_reconcile.metadata[0].name
    namespace = kubernetes_namespace.kyverno.metadata[0].name
  }
}

resource "kubernetes_config_map" "post_boot_reconcile_script" {
  metadata {
    name      = "post-boot-reconcile-script"
    namespace = kubernetes_namespace.kyverno.metadata[0].name
  }
  data = {
    "reconcile.py" = file("${path.module}/files/post-boot-reconcile/reconcile.py")
  }
}

resource "kubernetes_deployment" "post_boot_reconcile" {
  metadata {
    name      = "post-boot-reconcile"
    namespace = kubernetes_namespace.kyverno.metadata[0].name
    labels    = { app = "post-boot-reconcile" }
  }
  spec {
    replicas = 1
    # One watcher at a time, so two never recycle the same pods.
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = { app = "post-boot-reconcile" }
    }
    template {
      metadata {
        labels = { app = "post-boot-reconcile" }
        annotations = {
          "checksum/script" = sha256(kubernetes_config_map.post_boot_reconcile_script.data["reconcile.py"])
        }
      }
      spec {
        service_account_name = kubernetes_service_account.post_boot_reconcile.metadata[0].name
        # The kyverno namespace is outside Kyverno's priority injection, so
        # the class is set here, as for Kyverno's own pods (main.tf).
        priority_class_name = var.restart_group.class
        container {
          name    = "reconcile"
          image   = "python:3.15-alpine"
          command = ["python3", "/scripts/reconcile.py", "watch"]
          env {
            name  = "PYTHONUNBUFFERED"
            value = "1"
          }
          env {
            name  = "GRACE_SECONDS"
            value = tostring(var.reconcile_grace_seconds)
          }
          env {
            name  = "MAX_RESTARTS_PER_RUN"
            value = tostring(var.reconcile_max_restarts_per_run)
          }
          env {
            name  = "DRY_RUN"
            value = tostring(var.reconcile_dry_run)
          }
          env {
            name  = "SKIP_NAMESPACES"
            value = var.reconcile_skip_namespaces
          }
          env {
            name  = "KYVERNO_NAMESPACE"
            value = kubernetes_namespace.kyverno.metadata[0].name
          }
          env {
            name  = "KYVERNO_DEPLOYMENT"
            value = "kyverno-admission-controller"
          }
          env {
            name  = "PROBE_NAMESPACE"
            value = var.reconcile_probe_namespace
          }
          env {
            # Verified live: the Service is prometheus-prometheus-pushgateway
            # (NOT prometheus-pushgateway, which is NXDOMAIN).
            name  = "PUSHGATEWAY_URL"
            value = "http://prometheus-prometheus-pushgateway.monitoring:9091"
          }
          volume_mount {
            name       = "script"
            mount_path = "/scripts"
            read_only  = true
          }
          resources {
            # A pass holds the cluster's pod list (a few MB of JSON).
            requests = { cpu = "5m", memory = "64Mi" }
            limits   = { memory = "256Mi" }
          }
        }
        volume {
          name = "script"
          config_map {
            name         = kubernetes_config_map.post_boot_reconcile_script.metadata[0].name
            default_mode = "0755"
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
    ]
  }
  depends_on = [kubernetes_cluster_role_binding.post_boot_reconcile]
}
